import SwiftUI
import AppKit
import ModelVaultCore

enum AppIcon {
    static var image: NSImage? {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return nil
    }
}

@main
struct ModelVaultApp: App {
    @State private var appState = AppState()

    init() {
        if let icon = AppIcon.image {
            NSApplication.shared.applicationIconImage = icon
        }
    }

    var body: some Scene {
        WindowGroup("ModelVault") {
            ContentView()
                .environment(appState)
                .frame(minWidth: 1020, minHeight: 640)
        }
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Rescan Local Models") {
                    Task { await appState.refreshAll() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Scan Folder for Stray Models…") {
                    if let url = appState.pickFolder(title: "Choose Folder to Scan for Stray Models") {
                        Task { await appState.refreshAll(includeStrayScanIn: [url.path]) }
                    }
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView()
                .environment(appState)
                .frame(width: 560, height: 500)
        }

        MenuBarExtra {
            VStack(alignment: .leading, spacing: 8) {
                if let progress = appState.activeProgress {
                    Text("\(progress.phase.displayName): \(MessageText.singleLine(progress.modelName))")
                        .font(.headline)
                    ProgressView(value: progress.fractionCompleted)
                    HStack {
                        Text("\(ByteFormatting.format(progress.bytesProcessed)) / \(ByteFormatting.format(progress.totalBytes))")
                        Spacer()
                        Text(ByteFormatting.formatSpeed(progress.bytesPerSecond))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Divider()
                } else {
                    Text("Local Models: \(ByteFormatting.format(appState.totalLocalModelBytes))")
                        .font(.headline)
                    Text(appState.isVaultConnected ? "Share Connected" : appState.isFindingVault ? "Checking Share…" : "Share Disconnected")
                        .font(.caption)
                        .foregroundStyle(appState.isVaultConnected ? .green : .orange)
                    Divider()
                }

                Button("Rescan Models") {
                    Task { await appState.refreshAll() }
                }
                Button("Quit ModelVault") {
                    NSApplication.shared.terminate(nil)
                }
            }
            .padding(10)
            .frame(width: 260)
        } label: {
            if let progress = appState.activeProgress {
                let pct = Int((progress.fractionCompleted * 100).rounded())
                Label("\(pct)%", systemImage: "arrow.triangle.2.circlepath")
            } else {
                Label("ModelVault", systemImage: "externaldrive.badge.checkmark")
            }
        }
    }
}
