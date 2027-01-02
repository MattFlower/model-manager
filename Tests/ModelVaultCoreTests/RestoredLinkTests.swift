import Foundation
import Testing
@testable import ModelVaultCore

/// A volume that takes the two encodings of an accented letter for two names, as some network shares do. HFS+ does so only for
/// letters that are newer than it is. Nothing here is created with `FileManager`, which would put the accent after the letter.
private struct TwoNamesVolume {
    static let composed = "\u{11938}"
    static let decomposed = "\u{11935}\u{11930}"

    let volume: CaseSensitiveVolume
    let sandbox: SyntheticSandbox
    let engine: TransferEngine
    let options: TransferOptions
    var root: String { volume.url.path }

    init() throws {
        sandbox = try SyntheticSandbox()
        volume = try CaseSensitiveVolume()
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        options = TransferOptions(nasSafetyBufferBytes: 1024, localRestoreSafetyBufferBytes: 1024, restoreHomeDirectory: sandbox.homeURL.path)
    }

    func cleanup() {
        volume.cleanup()
        sandbox.cleanup()
    }

    func makeFolder(_ path: String) throws {
        var folder = root
        for name in PathHelpers.components(path) {
            folder += "/" + name
            try #require(mkdir(folder, 0o755) == 0 || errno == EEXIST)
        }
    }

    func write(_ text: String, to path: String) throws {
        let file = open("\(root)/\(path)", O_CREAT | O_TRUNC | O_WRONLY, 0o644)
        try #require(file >= 0)
        defer { close(file) }
        try #require(Darwin.write(file, text, text.utf8.count) == text.utf8.count)
    }

    func link(_ path: String, to target: String) throws {
        try #require(symlink(target, "\(root)/\(path)") == 0)
    }

    /// What is in the file that `path` leads to, or nil if there is none.
    func read(_ path: String) -> String? {
        let file = open("\(root)/\(path)", O_RDONLY)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var bytes = [UInt8](repeating: 0, count: 100)
        let count = Darwin.read(file, &bytes, bytes.count)
        return count < 0 ? nil : String(decoding: bytes.prefix(count), as: UTF8.self)
    }
}

/// `caf<e9>` for `café` with one character, and `cafe<301>` with two. Strings with either are equal.
private func scalars(_ text: String) -> String {
    text.unicodeScalars.map { $0.isASCII ? String($0) : "<\(String($0.value, radix: 16))>" }.joined()
}

@Suite("Targets of restored links")
struct RestoredLinkTests {
    private static let composed = "caf\u{e9}"
    private static let decomposed = "cafe\u{301}"

    @Test("A restored link leads to the same file as before, not to one whose name differs only in how an accent is encoded")
    func leadsToSameFile() async throws {
        let setup = try TwoNamesVolume()
        defer { setup.cleanup() }
        let (composed, decomposed) = (TwoNamesVolume.composed, TwoNamesVolume.decomposed)
        for name in [composed, decomposed] {
            try setup.makeFolder("folder-\(name)")
            try setup.write("file \(scalars(name))", to: name)
            try setup.write("in folder \(scalars(name))", to: "folder-\(name)/\(composed)")
        }
        try setup.makeFolder("models/M/sub")
        try setup.write("weights", to: "models/M/weights.gguf")
        try setup.write("own", to: "models/M/sub/\(decomposed)")
        let links = [
            "relative": "../../\(composed)", "other": "../../\(decomposed)", "absolute": "\(setup.root)/\(composed)",
            "folder": "../../folder-\(composed)", "sub/through-folder": "../folder/\(composed)",
            "own": "sub/\(decomposed)", "own-absolute": "\(setup.root)/models/M/sub/\(decomposed)",
        ]
        for (path, target) in links { try setup.link("models/M/\(path)", to: target) }
        func contents() -> [String: String?] {
            Dictionary(uniqueKeysWithValues: links.keys.map { ($0, setup.read("models/M/" + ($0 == "folder" ? "folder/\(composed)" : $0))) })
        }
        let before = contents()
        try #require(before["relative"] == "file <11938>" && !before.values.contains(nil))

        let models = await ProviderRegistry(providers: []).scanAll(customFolders: [setup.root + "/models"]).models
        try #require(models.count == 1)
        let archive = try await setup.engine.archive(model: models[0], options: setup.options)
        try #require(!PathHelpers.itemExists(at: setup.root + "/models/M"))
        _ = try await setup.engine.restore(manifest: archive, options: setup.options)

        #expect(contents() == before)
        for (path, target) in links {
            #expect(PathHelpers.linkTarget(at: "\(setup.root)/models/M/\(path)").map(scalars) == scalars(target), "\(path)")
        }
    }

