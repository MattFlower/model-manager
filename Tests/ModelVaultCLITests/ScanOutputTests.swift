import Foundation
import Testing

@Suite("Output of scan")
struct ScanOutputTests {
    @Test("With --json, a manifest that can't be read is named on stderr, and stdout is still a list of models")
    func jsonWarnsOnStderr() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try addManifest("{broken", named: "damaged", in: home)

        let json = try runCLI(["scan", "--json"], home: home)
        #expect(json.status == 0)
        #expect(try models(in: json.stdout).isEmpty)
        let warning = try #require(json.stderr.split(separator: "\n").first)
        #expect(json.stderr == "\(warning)\n")
        #expect(warning.hasPrefix("Not every Ollama model can be read. "))
        #expect(warning.contains("/library/damaged/latest can't be read."))

        // Without --json, the same line is on stdout.
        let plain = try runCLI(["scan"], home: home)
        #expect(plain.stdout.split(separator: "\n").contains(warning))
        #expect(plain.stderr.isEmpty)
    }

    @Test("With --json, stderr is empty if everything can be read")
    func jsonWithoutWarnings() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let digest = "sha256:" + String(repeating: "a", count: 64)
        try addManifest(#"{"config": {"digest": "\#(digest)"}, "layers": []}"#, named: "good", in: home)

        let json = try runCLI(["scan", "--json"], home: home)
        #expect(json.status == 0)
        #expect(try models(in: json.stdout).map { $0["relativePath"] as? String } == ["manifests/registry.ollama.ai/library/good/latest"])
        #expect(json.stderr.isEmpty)
    }

    @Test("A line break in a file's name doesn't start a new line")
    func lineBreakInName() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("weights\n[WARN] forged.gguf")
        try Data(count: 4096).write(to: file)
        // Large enough for the stray scan, but takes up little space.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()

        let scan = try runCLI(["scan", "--stray", folder.path], home: home)
        #expect(scan.status == 0)
        let lines = scan.stdout.split(separator: "\n")
        #expect(!lines.contains { $0.hasPrefix("[WARN]") })
        #expect(lines.contains { $0.hasPrefix("  weights\\n[WARN] forged.gguf ") })
    }

    private final class BundleMarker {}

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("ModelVaultCLITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func addManifest(_ contents: String, named name: String, in home: URL) throws {
        let models = home.appendingPathComponent(".ollama/models")
        let folder = models.appendingPathComponent("manifests/registry.ollama.ai/library/\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: models.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: folder.appendingPathComponent("latest"))
    }

    private func models(in stdout: String) throws -> [[String: Any]] {
        try #require(try JSONSerialization.jsonObject(with: Data(stdout.utf8)) as? [[String: Any]])
    }

    /// Runs the built `modelvault-cli`, with `home` in place of the user's home folder and settings.
    private func runCLI(_ arguments: [String], home: URL) throws -> (status: Int32, stdout: String, stderr: String) {
        // SwiftPM puts the CLI next to the test bundle.
        let builtProducts = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
        let process = Process()
        process.executableURL = builtProducts.appendingPathComponent("modelvault-cli")
        process.arguments = arguments
        process.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin"]
        // Files rather than pipes, because a pipe that fills up while the other one is read would block the CLI.
        let out = home.appendingPathComponent("stdout.txt")
        let err = home.appendingPathComponent("stderr.txt")
        for file in [out, err] {
            try Data().write(to: file)
        }
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        try process.run()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            try String(contentsOf: out, encoding: .utf8),
            try String(contentsOf: err, encoding: .utf8)
        )
    }
}
