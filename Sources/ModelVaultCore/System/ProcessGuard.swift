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

    /// Each folder needs its own recursive `lsof +D`, so only this many are searched.
    static let maxDirectoriesToSearch = 20

    /// Keeps one `lsof` command line well below the 1 MB `ARG_MAX`. Going over it would stop `lsof` from starting at all.
    static let maxPathBytesPerCall = 256 * 1024

    /// Names of the processes that hold one of the files open, or a file inside one of the folders.
    /// Every file is checked: `lsof` takes about 0.2 s to list the open files and little more to look for 1,000 paths
    /// among them (0.35 s), so the number of calls matters, not the number of files.
    public static func detectOpenFileHandles(paths: [String]) -> [String] {
        var commands = Set<String>()
        var regularFiles: [String] = []
        var directories: [String] = []

        for path in paths where FileManager.default.fileExists(atPath: path) {
            if PathHelpers.isDirectory(at: URL(fileURLWithPath: path)) {
                directories.append(path)
            } else {
                regularFiles.append(path)
            }
        }

        // For directories, use `+D <dir>` so lsof reports processes holding files open inside the directory
        for dir in directories.prefix(maxDirectoriesToSearch) {
            if let output = runQuickCommand("/usr/sbin/lsof", arguments: ["-F", "c", "+D", dir]) {
                parseLsofCommands(output, into: &commands)
            }
        }

        for batch in batches(of: regularFiles, maxBytes: maxPathBytesPerCall) {
            if let output = runQuickCommand("/usr/sbin/lsof", arguments: ["-F", "c", "--"] + batch) {
                parseLsofCommands(output, into: &commands)
            }
        }

        return commands.sorted()
    }

    /// Splits `paths`, in order, into groups of at most `maxBytes` each. A longer path gets a group of its own.
    static func batches(of paths: [String], maxBytes: Int) -> [[String]] {
        var batches: [[String]] = []
        var bytesInLast = 0
        for path in paths {
            let bytes = path.utf8.count + 1 // the terminating NUL
            if batches.isEmpty || bytesInLast + bytes > maxBytes {
                batches.append([path])
                bytesInLast = bytes
            } else {
                batches[batches.count - 1].append(path)
                bytesInLast += bytes
            }
        }
        return batches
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

    /// Runs a command without this process's environment, except for what sets the character encoding of its output.
    /// The environment counts towards `ARG_MAX`, so a large one could stop a command with many arguments from starting.
    static func runQuickCommand(_ executable: String, arguments: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.environment = ProcessInfo.processInfo.environment.filter { ["LANG", "LC_ALL", "LC_CTYPE"].contains($0.key) }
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
