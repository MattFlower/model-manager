import SwiftUI
import ModelVaultCore

struct SettingsView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var bindableState = state

        Form {
            Section("Network Share Vault") {
                HStack {
                    Text(state.config.vaultPath ?? "Not Configured")
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if state.isSettingUpVault { ProgressView().controlSize(.small) }
                    Button("Choose…") {
                        if let url = state.pickFolder(title: "Choose Vault Location on Network Share", startingAt: URL(fileURLWithPath: "/Volumes")) {
                            state.setVaultFolder(url: url)
                        }
                    }
                }
                HStack {
                    Circle()
                        .fill(state.isVaultConnected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(state.isVaultConnected ? "Mounted & Accessible" : state.isFindingVault ? "Checking…" : "Not Currently Mounted")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Transfer Safety") {
                LabeledContent("Verification Mode", value: VerificationMode.fullReadBackSHA256.displayName)

                Picker("After Verified Archive", selection: $bindableState.config.cleanupMode) {
                    ForEach(LocalCleanupMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: state.config.cleanupMode) { _, _ in state.saveConfig() }

                Picker("When Restoring", selection: $bindableState.config.restoreBehavior) {
                    ForEach(RestoreBehavior.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: state.config.restoreBehavior) { _, _ in state.saveConfig() }

                Picker("Bandwidth Limit", selection: Binding(
                    get: { state.config.bandwidthLimitMBps ?? 0 },
                    set: {
                        state.config.bandwidthLimitMBps = $0 == 0 ? nil : $0
                        state.saveConfig()
                    }
                )) {
                    Text("Unlimited").tag(0)
                    Text("25 MB/s").tag(25)
                    Text("50 MB/s").tag(50)
                    Text("100 MB/s").tag(100)
                    Text("250 MB/s").tag(250)
                }
            }

            Section("Custom Model Folders") {
                if state.config.customFolders.isEmpty {
                    Text("No custom folders added.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let folders = state.config.customFolders
                    // Not by path, because two folders can have paths that are equal as strings but not as bytes.
                    ForEach(Array(zip(folders, MessageText.distinctLines(folders)).enumerated()), id: \.offset) { _, row in
                        let (folder, shownPath) = row
                        HStack {
                            Text(shownPath)
                                .font(.caption.monospaced())
                            Spacer()
                            Button("Remove", role: .destructive) {
                                state.removeCustomFolder(folder)
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Button("Add Folder…") {
                    if let url = state.pickFolder(title: "Add Custom Model Directory") {
                        state.addCustomFolder(url.path)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
