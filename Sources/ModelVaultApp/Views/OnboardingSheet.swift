import SwiftUI
import ModelVaultCore

struct OnboardingSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var step = 0

    var body: some View {
        @Bindable var bindableState = state

        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                if let appIcon = AppIcon.image {
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 52, height: 52)
                } else {
                    Image(systemName: "externaldrive.badge.checkmark")
                        .font(.largeTitle)
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to ModelVault")
                        .font(.title2.weight(.bold))
                    Text("Safely offload local AI models to your network share and restore them anytime.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            switch step {
            case 0:
                stepOneDiscovery
            case 1:
                stepTwoSharePicker
            default:
                stepThreeSafetyDefaults
            }

            Spacer()
            Divider()

            HStack {
                Text("Step \(step + 1) of 3")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if step > 0 {
                    Button("Back") { step -= 1 }
                }
                if step < 2 {
                    Button("Continue") { step += 1 }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Finish Setup") {
                        state.completeOnboarding()
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(24)
        .frame(width: 560, height: 420)
    }

    private var stepOneDiscovery: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("1. Local Models Discovered")
                .font(.headline)

            if state.isScanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning Hugging Face, Ollama, oMLX, ComfyUI, MTPLX, and more…")
                        .font(.callout)
                }
            } else {
                Text("Found **\(state.nonStubEntries.count) model(s)** using **\(ByteFormatting.format(state.totalLocalModelBytes))** on your Mac.")
                    .font(.callout)

                if state.orphanedLocalBytes > 0 {
                    Label(
                        "\(ByteFormatting.format(state.orphanedLocalBytes)) comes from uninstalled apps (such as MTPLX) — easy wins for offloading.",
                        systemImage: "sparkles"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(8)
                    .background(.orange.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(state.activeProviders) { provider in
                            HStack {
                                Label(provider.displayName, systemImage: provider.systemImage)
                                if state.providerInstallStatus(provider) == .notInstalled {
                                    Text("Uninstalled")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Spacer()
                                Text(ByteFormatting.format(state.localBytes(for: provider)))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            .font(.callout)
                        }
                    }
                }
                .frame(maxHeight: 150)
            }
        }
    }

    private var stepTwoSharePicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("2. Choose Your Mounted Network Share")
                .font(.headline)
            Text("Select a mounted SMB/NFS volume under `/Volumes` where ModelVault will store your cold archive.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if !state.mountedExternalVolumes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(state.mountedExternalVolumes) { vol in
                        Button {
                            // Without `isDirectory`, this would ask the volume, and block while that is slow to answer.
                            state.setVaultFolder(url: URL(fileURLWithPath: vol.mountPath, isDirectory: true))
                        } label: {
                            HStack {
                                Image(systemName: vol.isLocal ? "externaldrive" : "externaldrive.connected.to.line.below")
                                Text(vol.name)
                                    .fontWeight(.medium)
                                Spacer()
                                Text("\(ByteFormatting.format(vol.availableBytes)) free")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            .padding(8)
                            .background(.quaternary.opacity(0.5))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack {
                Text(state.config.vaultPath ?? "No share selected yet")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if state.isSettingUpVault { ProgressView().controlSize(.small) }
                Button("Browse…") {
                    if let url = state.pickFolder(title: "Select Network Share or Vault Folder", startingAt: URL(fileURLWithPath: "/Volumes")) {
                        state.setVaultFolder(url: url)
                    }
                }
            }
        }
    }

    private var stepThreeSafetyDefaults: some View {
        @Bindable var bindableState = state
        return VStack(alignment: .leading, spacing: 14) {
            Text("3. Safety Defaults")
                .font(.headline)

            Form {
                LabeledContent("Verification", value: VerificationMode.fullReadBackSHA256.displayName)
                Picker("Local Cleanup", selection: $bindableState.config.cleanupMode) {
                    ForEach(LocalCleanupMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Picker("Restore Behavior", selection: $bindableState.config.restoreBehavior) {
                    ForEach(RestoreBehavior.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }
}
