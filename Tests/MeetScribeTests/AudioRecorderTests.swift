import XCTest
import AVFoundation
import ScreenCaptureKit
import IOKit.audio
@testable import MeetScribe

final class AudioRecorderTests: XCTestCase {
    func testPreferredDisplayUsesBuiltInBeforeExternalMainDisplay() {
        let displayIDs: [CGDirectDisplayID] = [30, 10]

        let index = AudioRecorder.preferredDisplayIndex(
            displayIDs: displayIDs,
            mainDisplayID: 30,
            isBuiltIn: { $0 == 10 })

        XCTAssertEqual(index, 1)
    }

    func testPreferredDisplayFallsBackToMainThenFirstAvailable() {
        let displayIDs: [CGDirectDisplayID] = [30, 40]

        XCTAssertEqual(
            AudioRecorder.preferredDisplayIndex(
                displayIDs: displayIDs,
                mainDisplayID: 40,
                isBuiltIn: { _ in false }),
            1)
        XCTAssertEqual(
            AudioRecorder.preferredDisplayIndex(
                displayIDs: displayIDs,
                mainDisplayID: 50,
                isBuiltIn: { _ in false }),
            0)
        XCTAssertNil(
            AudioRecorder.preferredDisplayIndex(
                displayIDs: [],
                mainDisplayID: 50,
                isBuiltIn: { _ in false }))
    }

    func testMicrophoneCaptureUsesBuiltInInsteadOfWirelessDefault() {
        let config = SCStreamConfiguration()
        let airPods = AudioRecorder.MicrophoneDevice(
            uniqueID: "airpods",
            transport: .wireless)
        let builtIn = AudioRecorder.MicrophoneDevice(
            uniqueID: "built-in",
            transport: .builtIn)

        let enabled = AudioRecorder.configureMicrophoneCapture(
            config,
            requested: true,
            defaultDevice: airPods,
            availableDevices: [airPods, builtIn])

        XCTAssertTrue(enabled)
        XCTAssertTrue(config.captureMicrophone)
        XCTAssertEqual(config.microphoneCaptureDeviceID, builtIn.uniqueID)
    }

    func testMicrophoneCapturePreservesNonWirelessDefault() {
        let config = SCStreamConfiguration()
        let usb = AudioRecorder.MicrophoneDevice(
            uniqueID: "usb",
            transport: .physical)
        let builtIn = AudioRecorder.MicrophoneDevice(
            uniqueID: "built-in",
            transport: .builtIn)

        let enabled = AudioRecorder.configureMicrophoneCapture(
            config,
            requested: true,
            defaultDevice: usb,
            availableDevices: [builtIn, usb])

        XCTAssertTrue(enabled)
        XCTAssertEqual(config.microphoneCaptureDeviceID, usb.uniqueID)
    }

    func testMicrophoneCaptureFallsBackToPhysicalInputWithoutBuiltIn() {
        let config = SCStreamConfiguration()
        let airPods = AudioRecorder.MicrophoneDevice(
            uniqueID: "airpods",
            transport: .wireless)
        let usb = AudioRecorder.MicrophoneDevice(
            uniqueID: "usb",
            transport: .physical)

        let enabled = AudioRecorder.configureMicrophoneCapture(
            config,
            requested: true,
            defaultDevice: airPods,
            availableDevices: [airPods, usb])

        XCTAssertTrue(enabled)
        XCTAssertEqual(config.microphoneCaptureDeviceID, usb.uniqueID)
    }

    func testMicrophoneCaptureDisablesInputWhenOnlyWirelessDeviceExists() {
        let config = SCStreamConfiguration()
        let airPods = AudioRecorder.MicrophoneDevice(
            uniqueID: "airpods",
            transport: .wireless)

        let enabled = AudioRecorder.configureMicrophoneCapture(
            config,
            requested: true,
            defaultDevice: airPods,
            availableDevices: [airPods])

        XCTAssertFalse(enabled)
        XCTAssertFalse(config.captureMicrophone)
        XCTAssertNil(config.microphoneCaptureDeviceID)
    }

    func testMicrophoneCaptureStaysDisabledWhenNotRequested() {
        let config = SCStreamConfiguration()
        let builtIn = AudioRecorder.MicrophoneDevice(
            uniqueID: "built-in",
            transport: .builtIn)

        let enabled = AudioRecorder.configureMicrophoneCapture(
            config,
            requested: false,
            defaultDevice: builtIn,
            availableDevices: [builtIn])

        XCTAssertFalse(enabled)
        XCTAssertFalse(config.captureMicrophone)
        XCTAssertNil(config.microphoneCaptureDeviceID)
    }

