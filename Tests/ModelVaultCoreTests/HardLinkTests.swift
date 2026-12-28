import Foundation
import Testing
@testable import ModelVaultCore

/// Files that have several names on disk, in folders of any provider (MM-6).
@Suite("Hard Links Between Scanned Folders")
struct HardLinkTests {
    private static let weights = Data((0..<(96 * 1024)).map { UInt8($0 % 249) })

    private func link(_ file: URL, to relativeToHome: String, in sandbox: SyntheticSandbox) throws -> URL {
        let url = sandbox.homeURL.appendingPathComponent(relativeToHome)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: file, to: url)
        return url
    }

    private func batch(_ models: [LocalModel], in scan: ScanResult) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
        ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
    }

    @Test("A file with a name in each of three providers' folders is counted once, and reclaimable only with all three")
    func fileInSeveralProviders() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile(".omlx/models/Qwen/model.safetensors", data: Self.weights)
        _ = try link(file, to: "Documents/ComfyUI/models/checkpoints/qwen.safetensors", in: sandbox)
        _ = try link(file, to: "my-models/qwen.safetensors", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        #expect(Set(scan.models.map(\.providerId)) == [.omlx, .comfyUI, .custom])
        #expect(scan.models.allSatisfy { $0.allocatedBytes == bytes && $0.sharedBytes == bytes && $0.reclaimableBytes == 0 })
        #expect(scan.totalLocalAllocatedBytes == bytes)
        for model in scan.models {
            #expect(scan.localAllocatedBytes(for: model.providerId) == bytes)
            #expect(batch(scan.models.filter { $0.id != model.id }, in: scan) == (0, bytes))
        }
        #expect(batch(scan.models, in: scan) == (bytes, 0))
    }

    @Test("A provider's disk usage counts a file that several of its models use once, and leaves out other providers")
    func diskUsageOfOneProvider() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let sharedBlobName = try sandbox.createOllamaSharedBlobFixtures().sharedBlobName
        let sharedBlob = sandbox.homeURL.appendingPathComponent(".ollama/models/blobs/\(sharedBlobName)")
        let file = try sandbox.writeFile("my-models/A/a.gguf", data: Self.weights)
        _ = try link(file, to: "my-models/B/b.gguf", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        let ollama = scan.models.filter { $0.providerId == .ollama }
        try #require(ollama.count == 2 && scan.models.count == 4)
        #expect(scan.localAllocatedBytes(for: .custom) == bytes)
        #expect(scan.localAllocatedBytes(for: .ollama)
            == ollama.reduce(0) { $0 + $1.allocatedBytes } - PathHelpers.fileAttributes(at: sharedBlob).allocated)
        #expect(scan.localAllocatedBytes(for: .ollama) + bytes == scan.totalLocalAllocatedBytes)
        #expect(scan.localAllocatedBytes(for: .huggingFace) == 0)
    }

    @Test("A stray file that has another name is marked as shared, whether it is found in a folder or scanned by itself")
    func strayFile() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("Downloads/model.gguf", data: Self.weights)
        _ = try link(file, to: "elsewhere/model.gguf", in: sandbox)

        let scanner = StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 1)
        for path in [file.path, file.deletingLastPathComponent().path] {
            let model = try #require(try await scanner.scan(directory: path, env: sandbox.environment()).first)
            #expect(model.sharedBytes == model.allocatedBytes)
            #expect(model.reclaimableBytes == 0)
        }
    }

    @Test("A file with two names in one model's folder is counted once and isn't shared")
    func twoNamesInOneModel() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("my-models/Qwen/a.gguf", data: Self.weights)
        _ = try link(file, to: "my-models/Qwen/b.gguf", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        let model = try #require(scan.models.first)
        #expect(model.totalBytes == 2 * Int64(Self.weights.count)) // An archive holds both.
        #expect(model.allocatedBytes == bytes)
        #expect(model.reclaimableBytes == bytes)
        #expect(scan.totalLocalAllocatedBytes == bytes)
        #expect(batch([model], in: scan) == (bytes, 0))
    }

    @Test("An Ollama blob hard-linked into a custom folder is freed with the last model that uses either name")
    func ollamaBlobInCustomFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let blobName = try sandbox.createOllamaSharedBlobFixtures().sharedBlobName
        let blob = sandbox.homeURL.appendingPathComponent(".ollama/models/blobs/\(blobName)")
        let bytes = PathHelpers.fileAttributes(at: blob).allocated
        let before = await ProviderRegistry().scanAll(env: sandbox.environment())
        _ = try link(blob, to: "my-models/llama.gguf", in: sandbox)

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        try #require(scan.models.count == 3)
        #expect(scan.totalLocalAllocatedBytes == before.totalLocalAllocatedBytes)
        for model in scan.models {
            #expect(batch(scan.models.filter { $0.id != model.id }, in: scan).remainingSharedBytes == bytes)
        }
        #expect(batch(scan.models, in: scan) == (scan.totalLocalAllocatedBytes, 0))

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = TransferOptions(nasSafetyBufferBytes: 1024 * 1024, keepLocalCopyOnArchive: true)
        var freed: [Int64] = []
        for model in scan.models.sorted(by: { $0.providerId == .ollama && $1.providerId != .ollama }) {
            let manifest = try await engine.archive(model: model, options: options)
            freed.append(try await engine.freeLocalSpaceIfArchived(model: model, manifest: manifest))
        }
        #expect(!FileManager.default.fileExists(atPath: blob.path))
        #expect(freed.last == bytes)
        #expect(freed.reduce(0, +) == scan.totalLocalAllocatedBytes)
    }

    @Test("Two Ollama folders that each hold their own copy of a blob use its space twice")
    func separateOllamaCopies() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        _ = try sandbox.createOllamaSharedBlobFixtures()
        let one = await ProviderRegistry().scanAll(env: sandbox.environment())
        let second = sandbox.homeURL.appendingPathComponent("other-ollama")
        try FileManager.default.copyItem(at: sandbox.homeURL.appendingPathComponent(".ollama/models"), to: second)

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(extraEnv: ["OLLAMA_MODELS": second.path]))
        #expect(scan.totalLocalAllocatedBytes == 2 * one.totalLocalAllocatedBytes)
        let inSecond = scan.models.filter { $0.rootPath == second.path }
        #expect(batch(inSecond, in: scan) == (one.totalLocalAllocatedBytes, 0))
    }

    @Test("An Ollama blob that another model started to use after the scan isn't promised as reclaimable", arguments: [false, true])
    func ollamaBlobSharedAfterScan(byHardLink: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let root = sandbox.homeURL.appendingPathComponent(".ollama/models")
        let blobName = try sandbox.createOllamaSharedBlobFixtures().uniqueBlob1
        let blob = root.appendingPathComponent("blobs/\(blobName)")
        let bytes = PathHelpers.fileAttributes(at: blob).allocated
        let scan = await ProviderRegistry().scanAll(env: sandbox.environment())
        let model = try #require(scan.models.first { $0.ollamaBlobDigests.contains(blobName) })
        #expect(try #require(model.files.first { $0.relativePath == "blobs/\(blobName)" }).isSharedBlob == false)
        let before = batch([model], in: scan)

        if byHardLink {
            _ = try link(blob, to: "elsewhere/config.json", in: sandbox)
        } else {
            let manifest = URL(fileURLWithPath: model.fullPath)
            try FileManager.default.copyItem(at: manifest, to: manifest.deletingLastPathComponent().appendingPathComponent("copy"))
        }
        let live = OllamaProvider.liveLocalBlobRefCounts(in: root.path)
        let after = ProviderRegistry.computeBatchReclaimableBytes(
            selected: [model], sharedBlobRefCounts: ProviderRegistry.holderCounts(for: [model], ollamaRefCounts: [root.path: live])
        )
        #expect(after == (before.reclaimableBytes - bytes, before.remainingSharedBytes + bytes))
    }

    @Test("A name that scans leave out goes with its folder, so it doesn't keep the file")
    func ignoredNameInSelectedFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("my-models/A/a.gguf", data: Self.weights)
        _ = try link(file, to: "my-models/A/._a.gguf", in: sandbox)
        _ = try link(file, to: "my-models/B/b.gguf", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        try #require(scan.models.count == 2)
        for model in scan.models { #expect(batch([model], in: scan) == (0, bytes)) }
        #expect(batch(scan.models, in: scan) == (bytes, 0))
    }

    @Test("A name that scans leave out goes with its folder even if the file itself is in another model")
    func ignoredNameOfAnotherModelsFile() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("my-models/A/a.gguf", data: Self.weights)
        let other = try sandbox.writeFile("my-models/B/b.gguf", data: Self.weights)
        _ = try link(file, to: "my-models/B/._a.gguf", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated
        let otherBytes = PathHelpers.fileAttributes(at: other).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        try #require(scan.models.count == 2)
        #expect(batch(scan.models.filter { $0.displayName == "A" }, in: scan) == (0, bytes))
        #expect(batch(scan.models.filter { $0.displayName == "B" }, in: scan) == (otherBytes, 0))
        #expect(batch(scan.models, in: scan) == (bytes + otherBytes, 0))
        #expect(scan.totalLocalAllocatedBytes == bytes + otherBytes)
    }

    @Test("A name that scans leave out no longer counts once it is deleted")
    func ignoredNameDeletedAfterScan() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("my-models/A/a.gguf", data: Self.weights)
        let ignored = try link(file, to: "my-models/A/._a.gguf", in: sandbox)
        _ = try link(file, to: "backup/a.gguf", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated
        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        #expect(batch(scan.models, in: scan) == (0, bytes))

        try FileManager.default.removeItem(at: ignored)
        let live = ProviderRegistry.holderCounts(for: scan.models, ollamaRefCounts: [:])
        #expect(ProviderRegistry.computeBatchReclaimableBytes(selected: scan.models, sharedBlobRefCounts: live) == (0, bytes))
    }

    @Test("Names that differ only in how an accent is encoded are two names")
    func namesWithEquivalentUnicode() {
        // macOS volumes don't allow both in one folder, but others do.
        let models = ["caf\u{e9}", "cafe\u{301}"].map { name in
            LocalModel(
                providerId: .custom, displayName: name, rootPath: "/models", relativePath: name, fullPath: "/models/\(name)",
                totalBytes: 4096, allocatedBytes: 4096, fileCount: 1,
                files: [ModelFileRecord(
                    relativePath: name, absolutePath: "/models/\(name)", sizeBytes: 4096, isSharedBlob: true, hardLinkID: "1:2"
                )]
            )
        }
        #expect(ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: ["1:2": 2]) == (4096, 0))
        #expect(ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: ["1:2": 3]) == (0, 4096))
    }

    @Test("A file whose names are all in one model's folder is counted once when another model lists them too")
    func overlappingFoldersWithAllNames() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("my-models/A/a.gguf", data: Self.weights)
        _ = try link(file, to: "my-models/A/b.gguf", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models", "~/my-models/A"])
        try #require(scan.models.count == 3)
        #expect(scan.totalLocalAllocatedBytes == bytes)
        #expect(batch(scan.models, in: scan) == (bytes, 0))
    }

    @Test("One name listed by two overlapping folders doesn't stand for the file's other name", arguments: [
        "a.gguf", "caf\u{e9}.gguf", "cafe\u{301}.gguf",
    ])
    func overlappingFolders(name: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("my-models/A/\(name)", data: Self.weights)
        _ = try link(file, to: "backup/a.gguf", in: sandbox)
        let bytes = PathHelpers.fileAttributes(at: file).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models", "~/my-models/A"])
        try #require(scan.models.count == 2)
        #expect(batch(scan.models, in: scan) == (0, bytes))
        #expect(scan.totalLocalAllocatedBytes == bytes)
    }
}

