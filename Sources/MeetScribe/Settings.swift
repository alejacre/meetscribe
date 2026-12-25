import Foundation

enum RecordingAudioMode: String, CaseIterable, Identifiable, Sendable {
    case microphoneAndSystem
    case systemOnly

    var id: Self { self }

    var displayName: String {
        switch self {
        case .microphoneAndSystem:
            "Computer + microphone"
        case .systemOnly:
            "Computer audio only"
        }
    }

    var capturesMicrophone: Bool {
        self == .microphoneAndSystem
    }
}

struct Settings: @unchecked Sendable {
    static let outputFolderChanged = Notification.Name("meetscribe.outputFolderChanged")

    private let d: UserDefaults
    init(defaults: UserDefaults = .standard) { self.d = defaults }

    private enum Key {
        static let outputFolder = "outputFolder"
        static let whisperModel = "whisperModel"
        static let mlxWhisperPath = "mlxWhisperPath"
        static let claudeCleanupEnabled = "claudeCleanupEnabled"
        static let agentConfiguration = "agentConfiguration.v1"
        static let meetingRules = "meetingRules.v1"
        static let destinations = "destinationConfiguration.v1"
        static let retention = "retentionConfiguration.v1"
        static let recordingAudioMode = "recordingAudioMode"
        static let hotKeyEnabled = "hotKeyEnabled"
        static let setupCompleted = "setupCompleted"
        static let screenPermissionRequested = "screenPermissionRequested"
    }

    var outputFolder: URL {
        get { d.string(forKey: Key.outputFolder).map { URL(fileURLWithPath: $0) }
              ?? URL(fileURLWithPath: NSHomeDirectory() + "/Recordings") }
        set {
            let path = newValue.standardizedFileURL.path
            guard d.string(forKey: Key.outputFolder) != path else { return }
            d.set(path, forKey: Key.outputFolder)
            NotificationCenter.default.post(name: Self.outputFolderChanged, object: nil)
        }
    }
    var whisperModel: String {
        get { d.string(forKey: Key.whisperModel) ?? "mlx-community/whisper-large-v3-turbo" }
        set { d.set(newValue, forKey: Key.whisperModel) }
    }
    var mlxWhisperPath: String {
        // Default matches `uv tool install mlx-whisper` (the setup wizard's installer);
        // the wizard overwrites this with the resolved path once it locates the binary.
        get { d.string(forKey: Key.mlxWhisperPath)
              ?? NSHomeDirectory() + "/.local/bin/mlx_whisper" }
        set { d.set(newValue, forKey: Key.mlxWhisperPath) }
    }

    var agentConfiguration: AgentConfiguration {
        get {
            if let stored: AgentConfiguration = decode(Key.agentConfiguration) {
                // Rewrites a removed provider name once. The menu reads this often.
                if (try? JSONEncoder().encode(stored)) != d.data(forKey: Key.agentConfiguration) {
                    encode(stored, forKey: Key.agentConfiguration)
                }
                if d.object(forKey: Key.claudeCleanupEnabled) != nil {
                    d.removeObject(forKey: Key.claudeCleanupEnabled)
                }
                return stored
            }
            guard d.object(forKey: Key.claudeCleanupEnabled) != nil else { return .disabled }
            let migrated = d.object(forKey: Key.claudeCleanupEnabled) as? Bool == true
                ? AgentConfiguration.kiroCLI
                : AgentConfiguration.disabled
            encode(migrated, forKey: Key.agentConfiguration)
            d.removeObject(forKey: Key.claudeCleanupEnabled)
            return migrated
        }
        set {
            encode(newValue, forKey: Key.agentConfiguration)
            d.removeObject(forKey: Key.claudeCleanupEnabled)
        }
    }

    var meetingRules: [MeetingRule] {
        get {
            MeetingApps.merged(with: decode(Key.meetingRules) ?? [])
        }
        set {
            encode(newValue, forKey: Key.meetingRules)
        }
    }

    var destinationConfiguration: DestinationConfiguration {
        get { decode(Key.destinations) ?? DestinationConfiguration() }
        set { encode(newValue, forKey: Key.destinations) }
    }

    var retentionConfiguration: RetentionConfiguration {
        get { decode(Key.retention) ?? RetentionConfiguration() }
        set { encode(newValue, forKey: Key.retention) }
    }

    var recordingAudioMode: RecordingAudioMode {
        get {
            d.string(forKey: Key.recordingAudioMode)
                .flatMap(RecordingAudioMode.init(rawValue:))
                ?? .microphoneAndSystem
        }
        set { d.set(newValue.rawValue, forKey: Key.recordingAudioMode) }
    }

    var hotKeyEnabled: Bool {
        get { d.object(forKey: Key.hotKeyEnabled) as? Bool ?? true }
        set { d.set(newValue, forKey: Key.hotKeyEnabled) }
    }
    var setupCompleted: Bool {
        get { d.object(forKey: Key.setupCompleted) as? Bool ?? false }
        set { d.set(newValue, forKey: Key.setupCompleted) }
    }
    var screenPermissionRequested: Bool {
        get { d.object(forKey: Key.screenPermissionRequested) as? Bool ?? false }
        set { d.set(newValue, forKey: Key.screenPermissionRequested) }
    }

    private func decode<T: Decodable>(_ key: String) -> T? {
        guard let data = d.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func encode<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        d.set(data, forKey: key)
    }
}
