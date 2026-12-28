import Foundation
import Testing
@testable import ModelVaultCore

/// The check for programs that hold a model's files open (MM-4).
@Suite("Open-File Check")
struct ProcessGuardTests {
    /// A `sleep` process that has `file` open as its standard input until `stop()`.
    struct OpenFileHolder {
        static let processName = "sleep"
        private let process = Process()

        init(_ file: URL) throws {
            let handle = try FileHandle(forReadingFrom: file)
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["300"]
            process.standardInput = handle
            try process.run()
            try handle.close()
        }

        func stop() {
            process.terminate()
            process.waitUntilExit()
        }
    }

    /// Creates `count` files next to a `repo` folder, and returns the paths of the folder and then the files.
    private func makePaths(in sandbox: SyntheticSandbox, count: Int, namePrefix: String = "weights") throws -> [String] {
        let files = try (0..<count).map { try sandbox.writeFile("store/\(namePrefix)-\($0)", data: Data([1])).path }
        let inRepo = try sandbox.writeFile("repo/config.json", data: Data([1]))
        return [inRepo.deletingLastPathComponent().path] + files
    }

    @Test("Finds a program that has only the last of many files open")
    func findsHolderOfLastFile() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let paths = try makePaths(in: sandbox, count: 30)
        #expect(!ProcessGuard.detectOpenFileHandles(paths: paths).contains(OpenFileHolder.processName))

        let holder = try OpenFileHolder(URL(fileURLWithPath: try #require(paths.last)))
        defer { holder.stop() }
        #expect(ProcessGuard.detectOpenFileHandles(paths: paths).contains(OpenFileHolder.processName))
    }

    @Test("Finds a program that has a file inside a folder open")
    func findsHolderOfFileInFolder() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let paths = try makePaths(in: sandbox, count: 1)
        let holder = try OpenFileHolder(URL(fileURLWithPath: paths[0]).appendingPathComponent("config.json"))
        defer { holder.stop() }
        #expect(ProcessGuard.detectOpenFileHandles(paths: paths).contains(OpenFileHolder.processName))
    }

    @Test("Checks lists of files that are too long for one command line")
    func checksMoreThanOneCommandLineOfFiles() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let paths = try makePaths(in: sandbox, count: 2, namePrefix: String(repeating: "w", count: 200))
        // Repeating one path makes the list long enough without creating thousands of files. The open file is in the
        // middle, so that a full batch has to find it.
        let half = Array(repeating: paths[1], count: Int(ARG_MAX) / paths[1].utf8.count / 2 + 1)
        let tooLong = half + [paths[2]] + half

        let holder = try OpenFileHolder(URL(fileURLWithPath: paths[2]))
        defer { holder.stop() }
        #expect(ProcessGuard.detectOpenFileHandles(paths: tooLong).contains(OpenFileHolder.processName))
    }

    @Test(
        "Commands don't get this process's environment, which would use up room for paths",
        .enabled(if: ProcessInfo.processInfo.environment["PATH"] != nil)
    )
    func commandsDoNotGetTheEnvironment() {
        #expect(ProcessGuard.runQuickCommand("/usr/bin/printenv", arguments: ["PATH"]) == "")
    }

    @Test("Batches keep every path, in order, within the size limit")
    func batchesKeepEveryPath() {
        let batch = { ProcessGuard.batches(of: $0, maxBytes: 10) }
        #expect(batch([]).isEmpty)
        #expect(batch(["/aaa", "/bbb", "/c"]) == [["/aaa", "/bbb"], ["/c"]]) // 5 + 5 bytes fill the first batch
        #expect(batch(["/a", "/longer-than-10", "/b"]) == [["/a"], ["/longer-than-10"], ["/b"]])
    }
}
