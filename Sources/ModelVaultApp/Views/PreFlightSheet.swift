import SwiftUI
import ModelVaultCore

struct PreFlightSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    let request: PendingTransferRequest
    @State private var showDryRun = false
    @State private var keepLocalCopy = false

    private var isArchive: Bool { request.direction == .archive }
    private var plan: PendingTransferRequest.Plan { request.plan(keepingLocalCopies: keepLocalCopy) }
    private var report: PreFlightReport { plan.report }

    private var selectionSummary: String {
        let selected = report.modelNames.count
        guard !report.hasBlockingIssues, plan.entries.count < selected else { return "\(selected) model(s) selected" }
        return "\(plan.entries.count) of \(selected) selected model(s) will be archived"
    }

    private var freeSpaceLabel: String {
        guard isArchive else { return "Mac Free Space After Restore" }
        let otherDisk = report.targetFoldersOnOtherDisk.map(MessageText.singleLine).joined(separator: " and ")
        return otherDisk.isEmpty ? "Share Free Space After Move" : "Free Space After Move, Disk with \(otherDisk)"
    }

    private var displayedDryRunOperations: [DryRunOperation] {
        if isArchive && keepLocalCopy {
            return report.dryRunOperations.filter { $0.verb != "DELETE_LOCAL" && $0.verb != "TRASH_LOCAL" }
        }
        return report.dryRunOperations
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: isArchive ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.title)
                    .foregroundStyle(isArchive ? .blue : .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isArchive ? "Confirm Archive to Network Share" : "Confirm Restore to Mac")
                        .font(.title3.weight(.semibold))
                    Text(selectionSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox("Summary") {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Data to Transfer", value: ByteFormatting.format(report.totalTransferBytes))
                    if isArchive {
                        LabeledContent(
                            "Local Space Reclaimed",
                            value: keepLocalCopy ? "0 B (Copy-Only Backup)" : ByteFormatting.format(report.reclaimableLocalBytes)
                        )
                        if report.sharedLocalBytesRetained > 0 {
                            LabeledContent("Shared Blobs Kept on Mac", value: ByteFormatting.format(report.sharedLocalBytesRetained))
                        }
                        LabeledContent("Verification", value: state.config.verificationMode.displayName)
                        LabeledContent("Local Cleanup", value: keepLocalCopy ? "Keep Local Copy" : state.config.cleanupMode.displayName)
                    } else {
                        LabeledContent("After Restore", value: state.config.restoreBehavior.displayName)
                    }
                    if let freeAfter = report.targetFreeAfterBytes {
                        LabeledContent(freeSpaceLabel, value: ByteFormatting.format(max(0, freeAfter)))
                    }
                }
                .font(.callout)
                .padding(4)
            }

            if isArchive {
                Toggle("Keep local copy on Mac (backup only — do not delete local files)", isOn: $keepLocalCopy)
                    .font(.callout)
            }

            if !report.warnings.isEmpty {
                GroupBox("Safety Checks") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(report.warnings) { w in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: icon(for: w.severity))
                                        .foregroundStyle(color(for: w.severity))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(w.title)
                                            .font(.callout.weight(.semibold))
                                        Text(w.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                }
            }

            DisclosureGroup("Dry Run Plan (\(displayedDryRunOperations.count) operations)", isExpanded: $showDryRun) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(displayedDryRunOperations) { op in
                            HStack(alignment: .top, spacing: 8) {
                                Text(op.verb)
                                    .font(.caption2.monospaced().weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 95, alignment: .leading)
                                VStack(alignment: .leading, spacing: 1) {
                                    if let dest = op.destination {
                                        Text(MessageText.singleLine(dest))
                                            .font(.caption2.monospaced())
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    if let note = op.note {
                                        Text(note)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if op.bytes > 0 {
                                    Text(ByteFormatting.format(op.bytes))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .frame(maxHeight: 140)
            }

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(isArchive ? (keepLocalCopy ? "Start Verified Copy" : "Archive & Free Space") : "Start Verified Restore") {
                    var opts = TransferOptions(from: state.config)
                    opts.keepLocalCopyOnArchive = keepLocalCopy
                    state.executePendingTransfer(request, optionsOverride: opts)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(report.hasBlockingIssues)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func icon(for severity: SafetyWarning.Severity) -> String {
        switch severity {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .blockingModel, .blocking: return "xmark.octagon.fill"
        }
    }

    private func color(for severity: SafetyWarning.Severity) -> Color {
        switch severity {
        case .info: return .blue
        case .warning: return .orange
        case .blockingModel, .blocking: return .red
        }
    }
}
