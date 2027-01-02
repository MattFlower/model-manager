import Foundation
import Testing
@testable import ModelVaultCore

@Suite("Provider Discovery & Refcounting")
struct ProviderTests {
    @Test("Scans Hugging Face, Ollama, oMLX, ComfyUI, and uninstalled MTPLX accurately")
    func scansAllMajorProviders() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.installFakeBinary("ollama")
        try sandbox.installFakeBinary("omlx")
        try sandbox.installFakeApp("ComfyUI.app")
        // Intentionally do NOT install mtplx to verify orphaned detection!

        try sandbox.createHuggingFaceModel()
        _ = try sandbox.createOllamaSharedBlobFixtures()
        try sandbox.createComfyUIFixtures()
        try sandbox.createOMLXAndMTPLXFixtures()

        let registry = ProviderRegistry()
        let result = await registry.scanAll(env: sandbox.environment())

        // Hugging Face
        let hfModels = result.models.filter { $0.providerId == .huggingFace }
        #expect(hfModels.count == 1)
        #expect(hfModels[0].displayName == "meta-llama/Llama-3.3-8B-Instruct")
        #expect(hfModels[0].symlinks.count == 2)
        #expect(hfModels[0].files.count == 3) // 2 blobs + refs/main (.DS_Store ignored!)
        #expect(hfModels[0].metadata.architecture == "llama")

        // Ollama shared-blob accounting
        let ollamaModels = result.models.filter { $0.providerId == .ollama }
        #expect(ollamaModels.count == 2)
        for m in ollamaModels {
            #expect(m.sharedBytes > 0)
            #expect(m.reclaimableBytes < m.allocatedBytes)
        }

        // Batch reclaimable math: selecting BOTH Ollama models makes the shared blob reclaimable!
        let singleBatch = ProviderRegistry.computeBatchReclaimableBytes(
            selected: [ollamaModels[0]],
            sharedBlobRefCounts: result.sharedBlobRefCounts
        )
        let bothBatch = ProviderRegistry.computeBatchReclaimableBytes(
            selected: ollamaModels,
            sharedBlobRefCounts: result.sharedBlobRefCounts
        )
        #expect(singleBatch.remainingSharedBytes > 0)
        #expect(bothBatch.remainingSharedBytes == 0)
        #expect(bothBatch.reclaimableBytes > singleBatch.reclaimableBytes)

        // ComfyUI categories
        let comfyModels = result.models.filter { $0.providerId == .comfyUI }
        #expect(comfyModels.count == 2)
        let categories = Set(comfyModels.compactMap { $0.metadata.category })
        #expect(categories == ["Checkpoint", "LoRA"])

        // oMLX installed + shard count
        let omlxModels = result.models.filter { $0.providerId == .omlx }
        #expect(omlxModels.count == 1)
        #expect(omlxModels[0].installStatus == .installed)
        #expect(omlxModels[0].metadata.shardCount == 2)

