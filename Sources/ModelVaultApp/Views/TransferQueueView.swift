import SwiftUI
import ModelVaultCore

struct TransferQueueView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Transfers & Audit History")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            // Active transfer card
            if let progress = state.activeProgress {
                GroupBox("Active Transfer") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(MessageText.singleLine(progress.modelName))
                                .font(.headline)
                            Spacer()
                            Text(progress.phase.displayName)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(.blue.opacity(0.15))
                                .foregroundStyle(.blue)
                                .clipShape(Capsule())
                        }

                        ProgressView(value: progress.fractionCompleted)

                        HStack {
                            Text("\(ByteFormatting.format(progress.bytesProcessed)) / \(ByteFormatting.format(progress.totalBytes))")
                            Text("•")
                            Text("File \(progress.completedFiles)/\(progress.totalFiles)")
                            Spacer()
                            Text(ByteFormatting.formatSpeed(progress.bytesPerSecond))
                            if let eta = progress.estimatedSecondsRemaining {
                                Text("• ETA \(ByteFormatting.formatDuration(eta))")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                        if let file = progress.currentFile {
                            Text(MessageText.singleLine(file))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        HStack {
                            Spacer()
                            Button("Cancel Safely", role: .destructive) {
                                state.cancelActiveTransfer()
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(4)
                }
            } else {
                Text("No active transfers running.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if !state.queuedEntries.isEmpty {
                GroupBox("Queued (\(state.queuedEntries.count))") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(state.queuedEntries) { entry in
                            Label(MessageText.singleLine(entry.displayName), systemImage: "clock")
                                .font(.caption)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if !state.staleStagingEntries.isEmpty {
                GroupBox("Unfinished Staging Folders on Share") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(state.staleStagingEntries) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.heading)
                                        .font(.caption.monospaced())
                                    if let note = entry.note {
                                        Text(note)
                                            .font(.caption)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Text(ByteFormatting.format(entry.sizeBytes))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if entry.canBeDiscarded {
                                    Button("Discard Temp Files", role: .destructive) {
                                        state.cleanStaleStaging(entry)
                                    }
                                    .controlSize(.small)
                                    .disabled(state.isDiscarding(entry))
                                }
                            }
                        }
                    }
                }
            }

            Divider()

            Text("Recent Audit Log")
                .font(.subheadline.weight(.semibold))

            if state.auditRecords.isEmpty {
                ContentUnavailableView("No History Yet", systemImage: "list.bullet.clipboard")
                    .frame(maxHeight: .infinity)
            } else {
                List(state.auditRecords) { rec in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: iconForAction(rec.action, status: rec.status))
                            .foregroundStyle(rec.status == "completed" ? .green : (rec.status == "failed" ? .red : .orange))
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(rec.heading)
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text(rec.timestamp.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(rec.shownDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .padding(20)
        .frame(width: 620, height: 540)
    }

    private func iconForAction(_ action: String, status: String) -> String {
        if status == "failed" { return "xmark.circle.fill" }
        if status == "cancelled" { return "minus.circle.fill" }
        switch action {
        case "archive": return "arrow.up.circle.fill"
        case "restore": return "arrow.down.circle.fill"
        case "verify": return "checkmark.shield.fill"
        default: return "checkmark.circle.fill"
        }
    }
}
