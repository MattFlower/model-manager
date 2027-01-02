import SwiftUI
import ModelVaultCore

struct ContentView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var bindableState = state

        NavigationSplitView {
            sidebarView
                .navigationSplitViewColumnWidth(min: 220, ideal: 245, max: 300)
        } detail: {
            VStack(spacing: 0) {
                if let banner = state.bannerMessage {
                    messageBanner(banner, systemImage: "info.circle.fill", color: .blue) { state.bannerMessage = nil }
                    Divider()
                }

                if let warning = state.scanWarningMessage {
                    messageBanner(warning, systemImage: "exclamationmark.triangle.fill", color: .orange) {
                        state.scanWarningMessage = nil
                    }
                    Divider()
                }

                if let progress = state.activeProgress {
                    activeTransferBanner(progress)
                    Divider()
                }

                ModelListView()
            }
            .inspector(isPresented: $bindableState.showInspector) {
                ModelInspectorView()
                    .inspectorColumnWidth(min: 270, ideal: 310, max: 400)
            }
        }
        .searchable(text: $bindableState.searchText, prompt: "Search models, providers, quantizations…")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await state.refreshAll() }
                } label: {
                    Label("Scan", systemImage: "arrow.clockwise")
                }
                .help("Rescan local models and network share")
                .disabled(state.isScanning)

                Button {
                    if let folder = state.pickFolder(title: "Scan Folder for Stray Model Files", startingAt: URL(fileURLWithPath: PathHelpers.expandTilde("~/Downloads"))) {
                        Task { await state.refreshAll(includeStrayScanIn: [folder.path]) }
                    }
                } label: {
                    Label("Find Strays", systemImage: "magnifyingglass.circle")
                }
                .help("Scan a folder (e.g. Downloads) for unclaimed model files")

                Button {
                    state.showTransferQueue = true
                } label: {
                    Label("Transfers", systemImage: state.activeProgress != nil ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle")
                }
                .help("View transfer queue and history")

                Button {
                    state.showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }
                .help("Toggle model inspector")
            }
        }
        .sheet(isPresented: $bindableState.showOnboarding) {
            OnboardingSheet()
                .environment(state)
        }
        .sheet(item: $bindableState.pendingRequest) { request in
            PreFlightSheet(request: request)
                .environment(state)
        }
        .sheet(isPresented: $bindableState.showTransferQueue) {
            TransferQueueView()
                .environment(state)
        }
        .alert("ModelVault", isPresented: Binding(
            get: { state.errorAlertMessage != nil },
            set: { if !$0 { state.errorAlertMessage = nil } }
        )) {
            Button("OK", role: .cancel) { state.errorAlertMessage = nil }
        } message: {
            Text(state.errorAlertMessage ?? "")
        }
    }

    private var sidebarView: some View {
        @Bindable var bindableState = state

        return VStack(spacing: 0) {
            List(selection: $bindableState.selectedSection) {
                Section("Library") {
                    sidebarRow(
                        section: .allModels,
                        icon: "square.grid.2x2",
                        count: state.showMetadataStubs ? state.allEntries.count : state.nonStubEntries.count,
                        bytes: nil
                    )
                    sidebarRow(
                        section: .localOnly,
                        icon: "laptopcomputer",
                        count: (state.showMetadataStubs ? state.allEntries : state.nonStubEntries).filter { $0.local != nil }.count,
                        bytes: state.totalLocalModelBytes
                    )
                    sidebarRow(
                        section: .archivedOnly,
                        icon: "externaldrive.fill",
                        count: state.allEntries.filter { $0.state == .archivedOnly }.count,
                        bytes: state.totalArchivedBytes
                    )
                    sidebarRow(
                        section: .bothLocations,
                        icon: "checkmark.circle",
                        count: state.allEntries.filter { $0.state == .both }.count,
                        bytes: nil
                    )
                    sidebarRow(
                        section: .orphaned,
                        icon: "exclamationmark.triangle",
                        count: state.nonStubEntries.filter { $0.isOrphaned }.count,
                        bytes: state.orphanedLocalBytes > 0 ? state.orphanedLocalBytes : nil,
                        accent: .orange
                    )
                    if !state.metadataStubEntries.isEmpty {
                        sidebarRow(
                            section: .metadataStubs,
                            icon: "doc.text.magnifyingglass",
                            count: state.metadataStubEntries.count,
                            bytes: nil,
                            accent: .secondary
                        )
                    }
                }

                Section("Providers") {
                    ForEach(state.activeProviders) { provider in
                        let bytes = state.localBytes(for: provider)
                        let uninstalled = state.providerInstallStatus(provider) == .notInstalled
                        HStack {
                            Label {
                                HStack(spacing: 4) {
                                    Text(provider.displayName)
                                        .lineLimit(1)
                                    if uninstalled {
                                        Text("Gone")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.orange.opacity(0.2))
                                            .foregroundStyle(.orange)
                                            .clipShape(Capsule())
                                    }
                                }
                            } icon: {
                                Image(systemName: provider.systemImage)
                            }
                            Spacer()
                            if bytes > 0 {
                                Text(ByteFormatting.format(bytes))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        .tag(SidebarSection.provider(provider))
                    }

                    Button {
                        if let url = state.pickFolder(title: "Add Custom Model Folder") {
                            state.addCustomFolder(url.path)
                        }
                    } label: {
                        Label("Add Folder…", systemImage: "folder.badge.plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.sidebar)

            Divider()
            storageFooter
        }
    }

    private func sidebarRow(
        section: SidebarSection,
        icon: String,
        count: Int,
        bytes: Int64?,
        accent: Color? = nil
    ) -> some View {
        HStack {
            Label(section.title, systemImage: icon)
                .foregroundStyle(accent ?? .primary)
            Spacer()
            if let bytes, bytes > 0 {
                Text(ByteFormatting.format(bytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if count > 0 {
                Text("\(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .tag(section)
    }

    private var storageFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let disk = state.localDisk {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(disk.name, systemImage: "internaldrive")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text("\(ByteFormatting.format(disk.availableBytes)) free")
                            .font(.caption)
                            .foregroundStyle(disk.availableBytes < 30_000_000_000 ? .orange : .secondary)
                            .monospacedDigit()
                    }
                    ProgressView(value: disk.usedFraction)
                        .tint(disk.usedFraction > 0.85 ? .orange : .accentColor)
                    Text("\(ByteFormatting.format(state.totalLocalModelBytes)) in local AI models")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(state.isVaultConnected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(state.vaultVolume?.name ?? "Network Share")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    if let nas = state.vaultVolume, state.isVaultConnected {
                        Text("\(ByteFormatting.format(nas.availableBytes)) free")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else if state.isVaultConnected || state.isFindingVault || state.isSettingUpVault {
                        Text(state.isVaultConnected ? "Connected" : "Checking…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(state.config.vaultPath == nil ? "Not Set" : "Offline")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if let nas = state.vaultVolume, state.isVaultConnected {
                    ProgressView(value: nas.usedFraction)
                        .tint(.green)
                } else if !state.isVaultConnected {
                    Button(state.config.vaultPath == nil ? "Choose Network Share…" : "Configure Share…") {
                        if let url = state.pickFolder(title: "Choose Mounted Network Share", startingAt: URL(fileURLWithPath: "/Volumes")) {
                            state.setVaultFolder(url: url)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
        }
        .padding(12)
        .background(.background.opacity(0.6))
    }

    private func messageBanner(_ text: String, systemImage: String, color: Color, onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
            Text(text)
                .font(.callout)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(color.opacity(0.1))
    }

    private func activeTransferBanner(_ progress: TransferProgress) -> some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("\(progress.phase.displayName): \(MessageText.singleLine(progress.modelName))")
                        .font(.callout.weight(.medium))
                    Spacer()
                    HStack(spacing: 4) {
                        Text("\(ByteFormatting.format(progress.bytesProcessed)) / \(ByteFormatting.format(progress.totalBytes))")
                        Text("•")
                        Text(ByteFormatting.formatSpeed(progress.bytesPerSecond))
                        if let eta = progress.estimatedSecondsRemaining {
                            Text("• ETA \(ByteFormatting.formatDuration(eta))")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                ProgressView(value: progress.fractionCompleted)
            }
            Button("Details") {
                state.showTransferQueue = true
            }
            .controlSize(.small)
            Button("Cancel", role: .destructive) {
                state.cancelActiveTransfer()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.4))
    }
}
