import AVFoundation
import Foundation

/// Shared recording clock. The first buffer of any track defines time zero, so
/// a track that starts later gets leading silence and both tracks line up when
/// they are mixed or transcribed.
final class CaptureTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var origin: TimeInterval?

    /// Seconds between the first buffer of the recording and `time`.
    func offset(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        lock.withLock {
            let start = origin ?? time
            origin = start
            return max(0, time - start)
        }
    }
}

/// Writes one captured track as 16-bit linear PCM in a CAF file.
///
/// AAC in an MPEG-4 container is unreadable until the writer closes it, so a
/// crash, force quit, or power loss used to lose the whole meeting. A CAF whose
/// writer never closed stays readable up to the last flushed buffer; `finalize`
/// converts it to the compact `.m4a` the rest of the pipeline reads.
///
/// Buffers are placed on the recording timeline: the first buffer is aligned by
/// arrival time, later gaps are measured with the track's own presentation
/// timestamps and filled with silence so long sessions do not drift.
final class CaptureTrackWriter {
    static let minimumGapSeconds = 0.05
    static let maximumGapSeconds: TimeInterval = 4 * 60 * 60
    private static let silenceChunkFrames: AVAudioFrameCount = 48_000

    let url: URL
    private var file: AVAudioFile?
    private var timelineBase: Double?
    private(set) var framesWritten: AVAudioFramePosition = 0
    private var converter: AVAudioConverter?

    init(url: URL) {
        self.url = url
    }

    func append(
        _ pcm: AVAudioPCMBuffer,
        presentationTime: Double?,
        arrivalOffset: TimeInterval
    ) throws {
        let file = try openFile(format: pcm.format)
        let format = file.processingFormat
        let pcm = try converted(pcm, to: format)
        if let presentationTime, presentationTime.isFinite {
            let base = timelineBase ?? (arrivalOffset - presentationTime)
            timelineBase = base
            let padding = Self.paddingFrames(
                timelinePosition: presentationTime + base,
                framesWritten: framesWritten,
                sampleRate: format.sampleRate)
            if padding > 0 {
                try writeSilence(frames: padding, format: format, to: file)
            }
        }
        try file.write(from: pcm)
        framesWritten += AVAudioFramePosition(pcm.frameLength)
    }

    func close() {
        file = nil
    }

    /// Silence needed before a buffer that belongs at `timelinePosition` seconds.
    /// Ignores jitter below `minimumGapSeconds`, overlaps, and implausible gaps
    /// (a clock jump must not write hours of silence).
    static func paddingFrames(
        timelinePosition: TimeInterval,
        framesWritten: AVAudioFramePosition,
        sampleRate: Double
    ) -> AVAudioFramePosition {
        guard timelinePosition.isFinite, sampleRate > 0 else { return 0 }
        let expected = AVAudioFramePosition((timelinePosition * sampleRate).rounded())
        let gap = expected - framesWritten
        guard Double(gap) >= minimumGapSeconds * sampleRate,
              Double(gap) <= maximumGapSeconds * sampleRate
        else { return 0 }
        return gap
    }

    static func isReadableAudio(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let file = try? AVAudioFile(forReading: url)
        else { return false }
        return file.length > 0
    }

    /// Converts a capture file into AAC `.m4a` and removes the capture.
    /// The destination only appears through an atomic move after a complete
    /// conversion, so an existing destination means a previous run finished.
    /// An unreadable capture is left in place and reported.
    static func finalize(capture: URL, into destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: capture.path) else { return }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: capture)
            return
        }
        let source = try AVAudioFile(forReading: capture)
        guard source.length > 0 else {
            try fm.removeItem(at: capture)
            return
        }
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(
                destination.deletingPathExtension().lastPathComponent + ".partial.m4a")
        try? fm.removeItem(at: partial)
        do {
            let format = source.processingFormat
            var output: AVAudioFile? = try AVAudioFile(
                forWriting: partial,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                    AVEncoderBitRateKey: 64_000,
                ],
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved)
            try fm.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: partial.path)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536)
            else { throw CaptureFinalizationError.bufferUnavailable }
            while source.framePosition < source.length {
                try source.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                try output?.write(from: buffer)
            }
            output = nil // closing writes the MPEG-4 index
            try fm.moveItem(at: partial, to: destination)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        try fm.removeItem(at: capture)
    }

    /// A restarted capture may come from another input (headphones unplugged,
    /// another microphone) with its own format. The file keeps the first one, so
    /// writing the new buffers as they are would change their speed.
    private func converted(
        _ pcm: AVAudioPCMBuffer,
        to format: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        guard pcm.format != format else { return pcm }
        if converter?.inputFormat != pcm.format {
            converter = AVAudioConverter(from: pcm.format, to: format)
            converter?.downmix = true // the voice can be on any input channel
        }
        let ratio = format.sampleRate / pcm.format.sampleRate
        let capacity = AVAudioFrameCount((Double(pcm.frameLength) * ratio).rounded(.up)) + 64
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { throw CaptureFinalizationError.bufferUnavailable }
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = pcm
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            status.pointee = pending == nil ? .noDataNow : .haveData
            defer { pending = nil }
            return pending
        }
        if let conversionError { throw conversionError }
        return output
    }

    private func openFile(format: AVAudioFormat) throws -> AVAudioFile {
        if let file { return file }
        let created = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ],
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: url.path)
        file = created
        return created
    }

    private func writeSilence(
        frames: AVAudioFramePosition,
        format: AVAudioFormat,
        to file: AVAudioFile
    ) throws {
        let capacity = AVAudioFrameCount(min(frames, AVAudioFramePosition(Self.silenceChunkFrames)))
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { throw CaptureFinalizationError.bufferUnavailable }
        // New PCM buffers are zero-filled: silence for every sample format.
        var remaining = frames
        while remaining > 0 {
            let chunk = AVAudioFrameCount(min(remaining, AVAudioFramePosition(capacity)))
            silence.frameLength = chunk
            try file.write(from: silence)
            remaining -= AVAudioFramePosition(chunk)
            framesWritten += AVAudioFramePosition(chunk)
        }
    }
}

enum CaptureFinalizationError: Error, LocalizedError {
    case bufferUnavailable

    var errorDescription: String? {
        "Could not allocate an audio buffer while saving the recording."
    }
}

extension RecordingSession {
    /// Crash-tolerant capture files written while recording.
    var micCaptureURL: URL { assetDir.appendingPathComponent("mic.caf") }
    var systemCaptureURL: URL { assetDir.appendingPathComponent("system.caf") }

    /// Converts any capture files into the `.m4a` tracks (both in parallel,
    /// about 8 s per hour of audio each). Idempotent; converts every readable
    /// track even when another one fails, then reports the first failure.
    func finalizeCapturedTracks() throws {
        let tracks = [(micCaptureURL, micURL), (systemCaptureURL, systemURL)]
        let lock = NSLock()
        nonisolated(unsafe) var errors: [Int: Error] = [:]
        DispatchQueue.concurrentPerform(iterations: tracks.count) { index in
            let (capture, track) = tracks[index]
            do {
                try CaptureTrackWriter.finalize(capture: capture, into: track)
                try secureFile(track)
            } catch {
                lock.withLock { errors[index] = error }
            }
        }
        if let firstError = errors.sorted(by: { $0.key < $1.key }).first?.value {
            throw firstError
        }
    }

    /// True when at least one transcribable track can be opened.
    var hasReadableAudio: Bool {
        [micURL, systemURL].contains(where: CaptureTrackWriter.isReadableAudio)
    }
}
