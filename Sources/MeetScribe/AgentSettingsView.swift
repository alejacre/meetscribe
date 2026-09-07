import SwiftUI

struct AgentSettingsPane: View {
    @State private var settings = Settings()
    @State private var configuration = AgentConfiguration.disabled
    @State private var loaded = false

    init(
        settings: Settings = Settings(),
        configuration: AgentConfiguration = .disabled,
        loaded: Bool = false
    ) {
        _settings = State(initialValue: settings)
        _configuration = State(initialValue: configuration)
        _loaded = State(initialValue: loaded)
    }

    var body: some View {
        Form {
            Section("Transcript processing") {
                Picker("Agent", selection: $configuration.provider) {
                    ForEach(AgentProviderKind.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .onChange(of: configuration.provider) { _, _ in save() }

                switch configuration.provider {
                case .disabled:
                    Text("Transcripts stay as locally generated Whisper output.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .kiroCLI:
                    Text(
                        "Uses a temporary, tool-free Kiro CLI agent. MeetScribe validates the output "
                            + "and deletes the temporary local Kiro session after processing."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Privacy") {
                Text(
                    "When Kiro is enabled, MeetScribe sends the complete transcript to the service "
                        + "configured by your local Kiro installation."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            configuration = settings.agentConfiguration
            loaded = true
        }
    }

    private func save() {
        guard loaded else { return }
        settings.agentConfiguration = configuration
    }
}
