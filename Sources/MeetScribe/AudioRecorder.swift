import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreGraphics
import IOKit.audio

/// Live capture state polled by the coordinator's one-second timer.
struct CaptureHealth: Equatable, Sendable {
    var capturesMicrophone = false
    /// Last microphone buffer of any loudness; the input delivers continuously.
    var lastMicrophoneBufferAt: Date?
    /// Last microphone buffer loud enough to be speech.
    var lastMicrophoneActivityAt: Date?
    /// Last audible computer buffer or speech-level microphone buffer; room
    /// noise does not count. Starts at the time the capture stream started.
    var lastSoundAt: Date?
    var lastWriteError: String?
    var lastWriteErrorAt: Date?
}

enum CaptureRestartError: Error, LocalizedError {
    case unsupported
    case stopped

    var errorDescription: String? {
        switch self {
        case .unsupported: "This recorder cannot restart capture."
        case .stopped: "The recording was stopped."
        }
    }
}

protocol AudioRecording: AnyObject, Sendable {
    var sourceWarning: String? { get }
    var lastMeetingAudioActivityAt: Date? { get }
    var captureHealth: CaptureHealth { get }
    var onStreamDied: ((Error) -> Void)? { get set }
    func start(
        session: RecordingSession,
        targetBundleID: String?,
        audioMode: RecordingAudioMode
    ) async throws
    /// Starts a new capture stream after the previous one died, appending to
    /// the same track files.
    func restart() async throws
    /// Ends the capture and closes its files. Nothing listens afterwards, even
    /// if it throws or a restart was under way.
    func stop() async throws
    /// Turns the closed capture files into the final tracks; can take minutes.
    func finishFiles() async throws
}

extension AudioRecording {
    var lastMeetingAudioActivityAt: Date? { nil }
    var captureHealth: CaptureHealth { CaptureHealth() }
    func restart() async throws { throw CaptureRestartError.unsupported }
    func finishFiles() async throws {}
}

