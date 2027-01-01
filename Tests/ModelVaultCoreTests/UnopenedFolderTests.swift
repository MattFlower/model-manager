import Foundation
import Testing
@testable import ModelVaultCore

@Suite("Warnings about scan locations that can't be opened")
struct UnopenedFolderTests {
    enum Location: CaseIterable {
        case custom, stray
        var title: String { self == .custom ? "Could not scan Custom (models)" : "Could not scan \(ProviderID.stray.displayName) (models)" }
    }

    private func scan(_ location: Location, _ sandbox: SyntheticSandbox, folders: [String] = ["~/models"]) async -> ScanResult {
        await ProviderRegistry(providers: []).scanAll(
            env: sandbox.environment(),
            customFolders: location == .custom ? folders : [],
            includeStrayScanIn: location == .stray ? folders : []
        )
    }

    /// Runs `body` while the folder can't be opened, and then makes it accessible again so that it can be deleted.
    private func withLocked<T>(_ folder: URL, _ permissions: Int = 0o000, _ body: () async throws -> T) async throws -> T {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        return try await body()
    }

    /// Large enough for a stray scan, but takes up little space.
    private func writeWeights(_ path: String, in sandbox: SyntheticSandbox) throws {
        let handle = try FileHandle(forWritingTo: sandbox.writeFile(path, data: Data(count: 16)))
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()
    }

    @Test("A location that can't be opened is named, and doesn't count as scanned", arguments: Location.allCases, [0o000, 0o444])
    func lockedLocation(location: Location, permissions: Int) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try writeWeights("models/a.gguf", in: sandbox)
        let folder = sandbox.homeURL.appendingPathComponent("models")
        let result = try await withLocked(folder, permissions) { await scan(location, sandbox) }
        #expect(result.models.isEmpty)
        #expect(result.roots.isEmpty)
        #expect(result.warnings.map(\.title) == [location.title])
        #expect(result.warnings.first?.detail.hasPrefix("\(folder.path): ") == true)
    }

    @Test("A location that doesn't exist is named once", arguments: Location.allCases)
    func missingLocation(location: Location) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let result = await scan(location, sandbox, folders: ["~/models", "~/models"])
        #expect(result.warnings.map(\.title) == [location.title])
        #expect(result.warnings.first?.detail.contains("Nothing was found there.") == true)
    }

    @Test("A location in a folder that can't be opened isn't said to be missing", arguments: Location.allCases)
    func locationInLockedFolder(location: Location) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try writeWeights("closed/models/a.gguf", in: sandbox)
        let result = try await withLocked(sandbox.homeURL.appendingPathComponent("closed")) {
            await scan(location, sandbox, folders: ["~/closed/models"])
        }
        #expect(result.warnings.map(\.title) == [location.title])
        #expect(result.warnings.first?.detail.contains("Permission denied") == true)
    }

    @Test("A custom folder that is a file is named")
    func customFile() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try writeWeights("models", in: sandbox)
        let result = await scan(.custom, sandbox)
        #expect(result.warnings.map(\.title) == [Location.custom.title])
        #expect(result.warnings.first?.detail.hasSuffix("It isn't a folder.") == true)
    }

    @Test("A folder in a location is named, and the other models are listed", arguments: Location.allCases, [
        "models/locked", "models/org/locked", "models/good/locked", // The last is a part of a model.
    ])
    func lockedFolderInLocation(location: Location, path: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("models/good/config.json", data: Data("{}".utf8))
        try writeWeights("models/good/model.safetensors", in: sandbox)
        let folder = sandbox.homeURL.appendingPathComponent(path)
        let result = try await withLocked(folder) { await scan(location, sandbox) }
        #expect(result.models.map(\.displayName) == ["good"])
        #expect(result.warnings.map(\.title) == ["Could not open a folder"])
        #expect(result.warnings.first?.detail.contains("\(path): ") == true)
    }

    @Test("Overlapping locations name a folder once, and many folders are one warning")
    func groupsFolders() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let folders = (1...7).map { sandbox.homeURL.appendingPathComponent("models/org/locked\($0)") }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        }
        defer {
            for folder in folders { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        }
        let result = await scan(.custom, sandbox, folders: ["~/models", "~/models/org"])
        #expect(result.warnings.map(\.title) == ["Could not open 7 folders"])
        let detail = try #require(result.warnings.first?.detail)
        #expect(detail.contains("locked5: ") && !detail.contains("locked6: "))
        #expect(detail.contains("There are 2 more."))
    }

    @Test("A link into a folder that can't be opened is named, but not a broken link", arguments: ["models", "models/org"])
    func linkIntoLockedFolder(parent: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try writeWeights("closed/linked/a.gguf", in: sandbox)
        try writeWeights("models/good/a.gguf", in: sandbox)
        let folder = sandbox.homeURL.appendingPathComponent(parent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, target) in [("link", "closed/linked"), ("broken", "nowhere")] {
            try FileManager.default.createSymbolicLink(
                at: folder.appendingPathComponent(name), withDestinationURL: sandbox.homeURL.appendingPathComponent(target)
            )
        }
        let result = try await withLocked(sandbox.homeURL.appendingPathComponent("closed")) { await scan(.custom, sandbox) }
        #expect(result.models.map(\.displayName) == ["good"])
        #expect(result.warnings.map(\.title) == ["Could not open a folder"])
        #expect(result.warnings.first?.detail.contains("\(parent)/link: ") == true)
    }

    @Test("A folder that is gone gives no warning, whichever kind of error says so")
    func goneFolder() {
        let folders = UnopenedFolders()
        let url = URL(fileURLWithPath: "/nowhere/download")
        for error: any Error in [POSIXError(.ENOENT), CocoaError(.fileReadNoSuchFile), CocoaError(.fileNoSuchFile)] {
            folders.add(url, error)
        }
        #expect(folders.takeWarning() == nil)
        folders.add(url, POSIXError(.EACCES))
        #expect(folders.takeWarning() != nil)
    }

    @Test("A folder that appears after it wasn't found isn't said to be something else")
    func appearedFolder() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        guard case .notFound = ScanLocationError(at: sandbox.homeURL.path) else {
            Issue.record("Should be .notFound")
            return
        }
    }

    @Test("Only stray locations that are the removed model, or inside it, go with it")
    func locationsRemovedWithModel() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try writeWeights("a.gguf", in: sandbox)
        try writeWeights("b.gguf", in: sandbox)
        let link = sandbox.homeURL.appendingPathComponent("link.gguf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sandbox.homeURL.appendingPathComponent("a.gguf"))
        let model = try #require(await scan(.stray, sandbox, folders: ["~/a.gguf"]).models.first)
        let locations = ["~/a.gguf", sandbox.homeURL.path + "/a.gguf", link.path, "~/b.gguf", "~", "/Volumes/gone/models"]
        #expect(StrayModelScanner.locations(locations, removedWith: model, env: sandbox.environment()) == Array(locations.prefix(3)))
    }

    @Test("A location that can be read gives no warning", arguments: Location.allCases)
    func readable(location: Location) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try writeWeights("models/a.gguf", in: sandbox)
        let result = await scan(location, sandbox)
        #expect(result.models.count == 1)
        #expect(result.warnings.isEmpty)
    }
}