    @Test("A restored link to a file in the model leads there if its target encodes an accent in another way than the restored name")
    func leadsToOwnFile() async throws {
        let setup = try TwoNamesVolume()
        defer { setup.cleanup() }
        // As archived on a Mac's own disk, where the links work.
        try setup.makeFolder("models/M/sub")
        try setup.write("weights", to: "models/M/weights.gguf")
        try setup.write("own", to: "models/M/sub/\(TwoNamesVolume.decomposed)")
        try setup.link("models/M/relative", to: "sub/\(TwoNamesVolume.composed)")
        try setup.link("models/M/sub/absolute", to: "\(setup.root)/models/M/sub/\(TwoNamesVolume.composed)")
        let models = await ProviderRegistry(providers: []).scanAll(customFolders: [setup.root + "/models"]).models
        try #require(models.count == 1)
        let archive = try await setup.engine.archive(model: models[0], options: setup.options)

        _ = try await setup.engine.restore(manifest: archive, options: setup.options)
        #expect(setup.read("models/M/relative") == "own")
        #expect(setup.read("models/M/sub/absolute") == "own")
    }

    @Test("Only names in the model, and that of its folder, are changed in a link's target")
    func changedNames() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let (c, d) = (Self.composed, Self.decomposed)
        let root = PathHelpers.canonicalFolder(sandbox.homeURL).path
        for folder in ["models", "elsewhere/deep"] {
            try fm.createDirectory(atPath: "\(root)/\(folder)", withIntermediateDirectories: true)
        }
        // A link to the model's folder from another one, which doesn't work until the model is restored.
        try fm.createSymbolicLink(atPath: "\(root)/elsewhere/to-model", withDestinationPath: "../models/\(d)")
        try fm.createSymbolicLink(atPath: "\(root)/models/to-deep", withDestinationPath: "../elsewhere/deep")
        let links = [
            SymlinkRecord(linkPath: "out", target: "../../elsewhere"), SymlinkRecord(linkPath: "sub/in", target: "../other"),
            SymlinkRecord(linkPath: "loop", target: "loop"), SymlinkRecord(linkPath: c, target: "../.."),
        ]
        let targets = RestoredLinkTargets(modelURL: URL(fileURLWithPath: "\(root)/models/\(d)"), links: links)
        func expect(_ target: String, at path: String = "sub/link", becomes expected: String, _ comment: Comment? = nil) {
            #expect(scalars(targets.target(of: SymlinkRecord(linkPath: path, target: target))) == scalars(expected), comment)
        }

