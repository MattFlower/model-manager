import SwiftUI
import ModelVaultCore

struct ModelInspectorView: View {
    @Environment(AppState.self) private var state
    @State private var confirmDeleteArchive = false

    var body: some View {
        if let entry = state.primaryInspectedEntry {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerSection(entry)
                    Divider()
                    actionsSection(entry)
                    Divider()
                    metadataSection(entry)
                    Divider()
                    pathsSection(entry)
                    Divider()
                    filesSection(entry)
                }
                .padding(16)
            }
            .confirmationDialog(
                "Delete Archived Copy on Share?",
                isPresented: $confirmDeleteArchive,
                titleVisibility: .visible
            ) {
                Button("Delete Archive from Share", role: .destructive) {
                    state.deleteArchive(entry: entry)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes the archived copy of \(MessageText.singleLine(entry.displayName)) from your network share. Shared Ollama blobs used by other archives are kept safely.")
            }
        } else {
            ContentUnavailableView(
                "No Model Selected",
                systemImage: "sidebar.right",
                description: Text("Select a model to inspect its files, checksums, and archive actions.")
            )
        }
    }

    private func headerSection(_ entry: CatalogEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: entry.providerId.systemImage)
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayName)
                        .font(.headline)
                        .textSelection(.enabled)
                    Text(entry.providerId.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if entry.isMetadataStub {
                Label("Metadata-only Hugging Face cache stub (no model weights). Safe to ignore or move to Trash.", systemImage: "doc.text.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.secondary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if entry.isOrphaned {
                Label("Owning app does not appear installed — safe candidate for offloading.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if entry.local?.hasIncompleteFiles == true {
                problemLabel("Contains incomplete or missing files.")
            }

            if let archive = entry.archive, archive.isIncomplete {
                problemLabel("The archive holds only links to some of this model's files.\(repairAdvice(for: archive, hasLocalCopy: entry.local != nil))")
            }
        }
    }

    private func repairAdvice(for archive: ArchiveManifest, hasLocalCopy: Bool) -> String {
        guard archive.isFixedByArchivingAgain else { return "" }
        return hasLocalCopy
            ? " Archive the model again to replace it."
            : " Restore it on a Mac that still has those files, then archive it again."
    }

    private func problemLabel(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.octagon.fill")
            .font(.caption)
            .foregroundStyle(.red)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.red.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func actionsSection(_ entry: CatalogEntry) -> some View {
        VStack(spacing: 8) {
            if entry.isMetadataStub && entry.archive == nil && entry.local != nil {
                Button(role: .destructive) {
                    state.trashMetadataStubs([entry])
                } label: {
                    Label("Move Metadata Stub to Trash", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
            }

            if entry.local != nil {
                Button {
                    state.prepareArchive(entries: [entry])
                } label: {
                    Label("Archive to Network Share…", systemImage: "arrow.up.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!state.isVaultConnected || state.activeProgress != nil)
            }

            if entry.archive != nil {
                Button {
                    state.prepareRestore(entries: [entry])
                } label: {
                    Label("Restore to Mac…", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!state.isVaultConnected || state.activeProgress != nil)

                HStack(spacing: 8) {
                    Button {
                        state.verifyArchive(entry: entry)
                    } label: {
                        Label("Verify SHA-256", systemImage: "checkmark.shield")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!state.isVaultConnected || state.activeProgress != nil)

                    if entry.local != nil {
                        Button {
                            state.freeLocalCopy(entry: entry)
                        } label: {
                            Label("Free Local", systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(!state.isVaultConnected || state.activeProgress != nil)
                    }
                }

                Button(role: .destructive) {
                    confirmDeleteArchive = true
                } label: {
                    Label("Delete Archive from Share", systemImage: "xmark.bin")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .disabled(!state.isVaultConnected || state.activeProgress != nil)
            }
        }
    }

    private func metadataSection(_ entry: CatalogEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Details")
                .font(.subheadline.weight(.semibold))
            LabeledContent("Status", value: entry.state.label)
            if let local = entry.local {
                LabeledContent("Size on Mac", value: ByteFormatting.format(local.allocatedBytes))
                if local.sharedBytes > 0 {
                    LabeledContent("Reclaimable Now", value: ByteFormatting.format(local.reclaimableBytes))
                    LabeledContent("Shared Blobs", value: ByteFormatting.format(local.sharedBytes))
                }
                if !local.secondaryProviders.isEmpty {
                    LabeledContent("Also Referenced By", value: local.secondaryProviders.map(\.displayName).joined(separator: ", "))
                }
            }
            if let archive = entry.archive {
                LabeledContent("Archived Size", value: ByteFormatting.format(archive.totalBytes))
                LabeledContent("Archived At", value: archive.archivedAt.formatted(date: .abbreviated, time: .shortened))
            }
            if let fmt = entry.metadata.format { LabeledContent("Format", value: fmt) }
            if let quant = entry.metadata.quantization { LabeledContent("Quantization", value: quant) }
            if let params = entry.metadata.parameterCount { LabeledContent("Parameters", value: params) }
            if let arch = entry.metadata.architecture { LabeledContent("Architecture", value: arch) }
            if let cat = entry.metadata.category { LabeledContent("Category", value: cat) }
            if let shards = entry.metadata.shardCount { LabeledContent("Shards", value: "\(shards)") }
        }
        .font(.caption)
    }

    private func pathsSection(_ entry: CatalogEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Locations")
                .font(.subheadline.weight(.semibold))

            if let local = entry.local {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Local Path")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(MessageText.singleLine(PathHelpers.abbreviateHome(local.fullPath)))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button("Reveal in Finder") {
                        state.revealInFinder(path: local.fullPath)
                    }
                    .controlSize(.small)
                }
            }

            if let archive = entry.archive, let vaultPath = state.config.vaultPath {
                let archiveFull = URL(fileURLWithPath: vaultPath).appendingPathComponent(archive.archiveFolderRelativePath).path
                VStack(alignment: .leading, spacing: 4) {
                    Text("Share Archive Path")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(archive.archiveFolderRelativePath)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    if state.isVaultConnected {
                        Button("Reveal Archive in Finder") {
                            state.revealInFinder(path: archiveFull)
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func filesSection(_ entry: CatalogEntry) -> some View {
        let files = entry.local?.files ?? entry.archive?.files ?? []
        let symlinks = entry.local?.symlinks ?? entry.archive?.symlinks ?? []

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Files (\(files.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !symlinks.isEmpty {
                    Text("\(symlinks.count) symlinks mapped")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(Array(files.prefix(25).enumerated()), id: \.offset) { _, f in
                HStack(spacing: 6) {
                    Image(systemName: f.isSharedBlob ? "link.circle" : "doc")
                        .foregroundStyle(f.isSharedBlob ? .orange : .secondary)
                        .font(.caption2)
                    Text(f.relativePath)
                        .font(.caption2.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(ByteFormatting.format(f.sizeBytes))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if files.count > 25 {
                Text("… and \(files.count - 25) more file(s)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
