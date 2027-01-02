import SwiftUI
import ModelVaultCore

struct ModelListView: View {
    @Environment(AppState.self) private var state
    @State private var confirmTrashAllStubs = false

    var body: some View {
        @Bindable var bindableState = state

        VStack(spacing: 0) {
            // Header + Filter/Sort bar
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.selectedSection.title)
                        .font(.title3.weight(.semibold))
                    HStack(spacing: 6) {
                        Text("\(state.filteredEntries.count) model(s)")
                        if state.selectedSection != .metadataStubs && !state.showMetadataStubs && !state.metadataStubEntries.isEmpty {
                            Text("• \(state.metadataStubEntries.count) metadata stub(s) hidden")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                if state.selectedSection == .metadataStubs && !state.metadataStubEntries.isEmpty {
                    Button(role: .destructive) {
                        confirmTrashAllStubs = true
                    } label: {
                        Label("Move All Stubs to Trash…", systemImage: "trash")
                    }
                    .controlSize(.small)
                } else if !state.metadataStubEntries.isEmpty {
                    Toggle("Show Stubs (\(state.metadataStubEntries.count))", isOn: $bindableState.showMetadataStubs)
                        .toggleStyle(.button)
                        .controlSize(.small)
                }

                Toggle("> 10 GB", isOn: $bindableState.onlyLargeModels)
                    .toggleStyle(.button)
                    .controlSize(.small)

                Picker("Sort", selection: $bindableState.sortOrder) {
                    ForEach(ModelSortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .confirmationDialog(
                "Move \(state.metadataStubEntries.count) Metadata Stub(s) to Trash?",
                isPresented: $confirmTrashAllStubs,
                titleVisibility: .visible
            ) {
                Button("Move \(state.metadataStubEntries.count) Stub(s) to Trash", role: .destructive) {
                    state.trashMetadataStubs(state.metadataStubEntries)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("These tiny Hugging Face cache entries contain only metadata/config files and no model weights. They will be moved safely to macOS Trash.")
            }

            Divider()

            if state.isScanning && state.allEntries.isEmpty {
                ContentUnavailableView {
                    ProgressView("Scanning local model directories…")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.filteredEntries.isEmpty {
                ContentUnavailableView(
                    "No Models Found",
                    systemImage: "externaldrive.badge.questionmark",
                    description: Text(emptyDescription)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $bindableState.selectedEntryIDs) {
                    ForEach(state.filteredEntries) { entry in
                        ModelRowView(entry: entry)
                            .tag(entry.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }

            // Bottom batch action bar when 1+ rows selected
            if !state.selectedEntries.isEmpty {
                Divider()
                selectionActionBar
            }
        }
    }

    private var emptyDescription: String {
        if !state.searchText.isEmpty {
            return "No models match \"\(state.searchText)\"."
        }
        if state.selectedSection == .archivedOnly && state.isFindingVault {
            return "Checking your network share…"
        }
        if state.selectedSection == .archivedOnly && !state.isVaultConnected {
            return "Connect your mounted network share to browse or sync archived models."
        }
        return "Try rescanning, adding a custom model folder, or using Find Strays."
    }

    private var selectionActionBar: some View {
        let selected = state.selectedEntries
        let archivable = selected.filter { $0.local != nil }
        let restorable = selected.filter { $0.archive != nil }
        let batch = state.batchReclaimableBytes(for: archivable)

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(selected.count) model(s) selected")
                    .font(.callout.weight(.semibold))
                if !archivable.isEmpty {
                    HStack(spacing: 6) {
                        Text("\(ByteFormatting.format(batch.reclaimable)) reclaimable on Mac")
                            .foregroundStyle(.secondary)
                        if batch.sharedRetained > 0 {
                            let shared = ByteFormatting.format(batch.sharedRetained)
                            Text(batch.isPreliminary ? "• \(shared) shared (checking archives…)" : "• \(shared) shared blobs kept")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption)
                }
            }

            Spacer()

            Button("Clear") {
                state.selectedEntryIDs.removeAll()
            }
            .controlSize(.small)

            if !restorable.isEmpty {
                Button {
                    state.prepareRestore(entries: restorable)
                } label: {
                    Label("Restore (\(restorable.count))", systemImage: "arrow.down.circle")
                }
                .disabled(!state.isVaultConnected || state.isPreparingPreFlight || state.activeProgress != nil)
            }

            if !archivable.isEmpty {
                Button {
                    state.prepareArchive(entries: archivable)
                } label: {
                    Label("Archive to Share (\(archivable.count))", systemImage: "arrow.up.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!state.isVaultConnected || state.isPreparingPreFlight || state.activeProgress != nil)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

private struct ModelRowView: View {
    @Environment(AppState.self) private var state
    let entry: CatalogEntry

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.providerId.systemImage)
                .font(.title3)
                .foregroundStyle(entry.isOrphaned ? Color.orange : Color.accentColor)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)

                    if let quant = entry.metadata.quantization {
                        pill(quant, color: .indigo)
                    }
                    if let cat = entry.metadata.category, entry.providerId == .comfyUI {
                        pill(cat, color: .teal)
                    }
                    if entry.isMetadataStub {
                        pill("Metadata Stub", color: .secondary)
                    }
                    if entry.isOrphaned {
                        pill("App Not Installed", color: .orange)
                    }
                    if entry.local?.hasIncompleteFiles == true {
                        pill("Incomplete", color: .red)
                    }
                    if entry.archive?.isIncomplete == true {
                        pill("Archive Incomplete", color: .red)
                    }
                }

                HStack(spacing: 8) {
                    Text(entry.providerId.displayName)
                    if let local = entry.local {
                        Text("• \(local.fileCount) file\(local.fileCount == 1 ? "" : "s")")
                        if local.sharedBytes > 0 {
                            Text("• \(ByteFormatting.format(local.sharedBytes)) shared")
                                .foregroundStyle(.orange)
                        }
                    }
                    if let date = entry.lastActivityDate {
                        Text("• \(date, style: .relative) ago")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer()

            statusBadge(entry.state)

            VStack(alignment: .trailing, spacing: 2) {
                Text(ByteFormatting.format(entry.displaySize))
                    .font(.body.weight(.semibold))
                    .monospacedDigit()
                if let local = entry.local, local.sharedBytes > 0 {
                    Text("\(ByteFormatting.format(local.reclaimableBytes)) freeable")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .frame(minWidth: 82, alignment: .trailing)

            // Inline quick action
            quickActionButton
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var quickActionButton: some View {
        switch entry.state {
        case .localOnly:
            Button("Archive") {
                state.prepareArchive(entries: [entry])
            }
            .controlSize(.small)
            .disabled(!state.isVaultConnected || state.activeProgress != nil)
        case .archivedOnly:
            Button("Restore") {
                state.prepareRestore(entries: [entry])
            }
            .controlSize(.small)
            .disabled(!state.isVaultConnected || state.activeProgress != nil)
        case .both:
            Button("Free Mac") {
                state.freeLocalCopy(entry: entry)
            }
            .controlSize(.small)
            .disabled(!state.isVaultConnected || state.activeProgress != nil)
        case .transferring:
            ProgressView()
                .controlSize(.small)
        }
    }

    private func pill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private func statusBadge(_ storageState: StorageState) -> some View {
        let color: Color = switch storageState {
        case .localOnly: .blue
        case .archivedOnly: .green
        case .both: .purple
        case .transferring: .orange
        }
        return Text(storageState.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}
