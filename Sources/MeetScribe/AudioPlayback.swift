import AVFoundation
import SwiftUI

/// Plays a recording's combined audio inside the browser. The transcript's
/// timestamps share the recording clock, so a turn can start playback at its
/// own moment.
@MainActor
final class AudioPlayback: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var error: String?

    private var recordingID: String?
    private var url: URL?
    private var player: AVAudioPlayer?
    private var ticker: Timer?

    /// Opens a recording's audio. The same recording under a new path (a
    /// finished transcription renames it) keeps playing: its file is open.
    func select(_ newURL: URL?, recordingID newID: String?) {
        guard newURL != url || newID != recordingID else { return }
        let isRename = newID != nil && newID == recordingID && newURL != nil && player != nil
        recordingID = newID
        url = newURL
        if isRename { return }
        stop()
        player = nil
        currentTime = 0
        duration = 0
        error = nil
        _ = loadedPlayer()
    }

    func toggle() {
        if isPlaying { pause() } else { play(from: nil) }
    }

    func play(from time: TimeInterval?) {
        guard let player = loadedPlayer() else { return }
        if let time { seek(to: time) }
        guard player.play() else {
            error = "The audio could not be played."
            return
        }
        error = nil
        isPlaying = true
        ticker?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    func seek(to time: TimeInterval) {
        guard let player = loadedPlayer() else { return }
        player.currentTime = min(max(0, time), max(0, player.duration - 0.1))
        currentTime = player.currentTime
    }

    func pause() {
        player?.pause()
        ticker?.invalidate()
        ticker = nil
        isPlaying = false
    }

    func stop() {
        pause()
        player?.stop()
    }

    private func loadedPlayer() -> AVAudioPlayer? {
        if let player { return player }
        guard let url else { return nil }
        do {
            let loaded = try AVAudioPlayer(contentsOf: url)
            player = loaded
            duration = loaded.duration
            error = nil
            return loaded
        } catch {
            self.error = "The audio could not be opened: \(error.localizedDescription)"
            return nil
        }
    }

    private func tick() {
        guard let player else { return }
        if player.isPlaying {
            currentTime = player.currentTime
        } else {
            // Reached the end.
            pause()
            currentTime = 0
        }
    }
}

struct AudioPlaybackBar: View {
    @ObservedObject var playback: AudioPlayback

    var body: some View {
        HStack(spacing: 12) {
            Button(action: playback.toggle) {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .help(playback.isPlaying ? "Pause" : "Play recording")
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play recording")
            if let error = playback.error {
                Text(error)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Spacer()
            } else {
                Slider(
                    value: Binding(
                        get: { playback.currentTime },
                        set: { playback.seek(to: $0) }),
                    in: 0...max(playback.duration, 1))
                    .controlSize(.small)
                    .accessibilityLabel("Playback position")
                Text(timeText)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var timeText: String {
        let position = TranscriptFormatter.hms(playback.currentTime)
        return playback.duration > 0
            ? "\(position) / \(TranscriptFormatter.hms(playback.duration))"
            : position
    }
}