        // MTPLX uninstalled -> orphaned!
        let mtplxModels = result.models.filter { $0.providerId == .mtplx }
        #expect(mtplxModels.count == 1)
        #expect(mtplxModels[0].installStatus == .notInstalled)
        #expect(mtplxModels[0].isOrphaned == true)
    }

    @Test("Deduplicates overlapping roots when oMLX settings.json points to Hugging Face hub")
    func deduplicatesOverlappingRoots() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createHuggingFaceModel()
        let hfHubPath = sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub").path
        let settingsJSON = "{\"model_dir\": \"\(hfHubPath)\"}"
        try sandbox.writeFile(".omlx/settings.json", data: Data(settingsJSON.utf8))

        let registry = ProviderRegistry()
        let result = await registry.scanAll(env: sandbox.environment())

        let hfModels = result.models.filter { $0.providerId == .huggingFace }
        let omlxModels = result.models.filter { $0.providerId == .omlx }
        #expect(hfModels.count == 1)
        #expect(omlxModels.isEmpty)
        #expect(hfModels[0].secondaryProviders.contains(.omlx))
    }

    @Test("Stray model scanner groups sharded safetensors without splitting shards and skips claimed roots")
    func strayScannerGroupsShardsAndSkipsClaimed() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createHuggingFaceModel()
        try sandbox.writeFile("Downloads/my-sharded-llm/model.safetensors.index.json", data: Data("{}".utf8))
        try sandbox.writeFile("Downloads/my-sharded-llm/model-00001-of-00002.safetensors", data: Data(repeating: 0x11, count: 80_000))
        try sandbox.writeFile("Downloads/my-sharded-llm/model-00002-of-00002.safetensors", data: Data(repeating: 0x22, count: 80_000))

        let hfCanonical = sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub").resolvingSymlinksInPath().path
        let scanner = StrayModelScanner(claimedRoots: [hfCanonical], minimumSingleFileBytes: 100_000)
        let strays = try await scanner.scan(directory: sandbox.homeURL.path, env: sandbox.environment())

        #expect(strays.count == 1)
        #expect(strays[0].displayName == "my-sharded-llm")
        #expect(strays[0].fileCount == 3)
        #expect(strays[0].providerId == .stray)
    }

    @Test("Identifies Hugging Face metadata-only stubs (config-only, .no_exist, dangling symlinks) without hiding real weights")
    func detectsHuggingFaceMetadataStubs() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        // 1. Real model with valid resolved 64KB safetensors weight blob
        try sandbox.createHuggingFaceModel(org: "meta-llama", repo: "Real-Model-8B")

        // 2. Classic 8 KB metadata-only stub (refs/main + config.json blob)
        try sandbox.writeFile(".cache/huggingface/hub/models--mlx-community--Qwen4-Stub/refs/main", data: Data("rev1\n".utf8))
        try sandbox.writeFile(".cache/huggingface/hub/models--mlx-community--Qwen4-Stub/blobs/cfg123", data: Data("{\"model_type\":\"qwen\"}".utf8))

        // 3. Stub with 0-byte .no_exist/*.gguf marker AND dangling .gguf symlink
        let ggufStub = sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub/models--AtomicChat--FLUX-GGUF-Stub", isDirectory: true)
        try sandbox.writeFile(".cache/huggingface/hub/models--AtomicChat--FLUX-GGUF-Stub/refs/main", data: Data("rev2\n".utf8))
        try sandbox.writeFile(".cache/huggingface/hub/models--AtomicChat--FLUX-GGUF-Stub/.no_exist/rev2/model-Q6_K.gguf", data: Data())
        let snapDir = ggufStub.appendingPathComponent("snapshots/rev2", isDirectory: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: snapDir.appendingPathComponent("dangling-Q8_0.gguf").path,
            withDestinationPath: "../../blobs/missing-blob"
        )

        let registry = ProviderRegistry()
        let result = await registry.scanAll(env: sandbox.environment())
        let byName = Dictionary(uniqueKeysWithValues: result.models.map { ($0.displayName, $0) })

        #expect(byName["meta-llama/Real-Model-8B"]?.isMetadataStub == false)
        #expect(byName["mlx-community/Qwen4-Stub"]?.isMetadataStub == true)
        #expect(byName["AtomicChat/FLUX-GGUF-Stub"]?.isMetadataStub == true)
    }

    @Test("Counts the shards that the linked index files of a Hugging Face model name", arguments: [
        (indexes: ["r1/model.safetensors.index.json": 2], shards: 2),
        (indexes: ["r2/model.safetensors.index.json": 2], shards: 2), // Only in another revision than the first one.
        (indexes: ["r1/model.safetensors.index.json": 2, "r2/model.safetensors.index.json": 2], shards: 2), // Links to one file.
        (indexes: ["r1/text_encoder/model.safetensors.index.json": 2, "r1/transformer/model.safetensors.index.json": 3], shards: 3),
        (indexes: ["r1/model.safetensors.index.fp16.json": 2], shards: 2),
    ])
    func countsHuggingFaceShardsFromIndex(indexes: [String: Int], shards: Int) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let repo = ".cache/huggingface/hub/models--org--Split"

        func link(_ path: String, to data: Data) throws {
            let blob = try sandbox.writeFile("\(repo)/blobs/\(SyntheticSandbox.sha256Hex(data))", data: data)
            let link = sandbox.homeURL.appendingPathComponent("\(repo)/snapshots/\(path)")
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            let up = String(repeating: "../", count: path.split(separator: "/").count)
            try FileManager.default.createSymbolicLink(
                atPath: link.path, withDestinationPath: "\(up)blobs/\(blob.lastPathComponent)"
            )
        }
        // In each revision, because the folders can be listed in any order.
        for revision in ["r1", "r2"] {
            try link("\(revision)/config.json", to: Data("{\"model_type\": \"llama\"}".utf8))
        }
        for (path, count) in indexes {
            let names = (0..<count).map { "part-\($0).safetensors" }
            let weightMap = Dictionary(uniqueKeysWithValues: names.map { ("layer.\($0)", $0) })
            try link(path, to: JSONSerialization.data(withJSONObject: ["weight_map": weightMap], options: .sortedKeys))
            for name in names {
                try link("\((path as NSString).deletingLastPathComponent)/\(name)", to: Data("\(path) \(name)".utf8))
            }
        }

        let models = await ProviderRegistry().scanAll(env: sandbox.environment()).models
        #expect(models.map(\.metadata.shardCount) == [shards])
        #expect(models.map(\.metadata.architecture) == ["llama"])
    }

    @Test("Uses the largest shard count of a Hugging Face model's regular files, links, indexes and numbered names")
    func usesLargestHuggingFaceShardCount() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let hub = ".cache/huggingface/hub"

        func index(_ count: Int) throws -> Data {
            let weightMap = Dictionary(uniqueKeysWithValues: (0..<count).map { ("layer.\($0)", "part-\($0).safetensors") })
            return try JSONSerialization.data(withJSONObject: ["weight_map": weightMap])
        }
        func link(_ path: String, to data: Data) throws {
            let elsewhere = try sandbox.writeFile("elsewhere/\(UUID().uuidString)", data: data)
            let link = sandbox.homeURL.appendingPathComponent("\(hub)/\(path)")
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        }
        let weights = Data("weights".utf8)

        // A regular file already tells the format and quantization.
        try sandbox.writeFile("\(hub)/models--org--Known/snapshots/r1/extra-Q8_0.gguf", data: weights)
        try link("models--org--Known/snapshots/r1/model.safetensors.index.json", to: index(3))
        try link("models--org--Known/snapshots/r1/config.json", to: Data("{\"model_type\": \"llama\"}".utf8))

        try sandbox.writeFile("\(hub)/models--org--Regular/snapshots/r1/a/model.safetensors.index.json", data: index(2))
        try link("models--org--Regular/snapshots/r1/b/model.safetensors.index.json", to: index(4))

        try link("models--org--Mixed/snapshots/r1/encoder/model.safetensors.index.json", to: index(2))
        for shard in 1...3 {
            try link("models--org--Mixed/snapshots/r1/transformer/model-0000\(shard)-of-00003.safetensors", to: weights)
        }

        try sandbox.writeFile("\(hub)/models--org--Partly/snapshots/r1/model-00001-of-00003.safetensors", data: weights)
        for shard in 2...3 {
            try link("models--org--Partly/snapshots/r1/model-0000\(shard)-of-00003.safetensors", to: weights)
        }

        try link("models--org--Markers/snapshots/r1/model.safetensors.index.json", to: index(2))
        for shard in 1...3 {
            try sandbox.writeFile("\(hub)/models--org--Markers/.no_exist/r1/model-0000\(shard)-of-00003.bin", data: Data())
        }

        // Sets of two and three files with the same prefix.
        for total in 2...3 {
            for shard in 1...total {
                try link("models--org--Leftover/snapshots/r1/model-0000\(shard)-of-0000\(total).safetensors", to: weights)
            }
        }

        // The same two files in two revisions.
        for revision in ["r1", "r2"] {
            for shard in 1...2 {
                try link("models--org--Revisions/snapshots/\(revision)/model-0000\(shard)-of-00002.safetensors", to: weights)
            }
        }

        let models = await ProviderRegistry().scanAll(env: sandbox.environment()).models
        #expect(models.first { $0.displayName == "org/Known" }?.metadata.architecture == "llama")
        let counts = Dictionary(uniqueKeysWithValues: models.map { ($0.displayName, $0.metadata.shardCount) })
        #expect(counts == ["org/Known": 3, "org/Regular": 4, "org/Mixed": 3, "org/Partly": 3, "org/Revisions": 2, "org/Markers": 2, "org/Leftover": 3])
    }

    @Test("Doesn't add up numbered files whose prefixes differ only in case")
    func countsShardsByCaseOfPrefix() {
        let files = ["Encoder", "encoder"].flatMap { prefix in
            (1...2).map { ModelFileRecord(relativePath: "\(prefix)-0000\($0)-of-00002.bin", sizeBytes: 1) }
        }
        #expect(MetadataSniffer.sniff(name: "example", files: files).shardCount == 2)
    }

    @Test("Doesn't count numbered files beyond their total", arguments: [
        (numbers: [1, 2, 3], shards: 2), (numbers: [1, 3], shards: nil), (numbers: [0, 1], shards: nil),
    ] as [(numbers: [Int], shards: Int?)])
    func ignoresShardsBeyondTotal(numbers: [Int], shards: Int?) {
        let files = numbers.map { ModelFileRecord(relativePath: "model-0000\($0)-of-00002.bin", sizeBytes: 1) }
        #expect(MetadataSniffer.sniff(name: "example", files: files).shardCount == shards)
    }

    @Test("Only reads files as an index whose whole name is that of one")
    func ignoresIndexWithNewlineInName() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        for (name, shards) in [("model.bin.index.json", 2), ("model.bin.index.json\n", nil)] as [(String, Int?)] {
            let file = try sandbox.writeFile(name, data: Data(#"{"weight_map": {"a": "x.bin", "b": "y.bin"}}"#.utf8))
            let record = ModelFileRecord(relativePath: name, absolutePath: file.path, sizeBytes: 1)
            #expect(MetadataSniffer.sniff(name: "example", files: [record]).shardCount == shards)
        }
    }

    @Test("Counts a file once, however an index spells its name")
    func countsFilesOfIndexByName() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        func count(_ names: [String], place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)) -> Int {
            MetadataSniffer.fileCount(ofNames: names, in: sandbox.homeURL.path, place: place)
        }
        #expect(count(["a", "./a", "b/../a", ".//a"]) == 1)
        #expect(count(["a", "", ".", "..", "b/.."]) == 1)
        #expect(count(["a", "../a"]) == 2)
        #expect(count(["a", "b", "c/a"]) == 3)

        let accents = ["caf\u{e9}", "cafe\u{301}"]
        #expect(count(accents) == 1) // Neither is there.
        try sandbox.writeFile(accents[0], data: Data("weights".utf8))
        #expect(count(accents) == 1) // The Mac's own disk.
        let (one, other) = (PathHelpers.place(ofItemAt: sandbox.homeURL.path), PathHelpers.place(ofItemAt: sandbox.binURL.path))
        try #require(one != nil && other != nil)
        #expect(count(accents) { $0.unicodeScalars.contains("\u{e9}") ? one : other } == 2) // Some network shares.
    }

    @Test("Moving a scan location elsewhere and leaving a link in its place doesn't change its models")
    func linkedLocations() async throws {
        // Without links in the path of the home folder, as on a real Mac.
        let sandbox = try SyntheticSandbox(in: PathHelpers.canonicalFolder(FileManager.default.temporaryDirectory))
        defer { sandbox.cleanup() }
        try sandbox.createHuggingFaceModel()
        try sandbox.createComfyUIFixtures()
        try sandbox.createOMLXAndMTPLXFixtures()
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        try sandbox.writeFile(".omlx/models/org/Llama/model.safetensors", data: weights)
        try sandbox.writeFile("ComfyUI-Installs/Main/models/vae/Folder/vae.safetensors", data: weights)
        try sandbox.writeFile("my-models/org/Mistral/mistral.gguf", data: weights)
        try sandbox.writeFile("my-models/single.gguf", data: weights)

        func scan() async -> [String: LocalModel] {
            let result = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
            return Dictionary(uniqueKeysWithValues: result.models.map { ($0.id, $0) })
        }
        let before = await scan()
        try #require(before.count == 9)

        for location in [
            ".cache/huggingface/hub", ".omlx/models", ".mtplx/models", "Documents/ComfyUI/models", "ComfyUI-Installs", "my-models",
        ] {
            try sandbox.moveAndLink(location)
        }
        let after = await scan()
        #expect(Set(after.keys) == Set(before.keys))
        for (id, model) in after {
            #expect(model.displayName == before[id]?.displayName)
            #expect(model.files.map(\.relativePath) == before[id]?.files.map(\.relativePath))
            #expect(model.symlinks == before[id]?.symlinks)
            #expect(model.totalBytes == before[id]?.totalBytes)
        }
    }

    @Test("A custom folder that is a link is scanned however its path is typed", arguments: ["~/link", "~/link/", "~/link//", "~/link/.", "~/link2"])
    func linkedCustomFolder(path: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("link/org/A/a.gguf", data: Data(repeating: 0x21, count: 8 * 1024))
        try sandbox.moveAndLink("link")
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("link2").path, withDestinationPath: "link"
        )

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: [path])
        #expect(scan.models.map(\.relativePath) == ["org/A"])
    }

    @Test("Moving folders or files inside a scan location and leaving links doesn't change their models (MM-58)")
    func linkedItemsInsideLocations() async throws {
        let sandbox = try SyntheticSandbox(in: PathHelpers.canonicalFolder(FileManager.default.temporaryDirectory))
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 16 * 1024)

        try sandbox.createHuggingFaceModel(org: "meta-llama", repo: "Llama-3.3-8B-Instruct")
        // Metadata-only HF stub behind a link (should still be listed when stubs are included).
        try sandbox.writeFile(".cache/huggingface/hub/models--mlx-community--Linked-Stub/refs/main", data: Data("rev1\n".utf8))
        try sandbox.writeFile(".cache/huggingface/hub/models--mlx-community--Linked-Stub/blobs/cfg", data: Data("{\"model_type\":\"qwen\"}".utf8))

        // ComfyUI: linked category with file + folder, linked single file in another category, linked model folder in another.
        try sandbox.writeFile("Documents/ComfyUI/models/checkpoints/flux.safetensors", data: weights)
        try sandbox.writeFile("Documents/ComfyUI/models/checkpoints/Florence2/model.safetensors", data: weights)
        try sandbox.writeFile("Documents/ComfyUI/models/loras/style.safetensors", data: weights)
        try sandbox.writeFile("Documents/ComfyUI/models/vae/LinkedVAE/vae.safetensors", data: weights)

        // Custom folder: linked model folder, linked org folder (with real model + linked model), linked single .gguf file.
        try sandbox.writeFile("my-models/LinkedModel/model.safetensors", data: weights)
        try sandbox.writeFile("my-models/org/RealInsideLinkedOrg/model.safetensors", data: weights)
        try sandbox.writeFile("my-models/org/LinkedInsideLinkedOrg/model.safetensors", data: weights)
        try sandbox.writeFile("my-models/single.gguf", data: weights)

        func scan() async -> [String: LocalModel] {
            let result = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
            return Dictionary(uniqueKeysWithValues: result.models.map { ($0.id, $0) })
        }
        let before = await scan()
        try #require(before.count == 10)

        // Move org first, then move a model inside the linked org elsewhere so we test a linked model inside a linked org.
        let movedOrg = try sandbox.moveAndLink("my-models/org")
        let nestedLink = movedOrg.appendingPathComponent("LinkedInsideLinkedOrg")
        let nestedTarget = sandbox.homeURL.appendingPathComponent("elsewhere2/LinkedInsideLinkedOrg")
        try FileManager.default.createDirectory(at: nestedTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: nestedLink, to: nestedTarget)
        try FileManager.default.createSymbolicLink(at: nestedLink, withDestinationURL: nestedTarget)
        for item in [
            ".cache/huggingface/hub/models--meta-llama--Llama-3.3-8B-Instruct",
            ".cache/huggingface/hub/models--mlx-community--Linked-Stub",
            "Documents/ComfyUI/models/checkpoints",
            "Documents/ComfyUI/models/loras/style.safetensors",
            "Documents/ComfyUI/models/vae/LinkedVAE",
            "my-models/LinkedModel",
            "my-models/single.gguf",
        ] {
            try sandbox.moveAndLink(item)
        }

        let after = await scan()
        #expect(Set(after.keys) == Set(before.keys))
        for (id, model) in after {
            let original = try #require(before[id])
            #expect(model.displayName == original.displayName)
            #expect(model.relativePath == original.relativePath)
            #expect(model.files.map(\.relativePath) == original.files.map(\.relativePath))
            #expect(model.symlinks == original.symlinks)
            #expect(model.totalBytes == original.totalBytes)
            #expect(model.allocatedBytes == original.allocatedBytes)
            #expect(model.isMetadataStub == original.isMetadataStub)
            #expect(model.totalBytes > 0)
        }
        #expect(after.values.first { $0.displayName == "mlx-community/Linked-Stub" }?.isMetadataStub == true)
        #expect(after.values.first { $0.displayName == "meta-llama/Llama-3.3-8B-Instruct" }?.isMetadataStub == false)
    }

    @Test("Relative links, broken links, and link loops inside a scan location are handled cleanly (MM-58)")
    func relativeBrokenAndLoopLinksInsideLocations() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x21, count: 8 * 1024)

        try sandbox.writeFile("targets/RelModel/model.safetensors", data: weights)
        try sandbox.writeFile("targets/rel-single.gguf", data: weights)
        try sandbox.writeFile("targets/checkpoints/rel.safetensors", data: weights)
        try sandbox.writeFile("my-models/org/Good/model.safetensors", data: weights)
        try fm.createDirectory(at: sandbox.homeURL.appendingPathComponent("Documents/ComfyUI/models"), withIntermediateDirectories: true)
        try fm.createDirectory(at: sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub"), withIntermediateDirectories: true)

        // Relative working links
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/RelModel").path,
            withDestinationPath: "../targets/RelModel"
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/rel-single.gguf").path,
            withDestinationPath: "../targets/rel-single.gguf"
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("Documents/ComfyUI/models/checkpoints").path,
            withDestinationPath: "../../../targets/checkpoints"
        )

        // Broken links (missing folder, missing file, and broken file inside an org folder)
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/BrokenFolder").path,
            withDestinationPath: "../targets/does-not-exist"
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/broken.gguf").path,
            withDestinationPath: "../targets/does-not-exist.gguf"
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/org/broken.gguf").path,
            withDestinationPath: "../../targets/does-not-exist.gguf"
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("Documents/ComfyUI/models/loras").path,
            withDestinationPath: "../../../targets/missing-loras"
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub/models--org--Broken").path,
            withDestinationPath: "../../../targets/missing-hf"
        )

        // Loops back to ancestor folders
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/loop-self").path,
            withDestinationPath: "."
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/org/loop-up").path,
            withDestinationPath: ".."
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("Documents/ComfyUI/models/loop").path,
            withDestinationPath: "."
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub/models--org--loop").path,
            withDestinationPath: "."
        )

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        #expect(Set(scan.models.map(\.relativePath)) == ["RelModel", "rel-single.gguf", "org/Good", "checkpoints/rel.safetensors"])
        for model in scan.models {
            #expect(model.totalBytes == Int64(weights.count))
        }
    }

    @Test("A linked single file accounts for hard links and overlapping locations (MM-58)")
    func linkedSingleFileHardLinksAndOverlap() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x33, count: 16 * 1024)
        let real = try sandbox.writeFile("elsewhere/model.gguf", data: weights)
        let extraHardLink = sandbox.homeURL.appendingPathComponent("elsewhere/hardlink.gguf")
        try FileManager.default.linkItem(at: real, to: extraHardLink)
        try FileManager.default.createDirectory(at: sandbox.homeURL.appendingPathComponent("custom-a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sandbox.homeURL.appendingPathComponent("custom-b"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: sandbox.homeURL.appendingPathComponent("custom-a/model.gguf"), withDestinationURL: real
        )
        try FileManager.default.createSymbolicLink(
            at: sandbox.homeURL.appendingPathComponent("custom-b/model.gguf"), withDestinationURL: real
        )

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/custom-a", "~/custom-b"])
        try #require(scan.models.count == 2)
        let allocated = PathHelpers.fileAttributes(at: real).allocated
        // Disk usage counts the target file once across both links.
        #expect(scan.totalLocalAllocatedBytes == allocated)
        // Because `extraHardLink` exists outside both locations, neither link alone (nor both) reclaims the space.
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: scan.models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch.reclaimableBytes == 0)
        #expect(batch.remainingSharedBytes == allocated)
    }

    @Test("walkDirectory lists files when given a symlinked folder directly (MM-58)")
    func walkDirectoryFollowsRootSymlink() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x44, count: 4096)
        try sandbox.writeFile("Model/weights.safetensors", data: weights)
        try sandbox.moveAndLink("Model")

        let walk = try PathHelpers.walkDirectory(rootURL: sandbox.homeURL.appendingPathComponent("Model"))
        #expect(walk.files.map(\.relativePath) == ["weights.safetensors"])
        #expect(walk.totalBytes == Int64(weights.count))
    }

    @Test("A model folder with a working symlinked config.json stays one model instead of splitting on a weights subfolder (MM-58)")
    func linkedConfigKeepsModelWhole() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let sharedConfig = try sandbox.writeFile("shared/config.json", data: Data("{\"model_type\":\"qwen\"}".utf8))
        try sandbox.writeFile("my-models/Qwen/weights/model.safetensors", data: Data(repeating: 0x11, count: 8 * 1024))
        try FileManager.default.createSymbolicLink(
            at: sandbox.homeURL.appendingPathComponent("my-models/Qwen/config.json"),
            withDestinationURL: sharedConfig
        )

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        #expect(scan.models.map(\.relativePath) == ["Qwen"])
        #expect(scan.models.first?.symlinks.map(\.linkPath) == ["config.json"])
    }

    @Test("A linked config.json alongside a linked weights subfolder falls back to listing the linked subfolder (MM-58)")
    func linkedConfigWithLinkedWeightsSubfolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let sharedConfig = try sandbox.writeFile("shared/config.json", data: Data("{\"model_type\":\"qwen\"}".utf8))
        let targetWeights = try sandbox.writeFile("data/qwen-weights/model.safetensors", data: Data(repeating: 0x22, count: 8 * 1024))
        let qwenDir = sandbox.homeURL.appendingPathComponent("my-models/Qwen")
        try FileManager.default.createDirectory(at: qwenDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: qwenDir.appendingPathComponent("config.json"), withDestinationURL: sharedConfig)
        try FileManager.default.createSymbolicLink(
            at: qwenDir.appendingPathComponent("weights"),
            withDestinationURL: targetWeights.deletingLastPathComponent()
        )

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        #expect(scan.models.map(\.relativePath) == ["Qwen/weights"])
        let model = try #require(scan.models.first)
        #expect(model.totalBytes == Int64(8 * 1024))
    }

    @Test("A stray scan of a link to a folder finds what is in the folder")
    func linkedStrayFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        try sandbox.writeFile("Scratch/org/A/model.safetensors", data: weights)
        try sandbox.writeFile("Scratch/org/A/config.json", data: Data("{}".utf8))
        try sandbox.writeFile("Scratch/org/single.gguf", data: weights)
        try sandbox.writeFile("Scratch/org/B.mlmodelc/weights/weight.bin", data: weights)

        let scanner = StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 1024)
        let folder = sandbox.homeURL.appendingPathComponent("Scratch").path
        let before = try await scanner.scan(directory: folder, env: sandbox.environment())
        try #require(Set(before.map(\.relativePath)) == ["org/A", "org/single.gguf", "org/B.mlmodelc"])

        try sandbox.moveAndLink("Scratch")
        let after = try await scanner.scan(directory: folder, env: sandbox.environment())
        #expect(Set(after.map(\.id)) == Set(before.map(\.id)))

        let target = sandbox.homeURL.appendingPathComponent("elsewhere/Scratch").resolvingSymlinksInPath().path
        let claimed = StrayModelScanner(claimedRoots: [target], minimumSingleFileBytes: 1024)
        #expect(try await claimed.scan(directory: folder, env: sandbox.environment()).isEmpty)
    }

    @Test(
        "A stray scan doesn't list a folder as one model if another location is inside it",
        arguments: ["A", "A/", "Link", "."], ["A/managed", "a/MANAGED", "A/.hidden/managed"]
    )
    func strayFolderAroundClaimedLocation(scanned: String, location: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let shard = try writeStrayFile("Scratch/A/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/A/model.safetensors.index.json", data: Data("{}".utf8))
        // Beside the other location's folder, with a name that starts the same.
        _ = try writeStrayFile("Scratch/A/managed-not/loose.gguf", in: sandbox)
        // Written with the case on disk, because `location` may be typed differently.
        let folder = location.contains(".hidden") ? "Scratch/A/.hidden/managed" : "Scratch/A/managed"
        let weights = try writeStrayFile(folder + "/B/weights.gguf", in: sandbox)
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("Scratch/Link").path, withDestinationPath: "A"
        )
        // Only volumes that ignore case have the folder by the other spelling.
        guard FileManager.default.fileExists(atPath: sandbox.homeURL.appendingPathComponent("Scratch/" + location).path) else { return }

        let scan = await ProviderRegistry().scanAll(
            env: sandbox.environment(), customFolders: ["~/Scratch/" + location], includeStrayScanIn: ["~/Scratch/" + scanned]
        )
        let custom = scan.models.filter { $0.providerId == .custom }
        #expect(custom.map(\.displayName) == ["B"])
        let strays = scan.models.filter { $0.providerId == .stray }
        #expect(Set(strays.map(\.displayName)) == [shard.lastPathComponent, "loose.gguf"])
        #expect(!strays.flatMap(\.files).contains { $0.relativePath.hasSuffix(weights.lastPathComponent) })
    }

    @Test(
        "A stray scan doesn't list a folder as one model if a link in it leads to another location",
        arguments: ["A/managed", "A/managed/.", "a/MANAGED", "A/parent/managed", "Chain", "Relative", "A/up/../managed"]
    )
    func strayFolderAroundLinkToClaimedLocation(location: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let shard = try writeStrayFile("Scratch/A/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/A/model.safetensors.index.json", data: Data("{}".utf8))
        _ = try writeStrayFile("Drive/managed/B/weights.gguf", in: sandbox)
        try sandbox.writeFile("Scratch/A/up/note.txt", data: Data("{}".utf8))
        // A model with a link that no location goes through is still one model.
        _ = try writeStrayFile("Scratch/Whole/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/Whole/model.safetensors.index.json", data: Data("{}".utf8))
        let drive = sandbox.homeURL.appendingPathComponent("Drive").path
        for (link, target) in [
            ("A/managed", drive + "/managed"), ("A/parent", "../../Drive"), ("Whole/managed", drive + "/managed"),
            ("Chain", sandbox.homeURL.path + "/Scratch/A/managed"), ("Relative", "A/parent/managed"),
        ] {
            try FileManager.default.createSymbolicLink(
                atPath: sandbox.homeURL.appendingPathComponent("Scratch/" + link).path, withDestinationPath: target
            )
        }
        // Only volumes that ignore case have the folder by the other spelling.
        guard FileManager.default.fileExists(atPath: sandbox.homeURL.appendingPathComponent("Scratch/" + location).path) else { return }

        let scan = await ProviderRegistry().scanAll(
            env: sandbox.environment(), customFolders: ["~/Scratch/" + location], includeStrayScanIn: ["~/Scratch"]
        )
        #expect(scan.models.filter { $0.providerId == .custom }.map(\.displayName) == ["B"])
        let strays = scan.models.filter { $0.providerId == .stray }
        #expect(Set(strays.map(\.displayName)) == [shard.lastPathComponent, "Whole"])
    }

    @Test(
        "A stray scan doesn't list a folder as one model if the way to another location enters it and leaves it with '..' (MM-66)",
        arguments: [
            "provider", "Absolute", "Chain", "Scratch/A/../managed", "Scratch/a/../managed", "Scratch/A/sub/../../managed",
            "ToSub/../../managed",
        ]
    )
    func strayFolderOnTheWayToClaimedLocation(location: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let shard = try writeStrayFile("Scratch/A/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/A/model.safetensors.index.json", data: Data("{}".utf8))
        try sandbox.writeFile("Scratch/A/sub/note.txt", data: Data("{}".utf8))
        _ = try writeStrayFile("Scratch/managed/B/weights.gguf", in: sandbox)
        // A model beside it that isn't on the way is still one model.
        _ = try writeStrayFile("Scratch/Whole/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/Whole/model.safetensors.index.json", data: Data("{}".utf8))
        for (link, target) in [
            ("provider", "Scratch/A/../managed"), ("Absolute", sandbox.homeURL.path + "/Scratch/A/../managed"),
            ("Chain", "provider"), ("ToSub", "Scratch/A/sub"),
        ] {
            try FileManager.default.createSymbolicLink(
                atPath: sandbox.homeURL.appendingPathComponent(link).path, withDestinationPath: target
            )
        }
        // As a string, because a URL may resolve the `..` by name.
        let path = sandbox.homeURL.path + "/" + location
        // Only volumes that ignore case have the folder by the other spelling.
        guard FileManager.default.fileExists(atPath: path) else { return }

        let scan = await ProviderRegistry().scanAll(
            env: sandbox.environment(), customFolders: ["~/" + location], includeStrayScanIn: ["~/Scratch"]
        )
        #expect(scan.models.filter { $0.providerId == .custom }.map(\.displayName) == ["B"])
        let strays = scan.models.filter { $0.providerId == .stray }
        #expect(Set(strays.map(\.displayName)) == [shard.lastPathComponent, "Whole"])

        for stray in strays { try FileManager.default.removeItem(atPath: stray.fullPath) }
        #expect(FileManager.default.fileExists(atPath: path + "/B/weights.gguf"))
    }

    @Test(
        "A stray scan doesn't list a folder as one model if a second path to a location needs it (MM-78)",
        arguments: [["Scratch/managed", "provider"], ["Scratch/managed", "Scratch/A/managed"], ["provider", "Scratch/managed"]],
        [ProviderID.custom, .ollama, .mtplx]
    )
    func strayFolderOnTheSecondWayToClaimedLocation(paths: [String], provider: ProviderID) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let shard = try writeStrayFile("Scratch/A/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/A/model.safetensors.index.json", data: Data("{}".utf8))
        _ = try writeStrayFile("Scratch/managed/B/weights.gguf", in: sandbox)
        // A model beside it that isn't on the way is still one model.
        _ = try writeStrayFile("Scratch/Whole/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/Whole/model.safetensors.index.json", data: Data("{}".utf8))

        let home = sandbox.homeURL.path
        func link(_ path: String, to target: String) throws {
            let url = sandbox.homeURL.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        }
        try link("provider", to: "Scratch/A/../managed")
        try link("Scratch/A/managed", to: "../managed")

        // Providers look at their environment variable first, and then at their default folder.
        var envVars: [String: String] = [:]
        var customFolders: [String] = []
        switch provider {
        case .ollama:
            envVars["OLLAMA_MODELS"] = "\(home)/\(paths[0])"
            try link(".ollama/models", to: "\(home)/\(paths[1])")
        case .mtplx:
            envVars["MTPLX_MODEL_DIR"] = "\(home)/\(paths[0])"
            try link(".mtplx/models", to: "\(home)/\(paths[1])")
        default:
            customFolders = paths.map { "~/" + $0 }
        }

        let scan = await ProviderRegistry().scanAll(
            env: sandbox.environment(extraEnv: envVars), customFolders: customFolders, includeStrayScanIn: ["~/Scratch"]
        )
        // The folder is still scanned only once.
        #expect(scan.roots.filter { $0.providerId == provider }.count == 1)
        if provider != .ollama {
            #expect(scan.models.filter { $0.providerId == provider }.map(\.displayName) == ["B"])
        }
        let strays = scan.models.filter { $0.providerId == .stray }
        #expect(Set(strays.map(\.displayName)) == [shard.lastPathComponent, "Whole"])

        for stray in strays { try FileManager.default.removeItem(atPath: stray.fullPath) }
        for path in paths {
            #expect(FileManager.default.fileExists(atPath: "\(home)/\(path)/B/weights.gguf"))
        }
    }

    @Test("A stray scan looks at both of two paths that are equal as strings but not as bytes")
    func claimedPathsEqualAsStrings() {
        let paths = ["/nowhere/caf\u{e9}", "/nowhere/cafe\u{301}"]
        #expect(StrayModelScanner(claimedRoots: paths).claimedRoots.map { Data($0.utf8) } == paths.map { Data($0.utf8) })
    }

    @Test("Folders whose names are equal as strings but not as bytes are told apart by what is on disk")
    func foldersEqualAsStrings() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let one = FileIdentity(try fileStatus(sandbox.homeURL.path, followLinks: false))
        let other = FileIdentity(try fileStatus(sandbox.binURL.path, followLinks: false))
        try #require(one != other)
        let folder = PathHelpers.components("/models/caf\u{e9}")
        let path = PathHelpers.components("/models/cafe\u{301}/managed")
        func isOnTheWay(_ identities: [Data: FileIdentity]) -> Bool {
            StrayModelScanner.isFolder(folder, onTheWayTo: path) { identities[Data($0.utf8)] }
        }
        let (name, otherName) = (Data("/models/caf\u{e9}".utf8), Data("/models/cafe\u{301}".utf8))
        // No volume that macOS can create holds both, but a network share can.
        #expect(!isOnTheWay([name: one, otherName: other]))
        #expect(isOnTheWay([name: one, otherName: one]))
        #expect(isOnTheWay([name: one]))
        #expect(isOnTheWay([:]))
        #expect(!StrayModelScanner.isFolder(path, onTheWayTo: folder) { _ in one })
    }

    @Test("Locations whose paths are equal as strings but not as bytes are one only if they are the same folder")
    func locationsEqualAsStrings() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let one = FileIdentity(try fileStatus(sandbox.homeURL.path, followLinks: false))
        let other = FileIdentity(try fileStatus(sandbox.binURL.path, followLinks: false))
        func folder(_ path: String, _ identity: FileIdentity?) -> LocationFolder {
            LocationFolder(canonicalPath: path) { _ in identity }
        }
        #expect(folder("/caf\u{e9}", one) != folder("/cafe\u{301}", other))
        #expect(folder("/caf\u{e9}", one) == folder("/cafe\u{301}", one))
        #expect(folder("/caf\u{e9}", nil) == folder("/cafe\u{301}", nil))
    }

    @Test("A custom folder that is given more than once, however its accent is encoded, is scanned once")
    func repeatedCustomFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("caf\u{e9}/B/weights.gguf", data: Data(count: 4096))
        let scan = await ProviderRegistry().scanAll(
            env: sandbox.environment(), customFolders: ["~/caf\u{e9}", "~/caf\u{e9}", "~/cafe\u{301}"]
        )
        #expect(scan.roots.count == 1)
        #expect(scan.models.map(\.displayName) == ["B"])
    }

    @Test("A location typed with an accent encoded in another way than on disk is still recognised", arguments: [
        ("caf\u{e9}", "cafe\u{301}"), ("cafe\u{301}", "caf\u{e9}"),
    ])
    func accentTypedInAnotherWay(onDisk: String, typed: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let shard = try writeStrayFile("Scratch/\(onDisk)/model-00001-of-00001.safetensors", in: sandbox)
        try sandbox.writeFile("Scratch/\(onDisk)/model.safetensors.index.json", data: Data("{}".utf8))
        _ = try writeStrayFile("Scratch/\(onDisk)/managed/B/weights.gguf", in: sandbox)

        let scan = await ProviderRegistry().scanAll(
            env: sandbox.environment(), customFolders: ["~/Scratch/\(typed)/managed"], includeStrayScanIn: ["~/Scratch"]
        )
        #expect(scan.models.filter { $0.providerId == .custom }.map(\.displayName) == ["B"])
        #expect(scan.models.filter { $0.providerId == .stray }.map(\.displayName) == [shard.lastPathComponent])
    }

    @Test("A location that was encoded without its other paths can still be decoded")
    func locationWithoutOtherPaths() throws {
        let json = #"{"providerId":"custom","path":"/a","canonicalPath":"/b","label":"L","source":"user","isCustom":true}"#
        let root = try JSONDecoder().decode(DiscoveredRoot.self, from: Data(json.utf8))
        #expect(root == DiscoveredRoot(providerId: .custom, path: "/a", canonicalPath: "/b", label: "L", source: "user", isCustom: true))

        let withOthers = DiscoveredRoot(providerId: .custom, path: "/a", canonicalPath: "/b", otherPaths: ["/c"], label: "L", source: "user")
        #expect(try JSONDecoder().decode(DiscoveredRoot.self, from: JSONEncoder().encode(withOthers)) == withOthers)
    }

    @Test("The links in a relative path are looked for from the working directory")
    func linksInRelativePath() {
        // `/tmp` is a link. Nothing is there by the other name.
        let path = "tmp/\(UUID().uuidString)"
        let folder = FileManager.default.currentDirectoryPath
        #expect(PathHelpers.foldersNeeded(toFollow: "/" + path) == ["/"])
        #expect(PathHelpers.foldersNeeded(toFollow: path) == PathHelpers.foldersNeeded(toFollow: folder + "/" + path))
    }

    @Test("Following a loop of links ends")
    func loopOfLinks() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let link = sandbox.homeURL.appendingPathComponent("loop").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "loop")
        #expect(PathHelpers.foldersNeeded(toFollow: link).count == 32)
    }

    @Test("A stray scan doesn't list a folder with a config file, or a Core ML model, as one model if another location is inside it")
    func otherStrayFoldersAroundClaimedLocations() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        for model in ["org/A", "org/C.mlmodelc", "org/Whole", "org/Whole.mlmodelc"] {
            try sandbox.writeFile("Scratch/\(model)/config.json", data: Data("{}".utf8))
            try sandbox.writeFile("Scratch/\(model)/weight.bin", data: weights)
        }
        var claimed: [String] = []
        for model in ["org/A", "org/C.mlmodelc"] {
            let file = try sandbox.writeFile("Scratch/\(model)/managed/B/weights.gguf", data: weights)
            claimed.append(file.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path)
        }

        let scanner = StrayModelScanner(claimedRoots: claimed, minimumSingleFileBytes: 1024)
        let strays = try await scanner.scan(
            directory: sandbox.homeURL.appendingPathComponent("Scratch").path, env: sandbox.environment()
        )
        #expect(Set(strays.map(\.relativePath)) == [
            "org/A/weight.bin", "org/C.mlmodelc/weight.bin", "org/Whole", "org/Whole.mlmodelc",
        ])
    }

    @Test(
        "A stray scan through a second mount of a share recognises locations that were added through the first (MM-86)",
        arguments: ["Pack/managed", "Pack/Link", "Pack/managed/../../Other"], [true, false]
    )
    func strayFolderAroundLocationOnSecondMount(location: String, mountsHaveSameSource: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        // Copies stand in for two mounts of one share.
        for mount in ["Primary", "Secondary"] {
            for model in ["Pack", "Whole"] {
                try sandbox.writeFile("\(mount)/\(model)/model.safetensors.index.json", data: Data("{}".utf8))
                try sandbox.writeFile("\(mount)/\(model)/model-00001-of-00001.safetensors", data: weights)
            }
            try sandbox.writeFile("\(mount)/Pack/managed/keep.txt", data: Data("x".utf8))
            try sandbox.writeFile("\(mount)/Other/B/weights.gguf", data: weights)
            try FileManager.default.createSymbolicLink(
                atPath: sandbox.homeURL.appendingPathComponent("\(mount)/Pack/Link").path, withDestinationPath: "../Other"
            )
            if location == "Pack/managed" {
                try sandbox.writeFile("\(mount)/Pack/managed/B/weights.gguf", data: weights)
            }
        }
        let home = PathHelpers.canonicalFolder(sandbox.homeURL).path
        let scanner = scannerOfMounts(
            ["Primary", "Secondary"], in: home, claimedRoots: [home + "/Primary/" + location], haveSameSource: mountsHaveSameSource
        )

        let strays = try await scanner.scan(directory: home + "/Secondary", env: sandbox.environment())
        #expect(Set(strays.map(\.relativePath)) == (location == "Pack/managed"
            ? ["Pack/model-00001-of-00001.safetensors", "Whole", "Other/B/weights.gguf"]
            : ["Pack/model-00001-of-00001.safetensors", "Whole"]))
        let pack = try await scanner.scan(directory: home + "/Secondary/Pack", env: sandbox.environment())
        #expect(pack.map(\.displayName) == ["model-00001-of-00001.safetensors"])
        let claimed = location == "Pack/managed" ? location : "Other"
        for inside in [claimed, claimed + "/B", claimed + "/B/weights.gguf"] {
            #expect(try await scanner.scan(directory: home + "/Secondary/" + inside, env: sandbox.environment()).isEmpty)
        }
    }

    /// A scanner that takes the folders `mounts` in `home`, which are copies of each other, for mounts of one share.
    private func scannerOfMounts(
        _ mounts: [String], in home: String, claimedRoots: [String], haveSameSource: Bool
    ) -> StrayModelScanner {
        StrayModelScanner(claimedRoots: claimedRoots, minimumSingleFileBytes: 1024, networkIdentities: { path in
            for mount in mounts where (path + "/").hasPrefix("\(home)/\(mount)/") {
                let original = "\(home)/\(mounts[0])" + path.dropFirst("\(home)/\(mount)".count)
                guard let info = try? fileStatus(original, followLinks: true) else { return [] }
                return NetworkFolderIdentity.identities(
                    path: path, mountPoint: "\(home)/\(mount)",
                    source: haveSameSource ? "//nas/share" : "//\(mount)/share", info: info
                )
            }
            return []
        }, networkMounts: {
            mounts.map { NetworkMount(path: "\(home)/\($0)", source: haveSameSource ? "//nas/share" : "//\($0)/share") }
        })
    }

    @Test("A stray location on a second mount of a share goes with the model", arguments: [true, false])
    func removedLocationOnSecondMount(mountsHaveSameSource: Bool) throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        for path in ["Primary/M", "Primary/Other", "Secondary/M", "Secondary/Other"] {
            try sandbox.writeFile("\(path)/weights.gguf", data: Data(count: 16))
        }
        let home = PathHelpers.canonicalFolder(sandbox.homeURL).path
        let scanner = scannerOfMounts(
            ["Primary", "Secondary"], in: home, claimedRoots: [home + "/Primary/M"], haveSameSource: mountsHaveSameSource
        )
        let locations = ["/Primary/M", "/Secondary/M", "/Secondary/M/weights.gguf", "/Secondary/Other", "/Secondary"].map { home + $0 }
        #expect(scanner.locationsInsideClaimedRoots(locations, env: sandbox.environment()) == Array(locations.prefix(3)))
    }

    @Test("A stray scan doesn't list a local folder as one model if a share with another location is mounted in it (MM-86)", arguments: [true, false])
    func strayFolderAroundSecondMount(mountsHaveSameSource: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        for folder in ["Local/Pack", "Local/Whole"] {
            try sandbox.writeFile("\(folder)/model.safetensors.index.json", data: Data("{}".utf8))
            try sandbox.writeFile("\(folder)/model-00001-of-00001.safetensors", data: weights)
        }
        for mount in ["Primary", "Local/Pack/share"] { try sandbox.writeFile("\(mount)/managed/B/weights.gguf", data: weights) }
        let home = PathHelpers.canonicalFolder(sandbox.homeURL).path
        let scanner = scannerOfMounts(
            ["Primary", "Local/Pack/share"], in: home, claimedRoots: [home + "/Primary/managed"], haveSameSource: mountsHaveSameSource
        )
        let strays = try await scanner.scan(directory: home + "/Local", env: sandbox.environment())
        #expect(Set(strays.map(\.relativePath)) == ["Pack/model-00001-of-00001.safetensors", "Whole"])
    }

    @Test(
        "A stray scan recognises a mount of a folder inside a location on a share (MM-86)",
        arguments: ["//nas/My%20share", "//10.0.0.2/My%20share"], [true, false]
    )
    func mountOfFolderInsideLocation(secondSource: String, hasDates: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        // `Inside` stands for a mount of `managed/My org`, and `Beside` for one of `managed-not/My org`.
        let mounts = ["Inside": "managed/My org", "Local/Pack/share": "managed/My org", "Beside": "managed-not/My org"]
        for folder in ["Primary/managed/My org", "Primary/managed-not/My org"] + mounts.keys {
            try sandbox.writeFile("\(folder)/B/weights.gguf", data: weights)
        }
        try sandbox.writeFile("Local/Pack/model.safetensors.index.json", data: Data("{}".utf8))
        try sandbox.writeFile("Local/Pack/model-00001-of-00001.safetensors", data: weights)
        let home = PathHelpers.canonicalFolder(sandbox.homeURL).path
        @Sendable func source(_ folder: String) -> String { secondSource + "/" + folder.replacingOccurrences(of: " ", with: "%20") }
        let scanner = StrayModelScanner(claimedRoots: [home + "/Primary/managed"], minimumSingleFileBytes: 1024, networkIdentities: { path in
            for (mount, folder) in [("Primary", "")] + mounts.map({ ($0.key, $0.value) })
            where (path + "/").hasPrefix("\(home)/\(mount)/") {
                let original = "\(home)/Primary/\(folder)" + path.dropFirst("\(home)/\(mount)".count)
                guard var info = try? fileStatus(original, followLinks: true) else { return [] }
                if !hasDates { info.st_birthtimespec.tv_sec = 0 }
                return NetworkFolderIdentity.identities(
                    path: path, mountPoint: "\(home)/\(mount)",
                    source: folder.isEmpty ? "//nas/My%20share" : source(folder), info: info
                )
            }
            return []
        }, networkMounts: {
            [NetworkMount(path: home + "/Primary", source: "//nas/My%20share")]
                + mounts.map { NetworkMount(path: "\(home)/\($0.key)", source: source($0.value)) }
        })

        func strays(in folder: String) async throws -> [String] {
            try await scanner.scan(directory: home + "/" + folder, env: sandbox.environment()).map(\.relativePath)
        }
        #expect(try await strays(in: "Beside") == ["B/weights.gguf"])
        // Without dates, only the source can tell.
        guard hasDates || secondSource.hasPrefix("//nas/") else { return }
        #expect(try await strays(in: "Inside").isEmpty)
        #expect(try await strays(in: "Inside/B").isEmpty)
        #expect(try await strays(in: "Local") == ["Pack/model-00001-of-00001.safetensors"])
    }

    @Test("A stray scan looks up the folders of locations on a share again each time (MM-86)")
    func replacedLocationOnSecondMount() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        for mount in ["Primary", "Secondary"] { try sandbox.writeFile("\(mount)/managed/B/weights.gguf", data: weights) }
        let home = PathHelpers.canonicalFolder(sandbox.homeURL).path
        let scanner = scannerOfMounts(
            ["Primary", "Secondary"], in: home, claimedRoots: [home + "/Primary/managed"], haveSameSource: false
        )
        try FileManager.default.moveItem(atPath: home + "/Primary/managed", toPath: home + "/Primary/old")
        try sandbox.writeFile("Primary/managed/B/weights.gguf", data: weights)
        #expect(try await scanner.scan(directory: home + "/Secondary", env: sandbox.environment()).isEmpty)
    }

    @Test("Folders on a share whose names are equal as strings but not as bytes are told apart (MM-86)")
    func networkFoldersWithEquivalentNames() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let names = ["caf\u{E9}", "cafe\u{301}"]
        let places = names.map {
            NetworkFolderIdentity.identities(path: "/Volumes/A/" + $0, mountPoint: "/Volumes/A", source: "//nas/s", info: stat())
        }
        #expect(places[0].isDisjoint(with: places[1]))

        // The disk may not be able to hold both names, so only the lookups are checked.
        let lookedUp = LookedUpPaths()
        let share = "/Volumes/missing-\(UUID().uuidString)"
        let scanner = StrayModelScanner(
            claimedRoots: names.map { "\(share)/\($0)/managed" }, minimumSingleFileBytes: 1024,
            networkIdentities: { lookedUp.add($0); return [] }, networkMounts: { [] }
        )
        _ = try await scanner.scan(directory: sandbox.homeURL.path, env: sandbox.environment())
        for name in names { #expect(lookedUp.paths.contains { Data($0.utf8).suffix(name.utf8.count) == Data(name.utf8) }) }
    }

    @Test("A relative location that is missing isn't taken for an absolute one (MM-86)")
    func missingRelativeLocation() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try writeStrayFile("Scratch/weights.gguf", in: sandbox)
        let folder = PathHelpers.canonicalFolder(file.deletingLastPathComponent()).path
        let strays = try await StrayModelScanner(claimedRoots: [String(folder.dropFirst())])
            .scan(directory: folder, env: sandbox.environment())
        #expect(strays.map(\.displayName) == ["weights.gguf"])
    }

    private final class LookedUpPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var found: [String] = []
        var paths: [String] { lock.withLock { found } }
        func add(_ path: String) { lock.withLock { found.append(path) } }
    }

    @Test("A folder on a share is recognised by its place or its number and date, and one on a local disk by neither (MM-86)")
    func networkFolderIdentities() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let folder = PathHelpers.canonicalFolder(sandbox.homeURL).path
        #expect(NetworkFolderIdentity.identities(ofFolderAt: folder).isEmpty)
        #expect(NetworkFolderIdentity.identities(ofFolderAt: folder + "/missing").isEmpty)

        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey]) ?? []
        let shares = volumes.filter { (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false }
        #expect(Set(NetworkFolderIdentity.mounts().map(\.path)) == Set(shares.map(\.path)))

        func identities(_ path: String, on mount: String, source: String, inode: ino_t, created: Int) -> Set<NetworkFolderIdentity> {
            var info = stat()
            info.st_ino = inode
            info.st_birthtimespec.tv_sec = created
            return NetworkFolderIdentity.identities(path: path, mountPoint: mount, source: source, info: info)
        }
        let first = identities("/Volumes/A/x", on: "/Volumes/A", source: "//nas/s", inode: 5, created: 100)
        #expect(!first.isDisjoint(with: identities("/Volumes/B/x", on: "/Volumes/B", source: "//nas/s", inode: 6, created: 0)))
        #expect(!first.isDisjoint(with: identities("/Volumes/B/y/x", on: "/Volumes/B", source: "//10.0.0.2/t", inode: 5, created: 100)))
        #expect(first.isDisjoint(with: identities("/Volumes/B/x", on: "/Volumes/B", source: "//other/s", inode: 5, created: 101)))
        // Without dates, equal numbers on different shares mean nothing.
        let undated = identities("/Volumes/A", on: "/Volumes/A", source: "nas:/a", inode: 2, created: 0)
        #expect(undated.isDisjoint(with: identities("/Volumes/B", on: "/Volumes/B", source: "nas:/b", inode: 2, created: 0)))
    }

    /// Writes a file that is large enough for the stray scan, but takes up little space.
    private func writeStrayFile(_ relativeToHome: String, in sandbox: SyntheticSandbox) throws -> URL {
        let url = try sandbox.writeFile(relativeToHome, data: Data(count: 4096))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()
        return url
    }

    @Test("Disk usage counts a stray model once if the folder it is in was scanned too")
    func strayModelScannedTwice() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try writeStrayFile("Downloads/model.gguf", in: sandbox)
        let shard = try writeStrayFile("Downloads/A/model-00001-of-00001.safetensors", in: sandbox)
        let index = try sandbox.writeFile("Downloads/A/model.safetensors.index.json", data: Data("{}".utf8))
        let bytes = [file, shard, index].reduce(0) { $0 + PathHelpers.fileAttributes(at: $1).allocated }

        let folders = [file, shard].map { $0.deletingLastPathComponent().path }
        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), includeStrayScanIn: folders + [file.path])
        try #require(scan.models.count == 4 && Set(scan.models.map(\.id)).count == 2)
        #expect(scan.localAllocatedBytes(for: .stray) == bytes)
        #expect(scan.totalLocalAllocatedBytes == bytes)
    }

    @Test("Two stray models whose paths differ only in where a colon is have different IDs, and disk usage counts both")
    func strayModelsDifferingInPlaceOfColon() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let files = [try writeStrayFile("A/B:C.gguf", in: sandbox), try writeStrayFile("A:B/C.gguf", in: sandbox)]
        let bytes = files.reduce(0) { $0 + PathHelpers.fileAttributes(at: $1).allocated }

        let folders = files.map { $0.deletingLastPathComponent().path }
        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), includeStrayScanIn: folders)
        try #require(scan.models.count == 2 && Set(scan.models.map(\.id)).count == 2)
        #expect(scan.localAllocatedBytes(for: .stray) == bytes)
        #expect(scan.totalLocalAllocatedBytes == bytes)
    }

    @Test("Disk usage counts the files of two Ollama models with the same ID")
    func ollamaModelsWithSameID() {
        let models = ["manifests", "manifests-v2"].map { folder in
            let path = "\(folder)/host/library/a/latest"
            let file = ModelFileRecord(relativePath: path, absolutePath: "/m/\(path)", sizeBytes: 4096, allocatedBytes: 4096)
            return LocalModel(
                providerId: .ollama, displayName: "a", rootPath: "/m", relativePath: path, fullPath: "/m/\(path)", totalBytes: 4096,
                allocatedBytes: 4096, fileCount: 1, files: [file]
            )
        }
        #expect(models[0].id == models[1].id)
        #expect(ScanResult(models: models, roots: [], installStatuses: [:], sharedBlobRefCounts: [:]).totalLocalAllocatedBytes == 8192)
    }
}