final class AudioRecorder: NSObject, AudioRecording, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let audibleRMSThreshold: Float = 0.005
    /// Higher than `audibleRMSThreshold` so room noise picked up by the
    /// microphone does not keep a finished meeting recording alive.
    static let speechRMSThreshold: Float = 0.02

    struct MicrophoneDevice: Equatable, Sendable {
        enum Transport: Equatable, Sendable {
            case builtIn
            case wireless
            case virtual
            case physical
        }

        let uniqueID: String
        let transport: Transport
    }

    private var stream: SCStream?
    /// A start or restart that finishes after `stop` must not leave a stream on.
    private var isStopped = false
    // Writers and timeline are only touched on `queue`.
    private var micWriter: CaptureTrackWriter?
    private var systemWriter: CaptureTrackWriter?
    private var timeline = CaptureTimeline()
    private var session: RecordingSession?
    private var targetBundleID: String?
    private var audioMode: RecordingAudioMode = .microphoneAndSystem
    private let queue = DispatchQueue(label: "meetscribe.audio")
    private let stateLock = NSLock()
    private var sourceWarningValue: String?
    private var lastMeetingAudioActivityValue: Date?
    private var healthValue = CaptureHealth()
    var sourceWarning: String? {
        stateLock.withLock { sourceWarningValue }
    }
    var lastMeetingAudioActivityAt: Date? {
        stateLock.withLock { lastMeetingAudioActivityValue }
    }
    var captureHealth: CaptureHealth {
        stateLock.withLock { healthValue }
    }
    /// Fired when the capture stream dies out from under us (display sleep,
    /// permission revoked); audio written so far stays on disk.
    private var streamDiedHandler: ((Error) -> Void)?
    var onStreamDied: ((Error) -> Void)? {
        get { stateLock.withLock { streamDiedHandler } }
        set { stateLock.withLock { streamDiedHandler = newValue } }
    }

    func start(
        session: RecordingSession,
        targetBundleID: String? = nil,
        audioMode: RecordingAudioMode
    ) async throws {
        stateLock.withLock {
            sourceWarningValue = nil
            lastMeetingAudioActivityValue = nil
            healthValue = CaptureHealth()
            isStopped = false
        }
        try session.createFolder()
        self.session = session
        self.targetBundleID = targetBundleID
        self.audioMode = audioMode
        queue.sync {
            micWriter = CaptureTrackWriter(url: session.micCaptureURL)
            systemWriter = CaptureTrackWriter(url: session.systemCaptureURL)
            timeline = CaptureTimeline()
        }
        do {
            try await startStream()
        } catch {
            queue.sync { closeWriters() }
            try? session.finalizeCapturedTracks()
            self.session = nil
            throw error
        }
    }

    func restart() async throws {
        guard session != nil, stateLock.withLock({ stream == nil }) else { return }
        try await startStream()
    }

    private func startStream() async throws {
        let content = try await SCShareableContent.current
        guard let displayIndex = Self.preferredDisplayIndex(
            displayIDs: content.displays.map(\.displayID),
            mainDisplayID: CGMainDisplayID(),
            isBuiltIn: { CGDisplayIsBuiltin($0) != 0 })
        else {
            throw NSError(domain: "MeetScribe", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No display found (screen recording permission?)"])
        }
        let display = content.displays[displayIndex]
        let filter: SCContentFilter
        if let targetBundleID {
            guard let app = content.applications.first(where: { $0.bundleIdentifier == targetBundleID }) else {
                throw NSError(
                    domain: "MeetScribe",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey:
                        "The meeting app is no longer available as an audio source."])
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        } else {
            // Manual recording is explicitly presented as all-system-audio capture.
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        let capturesMicrophone = Self.configureMicrophoneCapture(
            config,
            requested: audioMode.capturesMicrophone)
        stateLock.withLock {
            healthValue.capturesMicrophone = capturesMicrophone
            if audioMode.capturesMicrophone, !capturesMicrophone {
                sourceWarningValue =
                    "Microphone capture was skipped to avoid taking over wireless headphones "
                    + "because no built-in or wired input was available. "
                    + "Computer audio is still being recorded."
            }
        }
        config.sampleRate = 48_000
        config.channelCount = 1
        // SCK requires a video stream; keep it tiny and never write it
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        // ScreenCaptureKit still produces the required tiny video stream. Attach
        // an output and discard its frames instead of making the framework report
        // a missing video output once per second.
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        if capturesMicrophone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        }
        try stateLock.withLock {
            guard !isStopped else { throw CaptureRestartError.stopped }
            self.stream = stream
        }
        do {
            try await stream.startCapture()
            try stateLock.withLock {
                guard !isStopped else { throw CaptureRestartError.stopped }
                let now = Date()
                lastMeetingAudioActivityValue = lastMeetingAudioActivityValue ?? now
                // Restart the microphone stall clock for the new stream.
                healthValue.lastMicrophoneBufferAt = now
                // An interruption is not silence.
                healthValue.lastSoundAt = now
            }
        } catch {
            try? await stream.stopCapture()
            stateLock.withLock { if self.stream === stream { self.stream = nil } }
            throw error
        }
    }

    func stop() async throws {
        let active = stateLock.withLock {
            isStopped = true
            let active = stream
            stream = nil
            return active
        }
        defer { queue.sync { closeWriters() } } // flush/close
        try await active?.stopCapture()
    }

    func finishFiles() async throws {
        guard let session else { return }
        try await Self.finalizeTracks(session)
    }

    private func closeWriters() {
        micWriter?.close()
        systemWriter?.close()
        micWriter = nil
        systemWriter = nil
    }

    /// AAC conversion of a long meeting takes seconds; keep it off the
    /// cooperative thread pool.
    private static func finalizeTracks(_ session: RecordingSession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try session.finalizeCapturedTracks()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: SCStreamDelegate
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let callback = stateLock.withLock {
            // A late callback of a replaced stream says nothing about the new one.
            guard self.stream === stream else { return nil as ((Error) -> Void)? }
            self.stream = nil
            return streamDiedHandler
        }
        callback?(error)
    }

    // MARK: SCStreamOutput
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio || type == .microphone,
              sampleBuffer.isValid,
              let pcm = sampleBuffer.asPCMBuffer else { return }
        let now = Date()
        let arrivalOffset = timeline.offset()
        let presentationTime = sampleBuffer.presentationTimeStamp.isNumeric
            ? sampleBuffer.presentationTimeStamp.seconds
            : nil
        let audible = type == .audio && Self.isAudible(pcm)
        let speaking = type == .microphone
            && Self.isAudible(pcm, rmsThreshold: Self.speechRMSThreshold)
        stateLock.withLock {
            if audible { lastMeetingAudioActivityValue = now }
            if audible || speaking { healthValue.lastSoundAt = now }
            if type == .microphone {
                healthValue.lastMicrophoneBufferAt = now
                if speaking { healthValue.lastMicrophoneActivityAt = now }
            }
        }
        do {
            let writer = type == .microphone ? micWriter : systemWriter
            try writer?.append(
                pcm,
                presentationTime: presentationTime,
                arrivalOffset: arrivalOffset)
        } catch {
            stateLock.withLock {
                sourceWarningValue = "A capture source failed: \(error.localizedDescription)"
                healthValue.lastWriteError = error.localizedDescription
                healthValue.lastWriteErrorAt = now
            }
        }
    }

    static func isAudible(
        _ pcm: AVAudioPCMBuffer,
        rmsThreshold: Float = audibleRMSThreshold
    ) -> Bool {
        guard pcm.frameLength > 0,
              pcm.format.commonFormat == .pcmFormatFloat32
        else { return pcm.frameLength > 0 }
        guard let channels = pcm.floatChannelData else { return true }
        let frameCount = Int(pcm.frameLength)
        let channelCount = Int(pcm.format.channelCount)
        let sampleCount = pcm.format.isInterleaved
            ? frameCount * channelCount
            : frameCount
        let buffers = pcm.format.isInterleaved ? 1 : channelCount
        var squareSum = 0.0
        var totalSamples = 0
        for channel in 0..<buffers {
            for index in 0..<sampleCount {
                let sample = Double(channels[channel][index])
                squareSum += sample * sample
            }
            totalSamples += sampleCount
        }
        guard totalSamples > 0 else { return false }
        return sqrt(squareSum / Double(totalSamples)) >= Double(rmsThreshold)
    }

    /// Audio capture must be anchored to a display even though MeetScribe never
    /// saves video. Prefer the built-in display so a flaky dock or external
    /// monitor hot-plug does not terminate an otherwise healthy recording.
    static func preferredDisplayIndex(
        displayIDs: [CGDirectDisplayID],
        mainDisplayID: CGDirectDisplayID,
        isBuiltIn: (CGDirectDisplayID) -> Bool
    ) -> Int? {
        displayIDs.firstIndex(where: isBuiltIn)
            ?? displayIDs.firstIndex(of: mainDisplayID)
            ?? displayIDs.indices.first
    }

    @discardableResult
    static func configureMicrophoneCapture(
        _ config: SCStreamConfiguration,
        requested: Bool,
        defaultDevice: MicrophoneDevice?,
        availableDevices: [MicrophoneDevice]
    ) -> Bool {
        guard requested,
              let device = preferredMicrophoneDevice(
                defaultDevice: defaultDevice,
                availableDevices: availableDevices)
        else {
            config.captureMicrophone = false
            config.microphoneCaptureDeviceID = nil
            return false
        }
        config.captureMicrophone = true
        config.microphoneCaptureDeviceID = device.uniqueID
        return true
    }

    static func preferredMicrophoneDevice(
        defaultDevice: MicrophoneDevice?,
        availableDevices: [MicrophoneDevice]
    ) -> MicrophoneDevice? {
        if let defaultDevice, defaultDevice.transport != .wireless {
            return defaultDevice
        }
        return availableDevices.first { $0.transport == .builtIn }
            ?? availableDevices.first { $0.transport == .physical }
    }

    private static func configureMicrophoneCapture(
        _ config: SCStreamConfiguration,
        requested: Bool
    ) -> Bool {
        guard requested else {
            config.captureMicrophone = false
            config.microphoneCaptureDeviceID = nil
            return false
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified)
        return configureMicrophoneCapture(
            config,
            requested: true,
            defaultDevice: AVCaptureDevice.default(for: .audio).map(microphoneDevice),
            availableDevices: discovery.devices.map(microphoneDevice))
    }

    private static func microphoneDevice(
        _ device: AVCaptureDevice
    ) -> MicrophoneDevice {
        MicrophoneDevice(
            uniqueID: device.uniqueID,
            transport: microphoneTransport(device.transportType))
    }

    static func microphoneTransport(
        _ rawValue: Int32
    ) -> MicrophoneDevice.Transport {
        switch Int(rawValue) {
        case kIOAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kIOAudioDeviceTransportTypeBluetooth,
             kIOAudioDeviceTransportTypeWireless:
            return .wireless
        case kIOAudioDeviceTransportTypeVirtual:
            return .virtual
        default:
            return .physical
        }
    }

    /// Offline mix mic + system into audio.m4a after stop. Both tracks share
    /// the capture timeline (see `CaptureTrackWriter`), so they start at zero.
    static func mix(session: RecordingSession) async throws {
        let comp = AVMutableComposition()
        for url in [session.micURL, session.systemURL]
        where FileManager.default.fileExists(atPath: url.path) {
            let asset = AVURLAsset(url: url)
            guard let srcTrack = try await asset.loadTracks(withMediaType: .audio).first,
                  let dstTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let duration = try await asset.load(.duration)
            try dstTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: srcTrack, at: .zero)
        }
        let partial = session.assetDir.appendingPathComponent("audio.partial.m4a")
        try? FileManager.default.removeItem(at: partial)
        do {
            try await encodeMix(of: comp, to: partial)
            // Atomic replace after a complete encode: a failed retry keeps the
            // previous file.
            guard rename(partial.path, session.mixURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        try session.secureFile(session.mixURL)
    }

    /// Same bitrate as the source tracks. The system export preset writes about
    /// 256 kbps, four times the size of a track with no gain for speech.
    static let mixBitRate = 64_000

    private static func encodeMix(of composition: AVComposition, to url: URL) async throws {
        let tracks = try await composition.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw MixError.noAudio }
        let reader = try AVAssetReader(asset: composition)
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: tracks,
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: mixBitRate,
            ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard reader.startReading() else { throw reader.error ?? MixError.encodingFailed }
        guard writer.startWriting() else { throw writer.error ?? MixError.encodingFailed }
        writer.startSession(atSourceTime: .zero)

        let pump = MixPump(output: output, input: input)
        await withCheckedContinuation { continuation in
            pump.run { continuation.resume() }
        }
        guard reader.status == .completed else {
            writer.cancelWriting()
            throw reader.error ?? writer.error ?? MixError.encodingFailed
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MixError.encodingFailed
        }
    }

    enum MixError: Error, LocalizedError {
        case noAudio
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .noAudio: "The recording has no audio track to combine."
            case .encodingFailed: "The combined audio could not be encoded."
            }
        }
    }

    /// Feeds the encoder on its own queue; AVFoundation calls back whenever the
    /// writer can take more data.
    private final class MixPump: @unchecked Sendable {
        private let output: AVAssetReaderOutput
        private let input: AVAssetWriterInput
        private let queue = DispatchQueue(label: "meetscribe.mix", qos: .userInitiated)
        private var finished = false

        init(output: AVAssetReaderOutput, input: AVAssetWriterInput) {
            self.output = output
            self.input = input
        }

        func run(completion: @escaping @Sendable () -> Void) {
            input.requestMediaDataWhenReady(on: queue) { [self] in
                guard !finished else { return }
                while input.isReadyForMoreMediaData {
                    if let buffer = output.copyNextSampleBuffer(), input.append(buffer) { continue }
                    finished = true
                    input.markAsFinished()
                    completion()
                    return
                }
            }
        }
    }
}

extension CMSampleBuffer {
    var asPCMBuffer: AVAudioPCMBuffer? {
        try? withAudioBufferList { list, _ -> AVAudioPCMBuffer? in
            guard let absd = formatDescription?.audioStreamBasicDescription else { return nil }
            guard let format = AVAudioFormat(standardFormatWithSampleRate: absd.mSampleRate,
                                             channels: absd.mChannelsPerFrame) else { return nil }
            return AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer)
        } ?? nil
    }
}