    func testMicrophoneTransportClassifiesCoreAudioDeviceTypes() {
        XCTAssertEqual(
            AudioRecorder.microphoneTransport(
                Int32(kIOAudioDeviceTransportTypeBuiltIn)),
            .builtIn)
        XCTAssertEqual(
            AudioRecorder.microphoneTransport(
                Int32(kIOAudioDeviceTransportTypeBluetooth)),
            .wireless)
        XCTAssertEqual(
            AudioRecorder.microphoneTransport(
                Int32(kIOAudioDeviceTransportTypeWireless)),
            .wireless)
        XCTAssertEqual(
            AudioRecorder.microphoneTransport(
                Int32(kIOAudioDeviceTransportTypeVirtual)),
            .virtual)
        XCTAssertEqual(
            AudioRecorder.microphoneTransport(
                Int32(kIOAudioDeviceTransportTypeUSB)),
            .physical)
    }

    func testIdleRecorderStoresCallbackAndStopsIdempotently() async throws {
        let recorder = AudioRecorder()
        recorder.onStreamDied = { _ in }

        XCTAssertNotNil(recorder.onStreamDied)
        XCTAssertNil(recorder.sourceWarning)

        try await recorder.stop()
        try await recorder.stop()

        recorder.onStreamDied = nil
        XCTAssertNil(recorder.onStreamDied)
    }

    func testAudibleAudioUsesRMSAcrossTheBuffer() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(
                standardFormatWithSampleRate: 48_000,
                channels: 1))
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: 480))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)

        samples.initialize(repeating: 0.001, count: Int(buffer.frameLength))
        XCTAssertFalse(AudioRecorder.isAudible(buffer))

        samples.initialize(repeating: 0.02, count: Int(buffer.frameLength))
        XCTAssertTrue(AudioRecorder.isAudible(buffer))
    }

    func testAudibleAudioFailsSafeForUnsupportedFormats() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 48_000,
                channels: 1,
                interleaved: false))
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: 1))
        buffer.frameLength = 1

        XCTAssertTrue(AudioRecorder.isAudible(buffer))
    }

    func testMixCreatesPrivateAudioFromAvailableTrack() async throws {
        try await assertMixCreatesPrivateAudio(using: \.micURL)
        try await assertMixCreatesPrivateAudio(using: \.systemURL)
    }

    func testMixKeepsBothTracksAtSpeechBitrateAndReplacesOldFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-audio-mix-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: nil)
        try session.createFolder()
        // Tones in different halves, so the mix has sound throughout only when
        // both tracks made it in.
        try writeToneM4A(to: session.micURL, seconds: 10, audible: 0..<5)
        try writeToneM4A(to: session.systemURL, seconds: 10, audible: 5..<10)
        try Data("old".utf8).write(to: session.mixURL)

        try await AudioRecorder.mix(session: session)

        let mix = try AVAudioFile(forReading: session.mixURL)
        XCTAssertEqual(Double(mix.length) / mix.processingFormat.sampleRate, 10, accuracy: 0.2)
        for second in [2.0, 7.0] {
            mix.framePosition = AVAudioFramePosition(second * mix.processingFormat.sampleRate)
            let buffer = try XCTUnwrap(
                AVAudioPCMBuffer(pcmFormat: mix.processingFormat, frameCapacity: 4_800))
            try mix.read(into: buffer, frameCount: 4_800)
            XCTAssertTrue(AudioRecorder.isAudible(buffer), "silent at \(second) s")
        }
        let size = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: session.mixURL.path)[.size] as? NSNumber)
        XCTAssertLessThan(size.intValue * 8 / 10, 96_000)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: session.assetDir.path)
                .filter { $0.contains("partial") },
            [])
    }

    func testMixWithoutTracksFailsAndKeepsPreviousFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-audio-mix-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: nil)
        try session.createFolder()
        try Data("old".utf8).write(to: session.mixURL)

        do {
            try await AudioRecorder.mix(session: session)
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is AudioRecorder.MixError, "\(error)")
        }

        XCTAssertEqual(try Data(contentsOf: session.mixURL), Data("old".utf8))
    }

    private func writeToneM4A(
        to url: URL,
        seconds: Int,
        audible: Range<Int>
    ) throws {
        let rate = 48_000
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ],
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for second in 0..<seconds {
            for index in 0..<rate {
                samples[index] = audible.contains(second)
                    ? 0.3 * sin(2 * .pi * 440 * Float(index) / Float(rate))
                    : 0
            }
            try file.write(from: buffer)
        }
    }

    private func assertMixCreatesPrivateAudio(
        using track: KeyPath<RecordingSession, URL>
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "meetscribe-audio-mix-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(),
            appName: nil)
        try session.createFolder()
        try writeSilentM4A(to: session[keyPath: track])

        try await AudioRecorder.mix(session: session)

        XCTAssertTrue(FileManager.default.fileExists(atPath: session.mixURL.path))
        let mode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: session.mixURL.path)[.posixPermissions]
                as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
    }

    private func writeSilentM4A(to url: URL) throws {
        let sampleRate = 48_000.0
        let format = try XCTUnwrap(
            AVAudioFormat(
                standardFormatWithSampleRate: sampleRate,
                channels: 1))
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ],
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(sampleRate / 10)))
        buffer.frameLength = buffer.frameCapacity
        if let channel = buffer.floatChannelData?.pointee {
            channel.initialize(
                repeating: 0,
                count: Int(buffer.frameLength))
        }
        try file.write(from: buffer)
    }
}