        expect("../\(c)/x", at: "sub/link", becomes: "../\(d)/x", "a link in the model, with an accent in its name")
        expect("\(c).gguf", becomes: "\(d).gguf")
        expect(".//\(c)/./", becomes: ".//\(d)/./", "the rest stays as it is")
        expect("../../\(c).gguf", becomes: "../../\(c).gguf", "next to the model")
        expect("../../../\(c)/\(c)", becomes: "../../../\(c)/\(c)")
        expect("../../\(c)/\(c)", becomes: "../../\(d)/\(d)", "out of the model and back")
        expect("\(root)/models/\(c)/\(c)", becomes: "\(root)/models/\(d)/\(d)")
        expect("\(root)/models/M/\(c)", becomes: "\(root)/models/M/\(c)", "another model")
        expect("/\(c)/\(c)", becomes: "/\(c)/\(c)")
        expect("../out/\(c)", becomes: "../out/\(c)", "through a link that leads out of the model")
        expect("in/\(c)", becomes: "in/\(d)", "through a link that stays in the model")
        expect("../\(c)/\(c)", becomes: "../\(d)/\(c)", "through a link with an accent in its name")
        expect("\(root)/elsewhere/to-model/\(c)", becomes: "\(root)/elsewhere/to-model/\(d)", "through a link that leads to the model")
        expect("../../to-deep/../\(c)", becomes: "../../to-deep/../\(c)", "`..` after a link")
        expect("../../to-deep/../to-model/\(c)", becomes: "../../to-deep/../to-model/\(d)")
        expect("../loop/x", becomes: "../loop/x", "a loop of links leads nowhere, but must not be followed forever")
        expect("../OUT/\(c)", becomes: "../OUT/\(c)", "a Mac's own disk ignores case")
        expect("../../\(c.uppercased())/\(c)", becomes: "../../\(d.uppercased())/\(d)")
        expect("\u{301}/\(c)", becomes: "\u{301}/\(d)", "a name that starts with an accent")
        expect("../../\u{301}\(c)", becomes: "../../\u{301}\(c)")
    }

    @Test("A name that differs from the model's only in how an accent is encoded is another one if something else has it")
    func anotherModel() throws {
        let setup = try TwoNamesVolume()
        defer { setup.cleanup() }
        let (c, d) = (TwoNamesVolume.composed, TwoNamesVolume.decomposed)
        let root = PathHelpers.canonicalFolder(setup.volume.url).path
        func expect(_ target: String, becomes expected: String, inModel path: String, _ comment: Comment? = nil) {
            let targets = RestoredLinkTargets(
                modelURL: URL(fileURLWithPath: "\(root)/\(path)"), links: [SymlinkRecord(linkPath: "out", target: "../..")]
            )
            #expect(scalars(targets.target(of: SymlinkRecord(linkPath: "link", target: target))) == scalars(expected), comment)
        }
        expect("../\(c)/\(c)", becomes: "../\(d)/\(d)", inModel: d, "nothing else has the name")
        try setup.makeFolder(c)
        expect("../\(c)/\(c)", becomes: "../\(c)/\(c)", inModel: d)
        try setup.makeFolder(d)
        expect("../\(c)/\(c)", becomes: "../\(c)/\(c)", inModel: d)
        expect("OUT/\(c)", becomes: "OUT/\(d)", inModel: d, "this volume doesn't ignore case, so this isn't the link")

        // The same for a folder above the model.
        for file in ["M/\(c)", "N/\(c)"] { expect("\(root)/\(c)/\(file)", becomes: "\(root)/\(c)/\(file)", inModel: "\(d)/M") }
        try #require(rmdir("\(root)/\(c)") == 0)
        expect("\(root)/\(c)/.//M/\(c)", becomes: "\(root)/\(d)/.//M/\(d)", inModel: "\(d)/M")
        expect("\(root)/\(c)/N/\(c)", becomes: "\(root)/\(c)/N/\(c)", inModel: "\(d)/M", "something else that is gone")
        expect("\(root)/\(c)", becomes: "\(root)/\(c)", inModel: "\(d)/M", "only the folder above the model")
    }

    @Test("Before a restore, a linked file counts as missing if only one with another encoding of its name is there", arguments: [false, true])
    func missingLinkedFile(isFolder: Bool) async throws {
        let setup = try TwoNamesVolume()
        defer { setup.cleanup() }
        let (composed, decomposed) = (TwoNamesVolume.composed, TwoNamesVolume.decomposed)
        try setup.makeFolder("hub")
        func add(_ name: String) throws {
            if isFolder { try setup.makeFolder(name) }
            try setup.write("weights", to: isFolder ? "\(name)/\(composed)" : name)
        }
        func warnings(linkTarget: String) async -> [String] {
            let archive = ArchiveManifest(
                archiveId: UUID().uuidString, providerId: .huggingFace, displayName: "org/repo", metadata: ModelMetadata(),
                originalRoot: setup.root + "/hub", originalRelativePath: "models--org--repo", archiveFolderRelativePath: "archives/x",
                archivedAt: Date(), totalBytes: 0, files: [], symlinks: [SymlinkRecord(linkPath: "snapshots/1/weights", target: linkTarget)]
            )
            return await setup.engine.preflightRestore(manifests: [archive], options: setup.options).warnings.map(\.title)
        }

        try add(decomposed)
        #expect(await warnings(linkTarget: "../../../../\(composed)") == ["org/repo will be incomplete after restoring"])
        #expect(await warnings(linkTarget: "../../../../\(decomposed)") == ["The archive of org/repo is incomplete"])
        try add(composed)
        #expect(await warnings(linkTarget: "../../../../\(composed)") == ["The archive of org/repo is incomplete"])
        // Through a link whose own target has the accent.
        try setup.link("way", to: composed)
        #expect(await warnings(linkTarget: setup.root + "/way") == ["The archive of org/repo is incomplete"])
        try #require(rename("\(setup.root)/\(composed)", "\(setup.root)/moved") == 0)
        #expect(await warnings(linkTarget: setup.root + "/way") == ["org/repo will be incomplete after restoring"])
    }

    @Test("Before a restore, a linked file counts as missing if it was in another repo whose path differs only in how an accent is encoded")
    func missingFileInAnotherRepo() async throws {
        let setup = try TwoNamesVolume()
        defer { setup.cleanup() }
        let (composed, decomposed) = (TwoNamesVolume.composed, TwoNamesVolume.decomposed)
        func warnings(hub: String, repo: String, linkTarget: String) async -> [String] {
            let archive = ArchiveManifest(
                archiveId: UUID().uuidString, providerId: .huggingFace, displayName: "org/repo", metadata: ModelMetadata(),
                originalRoot: "\(setup.root)/\(hub)", originalRelativePath: repo, archiveFolderRelativePath: "archives/x",
                archivedAt: Date(), totalBytes: 0, files: [], symlinks: [SymlinkRecord(linkPath: "snapshots/1/weights", target: linkTarget)]
            )
            return await setup.engine.preflightRestore(manifests: [archive], options: setup.options).warnings.map(\.title)
        }
        let (incomplete, linked) = ("org/repo will be incomplete after restoring", "The archive of org/repo is incomplete")

        // The name of the repo, and that of a folder above it.
        for (hub, repo, other) in [("hub", decomposed, "hub/\(composed)"), (decomposed, "repo", "\(composed)/repo")] {
            try setup.makeFolder(hub)
            let target = "\(setup.root)/\(other)/blobs/1"
            #expect(await warnings(hub: hub, repo: repo, linkTarget: target) == [], "nothing else has the name, so it's the repo itself")
            try setup.makeFolder("\(other)/blobs")
            #expect(await warnings(hub: hub, repo: repo, linkTarget: target) == [incomplete])
            try setup.write("weights", to: "\(other)/blobs/1")
            #expect(await warnings(hub: hub, repo: repo, linkTarget: target) == [linked])
            // Without the other repo, but with the folder above it.
            for path in ["blobs/1", "blobs"] { try #require(remove("\(setup.root)/\(other)/\(path)") == 0) }
            if hub == decomposed {
                try #require(rmdir("\(setup.root)/\(other)") == 0)
                #expect(await warnings(hub: hub, repo: repo, linkTarget: target) == [incomplete])
            }
        }

        // The same for a repo behind a link, where a link to one of the archived files needs nothing else.
        func unarchived(linkTarget: String) -> [String] {
            let archive = ArchiveManifest(
                archiveId: "1", providerId: .huggingFace, displayName: "org/repo", metadata: ModelMetadata(), originalRoot: "/hub",
                originalRelativePath: "repo", archiveFolderRelativePath: "archives/x", archivedAt: Date(), totalBytes: 0,
                files: [ModelFileRecord(relativePath: "blobs/1", sizeBytes: 1)],
                symlinks: [SymlinkRecord(linkPath: "snapshots/1/weights", target: linkTarget)]
            )
            let repoURL = URL(fileURLWithPath: "\(setup.root)/behind/\(decomposed)")
            return archive.unarchivedFiles(
                atRepoPath: repoURL.path, aliasPaths: ["\(setup.root)/\(decomposed)-alias"],
                restoredTargets: RestoredLinkTargets(modelURL: repoURL, links: archive.symlinks)
            ).map { scalars($0.path) }
        }
        try setup.makeFolder("behind/\(decomposed)")
        let absolute = "\(setup.root)/behind/\(composed)/blobs/1"
        for target in [absolute, "../../../\(composed)/blobs/1"] { #expect(unarchived(linkTarget: target) == []) }
        try setup.makeFolder("behind/\(composed)")
        for target in [absolute, "../../../\(composed)/blobs/1"] { #expect(unarchived(linkTarget: target) == [scalars(absolute)]) }
        // Restoring doesn't create the link to the repo's folder, so a link must have its name as it is.
        try setup.link("\(decomposed)-alias", to: "behind/\(decomposed)")
        #expect(unarchived(linkTarget: "\(setup.root)/\(decomposed)-alias/blobs/1") == [])
        let otherAlias = "\(setup.root)/\(composed)-alias/blobs/1"
        #expect(unarchived(linkTarget: otherAlias) == [scalars(otherAlias)])
    }

    @Test("Before a restore, links are checked with the targets that they will get")
    func checksRestoredTargets() async throws {
        let setup = try TwoNamesVolume()
        defer { setup.cleanup() }
        let root = PathHelpers.canonicalFolder(setup.volume.url).path
        let (composed, decomposed) = (TwoNamesVolume.composed, TwoNamesVolume.decomposed)
        func restoredTarget(_ target: String, repo: String) async throws -> (target: String?, warnings: [String]) {
            let archive = ArchiveManifest(
                archiveId: UUID().uuidString, providerId: .huggingFace, displayName: "org/repo", metadata: ModelMetadata(),
                originalRoot: "\(root)/\(decomposed)", originalRelativePath: repo, archiveFolderRelativePath: "archives/x",
                archivedAt: Date(), totalBytes: 0, files: [], symlinks: [SymlinkRecord(linkPath: "snapshots/1/weights", target: target)]
            )
            let warnings = await setup.engine.preflightRestore(manifests: [archive], options: setup.options).warnings.map(\.title)
            _ = try await setup.engine.restore(manifest: archive, options: setup.options)
            return (PathHelpers.linkTarget(at: "\(root)/\(decomposed)/\(repo)/snapshots/1/weights").map(scalars), warnings)
        }

        // The hub's folder has another repo with the composed name, but nothing has the composed name of the hub, so the link must
        // have been to this repo.
        try setup.makeFolder("\(decomposed)/\(composed)")
        let own = try await restoredTarget("\(root)/\(composed)/\(composed)/blobs/1", repo: decomposed)
        #expect(own.target == scalars("\(root)/\(decomposed)/\(decomposed)/blobs/1") && own.warnings == [])
        // Not a direct way to the repo, so the target stays as it is and leads nowhere.
        try setup.makeFolder("\(decomposed)/cache")
        let detour = "\(root)/\(composed)/cache/../M/blobs/1"
        let other = try await restoredTarget(detour, repo: "M")
        #expect(other.target == scalars(detour) && other.warnings == ["org/repo will be incomplete after restoring"])
    }

    @Test("A model isn't restored if a link in its archive has a NUL, which would cut off the rest", arguments: [("link", "a\0b"), ("li\0nk", "a")])
    func linkWithNUL(path: String, target: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let archive = ArchiveManifest(
            archiveId: UUID().uuidString, providerId: .custom, displayName: "M", metadata: ModelMetadata(), originalRoot: "~/models",
            originalRelativePath: "M", archiveFolderRelativePath: "archives/x", archivedAt: Date(), totalBytes: 0, files: [],
            symlinks: [SymlinkRecord(linkPath: path, target: target)]
        )
        let options = TransferOptions(localRestoreSafetyBufferBytes: 1024, restoreHomeDirectory: sandbox.homeURL.path)
        await #expect(throws: TransferError.self) { try await engine.restore(manifest: archive, options: options) }
        #expect(!PathHelpers.itemExists(at: sandbox.homeURL.path + "/models/M"))
    }
}
