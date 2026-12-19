import Foundation

public struct ProcessCheckResult: Sendable {
    public let runningAppNames: [String]
    public let openFileProcesses: [String]
    public let ollamaLoadedModels: [String]

    public var hasWarnings: Bool {
        !runningAppNames.isEmpty || !openFileProcesses.isEmpty || !ollamaLoadedModels.isEmpty
    }

    public init(runningAppNames: [String] = [], openFileProcesses: [String] = [], ollamaLoadedModels: [String] = []) {
        self.runningAppNames = runningAppNames
        self.openFileProcesses = openFileProcesses
        self.ollamaLoadedModels = ollamaLoadedModels
    }
}

/// Checks whether provider apps are running or holding open file handles on target model paths.
public enum ProcessGuard {
    public static func inspect(
        providerId: ProviderID,
        processNames: [String],
        targetPaths: [String],
        modelDisplayName: String
    ) async -> ProcessCheckResult {
        let running = detectRunningProcesses(matching: processNames)
        let openHandles = detectOpenFileHandles(paths: targetPaths)

        var loadedOllama: [String] = []
        if providerId == .ollama && !running.isEmpty {
            loadedOllama = await queryOllamaLoadedModels(matching: modelDisplayName)
        }

        return ProcessCheckResult(
            runningAppNames: running,
            openFileProcesses: openHandles,
            ollamaLoadedModels: loadedOllama
        )
    }

    public static func detectRunningProcesses(matching names: [String]) -> [String] {
        guard !names.isEmpty else { return [] }
        let loweredTargets = Set(names.map { $0.lowercased() })
        var matched = Set<String>()

        // Check both GUI apps and background CLI daemons via `ps -axo comm` (headless-safe, no AppKit required)
        if let output = runQuickCommand("/bin/ps", arguments: ["-axo", "comm"]) {
            for line in output.components(separatedBy: .newlines) {
                let proc = URL(fileURLWithPath: line.trimmingCharacters(in: .whitespaces)).lastPathComponent
                if loweredTargets.contains(proc.lowercased()) {
                    matched.insert(proc)
                }
            }
        }

        return matched.sorted()
    }

    public static func detectOpenFileHandles(paths: [String]) -> [String] {
        // Limit to existing files/dirs (lsof on hundreds of individual files can be slow; check top paths)
        let existing = paths.prefix(20).filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return [] }

        var commands = Set<String>()
        var regularFiles: [String] = []
        var directories: [String] = []

        for path in existing {
            if PathHelpers.isDirectory(at: URL(fileURLWithPath: path)) {
                directories.append(path)
            } else {
                regularFiles.append(path)
            }
        }

        // For directories, use `+D <dir>` so lsof reports processes holding files open inside the directory
        for dir in directories {
            if let output = runQuickCommand("/usr/sbin/lsof", arguments: ["-F", "c", "+D", dir]) {
                parseLsofCommands(output, into: &commands)
            }
        }

        if !regularFiles.isEmpty {
            var args = ["-F", "c", "--"]
            args.append(contentsOf: regularFiles)
            if let output = runQuickCommand("/usr/sbin/lsof", arguments: args) {
                parseLsofCommands(output, into: &commands)
            }
        }

        return commands.sorted()
    }

    private static func parseLsofCommands(_ output: String, into commands: inout Set<String>) {
        for line in output.components(separatedBy: .newlines) where line.hasPrefix("c") {
            let cmd = String(line.dropFirst())
            if !cmd.isEmpty {
                commands.insert(cmd)
            }
        }
    }

    private static func queryOllamaLoadedModels(matching displayName: String) async -> [String] {
        guard let url = URL(string: "http://127.0.0.1:11434/api/ps") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.75
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else {
            return []
        }
        let target = displayName.lowercased()
        return models.compactMap { $0["name"] as? String }
            .filter { $0.lowercased() == target || $0.lowercased().hasPrefix(target + ":") }
    }

    private static func runQuickCommand(_ executable: String, arguments: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            // Drain stdout BEFORE waitUntilExit() so child processes writing > 64 KB never deadlock on the pipe buffer.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