/// Files that several models list because one scanned folder is inside another (MM-26).
@Suite("Overlapping Scanned Folders")
struct OverlappingFolderTests {
    private static let weights = Data((0..<(96 * 1024)).map { UInt8($0 % 249) })

    private func batch(_ models: [LocalModel], in scan: ScanResult) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
        ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
    }

    @Test("Files in a custom folder inside another one are counted once, however its path is typed", arguments: [
        "~/my-models/A", "~/link/A", "~/MY-MODELS/a",
    ])
    func nestedCustomFolders(inner: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("my-models/A/a.gguf", data: Self.weights)
        try sandbox.writeFile("my-models/A/sub/b.gguf", data: Self.weights)
        try sandbox.writeFile("my-models/C/c.gguf", data: Self.weights)
        try FileManager.default.createSymbolicLink(
            at: sandbox.homeURL.appendingPathComponent("link"),
            withDestinationURL: sandbox.homeURL.appendingPathComponent("my-models")
        )
        // A volume that tells upper and lower case apart has no folder with the last path.
        guard FileManager.default.fileExists(atPath: sandbox.environment().expand(inner)) else { return }

        let outerOnly = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        #expect(outerOnly.totalLocalAllocatedBytes == outerOnly.models.reduce(0) { $0 + $1.allocatedBytes })

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models", inner])
        try #require(scan.models.count == 4)
        #expect(scan.totalLocalAllocatedBytes == outerOnly.totalLocalAllocatedBytes)
        #expect(batch(scan.models, in: scan) == (scan.totalLocalAllocatedBytes, 0))
        for model in scan.models { #expect(batch([model], in: scan) == (model.allocatedBytes, 0)) }
    }

    @Test("A custom folder that holds another provider's folder doesn't add that provider's files to the total")
    func customFolderAroundProviderFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile(".omlx/models/Qwen/model.safetensors", data: Self.weights)
        let before = await ProviderRegistry().scanAll(env: sandbox.environment())

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/.omlx"])
        #expect(Set(scan.models.map(\.providerId)) == [.omlx, .custom])
        #expect(scan.totalLocalAllocatedBytes == before.totalLocalAllocatedBytes)
    }

    @Test("Files in a stray scan folder are counted once if a folder in it, or the file itself, is scanned too", arguments: [
        "~/Downloads/models", "~/Downloads/models/a.gguf", "~/Downloads/models/A.GGUF",
    ])
    func nestedStrayFolders(inner: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("Downloads/models/a.gguf", data: Self.weights)
        // A volume that tells upper and lower case apart has no file with the last path.
        guard FileManager.default.fileExists(atPath: sandbox.environment().expand(inner)) else { return }
        // Stray scans leave out files under 50 MB. A sparse file has that size without using the space.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()

        let scan = await ProviderRegistry().scanAll(
            env: sandbox.environment(), includeStrayScanIn: ["~/Downloads", inner]
        )
        try #require(scan.models.count == 2)
        #expect(scan.totalLocalAllocatedBytes == PathHelpers.fileAttributes(at: file).allocated)
    }

    @Test("An Ollama blob inside a custom folder's model is counted once, and is freed with that model whatever tags use it")
    func ollamaFolderInsideModel() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let blobName = try sandbox.createOllamaSharedBlobFixtures().sharedBlobName
        let before = await ProviderRegistry().scanAll(env: sandbox.environment())
        // With weights directly in it, the whole Ollama folder is one model of the custom folder.
        let extra = try sandbox.writeFile(".ollama/models/extra.gguf", data: Self.weights)
        let extraBytes = PathHelpers.fileAttributes(at: extra).allocated
        let blob = sandbox.homeURL.appendingPathComponent(".ollama/models/blobs/\(blobName)")
        let blobBytes = PathHelpers.fileAttributes(at: blob).allocated

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/.ollama"])
        let folder = try #require(scan.models.first { $0.providerId == .custom })
        let tags = scan.models.filter { $0.providerId == .ollama }
        try #require(folder.files.contains { $0.relativePath == "blobs/\(blobName)" })
        try #require(tags.count == 2)
        #expect(scan.totalLocalAllocatedBytes == before.totalLocalAllocatedBytes + extraBytes)
        #expect(batch([tags[0]], in: scan).remainingSharedBytes == blobBytes)
        #expect(batch([folder, tags[0]], in: scan) == (scan.totalLocalAllocatedBytes, 0))
        #expect(batch([folder], in: scan) == (scan.totalLocalAllocatedBytes, 0))
    }

    private func model(_ name: String, listing files: [ModelFileRecord]) -> LocalModel {
        LocalModel(
            providerId: .custom, displayName: name, rootPath: "/models", relativePath: name, fullPath: "/models/\(name)",
            totalBytes: 0, allocatedBytes: files.reduce(0) { $0 + $1.allocatedBytes }, fileCount: files.count, files: files
        )
    }

    @Test("Files whose names differ only in how an accent is encoded are counted separately")
    func namesWithEquivalentUnicode() {
        // macOS volumes don't allow both in one folder, but others do.
        let files = ["caf\u{e9}", "cafe\u{301}"].map {
            ModelFileRecord(relativePath: $0, absolutePath: "/models/A/\($0)", sizeBytes: 4096)
        }
        #expect(ProviderRegistry.computeBatchReclaimableBytes(selected: [model("A", listing: files)], sharedBlobRefCounts: [:]) == (8192, 0))
    }

    @Test("A file that one model lists twice, with its disk space only once, keeps that space", arguments: [[4096, 0], [0, 4096]])
    func fileListedTwiceByOneModel(allocated: [Int64]) {
        // As for a repo with two links to one file in Hugging Face's shared store.
        let files = allocated.enumerated().map { index, bytes in
            ModelFileRecord(relativePath: "blobs/\(index)", absolutePath: "/hub/blobs/x", sizeBytes: 4096, allocatedBytes: bytes)
        }
        #expect(ProviderRegistry.computeBatchReclaimableBytes(selected: [model("A", listing: files)], sharedBlobRefCounts: [:]) == (4096, 0))
    }
}
