import Foundation
import Testing
@testable import ModelVaultCore

/// Models that are selected together although removing one takes files of another with it (MM-68).
@Suite("Archiving Models That Overlap")
struct OverlappingSelectionTests {
    private static let weights = Data((0..<(96 * 1024)).map { UInt8($0 % 249) })
    private static let options = TransferOptions(
        nasSafetyBufferBytes: 1024 * 1024, localRestoreSafetyBufferBytes: 1024 * 1024
    )

    private struct Fixture {
        let sandbox: SyntheticSandbox
        let database: CatalogDatabase
        let engine: TransferEngine

        init() throws {
            sandbox = try SyntheticSandbox()
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: database)
        }

        func scan(_ customFolders: String...) async -> ScanResult {
            await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: customFolders)
        }

        /// Creates two Ollama models that share a file, and weights in `folder`, so that it's one model of `~/.ollama`.
        /// `linksManifests` stores the manifests in `blobs/` with links to them, as Ollama does in `manifests-v2`.
        func scanOllama(withWeightsIn folder: String, linksManifests: Bool = false) async throws -> (folder: LocalModel, tags: [LocalModel]) {
            _ = try sandbox.createOllamaSharedBlobFixtures()
            let root = sandbox.homeURL.appendingPathComponent(".ollama/models")
            for name in ["llama3", "llama3-coder"] where linksManifests {
                let manifest = root.appendingPathComponent("manifests/registry.ollama.ai/library/\(name)/8b")
                let blob = "blobs/sha256-\(SyntheticSandbox.sha256Hex(try Data(contentsOf: manifest)))"
                try FileManager.default.moveItem(at: manifest, to: root.appendingPathComponent(blob))
                try FileManager.default.createSymbolicLink(atPath: manifest.path, withDestinationPath: "../../../../\(blob)")
            }
            try sandbox.writeFile(".ollama/\(folder)/extra.gguf", data: weights)
            let models = await scan("~/.ollama").models
            let tags = models.filter { $0.providerId == .ollama }.sorted { $0.displayName < $1.displayName }
            try #require(models.count == 3 && tags.count == 2)
            try #require(tags.allSatisfy { $0.symlinks.count == (linksManifests ? 1 : 0) })
            return (try #require(models.first { $0.providerId == .custom && $0.displayName == folder }), tags)
        }

        func preview(_ models: [LocalModel], checkProcesses: Bool = false) async -> PreFlightReport {
            await engine.preflightArchive(models: models, options: options, checkProcesses: checkProcesses)
        }

        /// Archives `models` like the app does after `report`, and checks that this frees what the report says.
        func archive(_ models: [LocalModel], after report: PreFlightReport) async throws -> [ArchiveManifest] {
            var archives: [ArchiveManifest] = []
            for index in report.archiveOrder { archives.append(try await engine.archive(model: models[index], options: options)) }
            let audits = try await database.fetchAuditLog().prefix(archives.count)
            #expect(audits.allSatisfy { $0.action == "archive" && $0.status == "completed" })
            #expect(audits.reduce(0) { $0 + $1.bytesReclaimed } == report.reclaimableLocalBytes)
            return archives
        }
    }

    @Test("Ollama models are archived as part of a selected folder that has all their files, whatever is selected first",
          arguments: [[2, 0], [0, 2], [2, 0, 1], [0, 1, 2]], [false, true])
    func ollamaModelsInSelectedFolder(selection: [Int], linksManifests: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (folder, tags) = try await fixture.scanOllama(withWeightsIn: "models", linksManifests: linksManifests)
        let models = selection.map { (tags + [folder])[$0] }

        let report = await fixture.preview(models)
        let alone = await fixture.preview([folder])
        #expect(!report.hasBlockingIssues && report.archiveOrder.map { models[$0].id } == [folder.id])
        #expect(report.modelNames == models.map(\.displayName))
        #expect(report.leavesOutOverlappingModels && !alone.leavesOutOverlappingModels)
        #expect(report.totalTransferBytes == folder.totalBytes)
        #expect(report.reclaimableLocalBytes == alone.reclaimableLocalBytes && report.sharedLocalBytesRetained == 0)
        #expect(report.dryRunOperations.map(\.verb) == alone.dryRunOperations.map(\.verb))
        #expect(alone.warnings.isEmpty && report.warnings.count == 1)
        let warning = try #require(report.warnings.first)
        let names = models.filter { $0.providerId == .ollama }.map(\.displayName)
        #expect(warning.severity == .warning)
        #expect(warning.title == "\(names.count == 1 ? names[0] : "2 selected models") will be archived as part of models")
        #expect(warning.detail.contains(names.joined(separator: ", ")) && warning.detail.contains(".ollama/models)"))

        // The folder's archive brings back every Ollama model in it.
        let archive = try #require(try await fixture.archive(models, after: report).first)
        #expect(await fixture.scan("~/.ollama").models.isEmpty)
        _ = try await fixture.engine.restore(manifest: archive, options: Self.options)
        let restored = await fixture.scan("~/.ollama").models
        #expect(Set(restored.map(\.id)) == Set((tags + [folder]).map(\.id)))
        #expect(restored.allSatisfy { !$0.hasIncompleteFiles })
    }

    @Test("Models that overlap can all be archived if their local copies are kept", arguments: ["models", "models/blobs"])
    func keepingLocalCopies(folderName: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (folder, tags) = try await fixture.scanOllama(withWeightsIn: folderName)
        var options = Self.options
        options.keepLocalCopyOnArchive = true

        let models = [folder] + tags
        let report = await fixture.engine.preflightArchive(models: models, options: options, checkProcesses: false)
        #expect(report.archiveOrder == [0, 1, 2] && report.warnings.isEmpty && !report.leavesOutOverlappingModels)
        for model in models { _ = try await fixture.engine.archive(model: model, options: options) }
        #expect(try VaultStore(rootURL: fixture.sandbox.vaultURL).loadAllManifests().count == 3)
    }

    @Test("A folder with only some files of a selected Ollama model isn't archived with it, but can be after another scan",
          arguments: [[2, 0], [0, 2], [2, 0, 1], [0, 1, 2]], [false, true])
    func ollamaModelsPartlyInSelectedFolder(selection: [Int], linksManifests: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        // The manifests aren't in this folder, so its archive wouldn't bring back the Ollama models.
        let (folder, tags) = try await fixture.scanOllama(withWeightsIn: "models/blobs", linksManifests: linksManifests)
        let models = selection.map { (tags + [folder])[$0] }
        let selectedTags = models.filter { $0.providerId == .ollama }

        let report = await fixture.preview(models)
        let withoutFolder = await fixture.preview(selectedTags)
        #expect(!report.hasBlockingIssues && report.archiveOrder.map { models[$0].id } == selectedTags.map(\.id))
        #expect(report.totalTransferBytes == withoutFolder.totalTransferBytes)
        #expect(report.reclaimableLocalBytes == withoutFolder.reclaimableLocalBytes)
        #expect(report.sharedLocalBytesRetained == withoutFolder.sharedLocalBytesRetained)
        #expect(report.blockingWarnings.map(\.title) == ["models/blobs can't be archived together with \(selectedTags[0].displayName)"])

        _ = try await fixture.archive(models, after: report)
        let rescanned = try #require(await fixture.scan("~/.ollama").models.first { $0.id == folder.id })
        let next = await fixture.preview([rescanned])
        #expect(next.archiveOrder == [0] && next.warnings.isEmpty)
        _ = try await fixture.archive([rescanned], after: next)
        #expect(!FileManager.default.fileExists(atPath: folder.fullPath))
    }

    @Test("Ollama models that share files don't count as overlapping")
    func ollamaModelsOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (_, tags) = try await fixture.scanOllama(withWeightsIn: "models")
        let report = await fixture.preview(tags)
        #expect(report.archiveOrder == [0, 1] && report.warnings.isEmpty)
        #expect(try await fixture.archive(tags, after: report).count == 2)
    }

    @Test("A missing file of an Ollama model is reported even if the model is archived as part of a folder")
    func incompletePart() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (_, before) = try await fixture.scanOllama(withWeightsIn: "models")
        let blob = try #require(before[0].files.first { file in
            before[0].isInSharedStore(file) && !before[1].files.contains { $0.absolutePath == file.absolutePath }
        }?.absolutePath)
        try FileManager.default.removeItem(atPath: blob)

        let models = await fixture.scan("~/.ollama").models
        let folder = try #require(models.first { $0.providerId == .custom })
        let tag = try #require(models.first { $0.id == before[0].id })
        try #require(tag.hasIncompleteFiles && !folder.hasIncompleteFiles)
        let report = await fixture.preview([folder, tag])
        #expect(report.archiveOrder == [0])
        #expect(report.warnings.map(\.title).contains("Incomplete files detected in \(tag.displayName)"))
    }

    @Test("The check for open files includes models that are archived as part of another")
    func openFilesOfPart() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (folder, tags) = try await fixture.scanOllama(withWeightsIn: "models")
        let holder = try ProcessGuardTests.OpenFileHolder(URL(fileURLWithPath: tags[0].fullPath))
        defer { holder.stop() }

        let titles = await fixture.preview([folder, tags[0]], checkProcesses: true).warnings.map(\.title)
        #expect(titles.contains("Open file handles detected on \(tags[0].displayName)"))
    }

    @Test("A Hugging Face repo stored elsewhere overlaps with a folder that has a link that leads from the hub to it", arguments: [
        (".cache/huggingface/hub", "weights/m"), (".cache/huggingface/hub", ".cache/huggingface/hub/stored/m"), ("links/a", "weights/m"),
    ], [false, true])
    func linkedHuggingFaceRepo(paths: (folder: String, target: String), isFolderFirst: Bool) async throws {
        let (folderPath, target) = paths
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let home = fixture.sandbox.homeURL
        try fixture.sandbox.writeFile("\(target)/snapshots/r/a.gguf", data: Self.weights)
        try fixture.sandbox.writeFile(".cache/huggingface/hub/version.txt", data: Data("1".utf8))
        try fixture.sandbox.writeFile("\(folderPath)/extra.gguf", data: Self.weights + Data([1]))
        var links = [home.appendingPathComponent(".cache/huggingface/hub/models--org--m")]
        if folderPath == "links/a" { links.append(home.appendingPathComponent("links/a/current")) }
        for (link, next) in zip(links, links.dropFirst() + [home.appendingPathComponent(target)]) {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: next)
        }
        let location = folderPath == "links/a" ? "~/links" : "~/.cache/huggingface"
        let scanned = await fixture.scan(location).models
        let repo = try #require(scanned.first { $0.providerId == .huggingFace })
        let folder = try #require(scanned.first { $0.providerId == .custom })
        try #require(scanned.count == 2 && repo.fullPath.hasSuffix(target))
        let models = isFolderFirst ? [folder, repo] : [repo, folder]

        let report = await fixture.preview(models)
        let isPart = target.hasPrefix(folderPath)
        #expect(report.archiveOrder.map { models[$0].id } == [isPart ? folder.id : repo.id])
        #expect(report.warnings.map(\.title) == [
            isPart ? "org/m will be archived as part of hub" : "\(folder.displayName) can't be archived together with org/m",
        ])
        _ = try await fixture.archive(models, after: report)
        #expect(!FileManager.default.fileExists(atPath: repo.fullPath))

        // The folder still has the link, which now leads nowhere.
        let left = await fixture.scan(location).models
        #expect(left.map(\.id) == (isPart ? [] : [folder.id]))
        for folder in left { _ = try await fixture.archive([folder], after: await fixture.preview([folder])) }
        #expect(await fixture.scan(location).models.isEmpty)
    }

    @Test("A Hugging Face repo is part of the folder it's stored in, even if the hub's link to it is elsewhere")
    func storedHuggingFaceRepoInFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let home = fixture.sandbox.homeURL
        try fixture.sandbox.writeFile("weights/store/m/snapshots/r/a.gguf", data: Self.weights)
        try fixture.sandbox.writeFile("weights/store/extra.gguf", data: Self.weights + Data([1]))
        try fixture.sandbox.writeFile(".cache/huggingface/hub/version.txt", data: Data("1".utf8))
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(".cache/huggingface/hub/models--org--m"),
            withDestinationURL: home.appendingPathComponent("weights/store/m")
        )
        let models = await fixture.scan("~/weights").models
        try #require(Set(models.map(\.displayName)) == ["org/m", "store"])
        let report = await fixture.preview(models)
        #expect(report.archiveOrder.map { models[$0].displayName } == ["store"])
        #expect(report.warnings.map(\.title) == ["org/m will be archived as part of store"])
    }

    @Test("A model in two custom folders is archived once, and one inside another as part of that", arguments: [
        "~/my-models/A\nB", "~/link/A\nB", "~/MY-MODELS/a\nb",
    ])
    func nestedCustomFolders(inner: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let home = fixture.sandbox.homeURL
        try fixture.sandbox.writeFile("my-models/A\nB/a.gguf", data: Self.weights)
        try fixture.sandbox.writeFile("my-models/A\nB/sub/b.gguf", data: Self.weights + Data([1]))
        try fixture.sandbox.writeFile("my-models/C/c.gguf", data: Self.weights + Data([2]))
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("link"), withDestinationURL: home.appendingPathComponent("my-models")
        )
        // A volume that tells upper and lower case apart has no folder with the last path.
        guard FileManager.default.fileExists(atPath: fixture.sandbox.environment().expand(inner)) else { return }

        let models = await fixture.scan("~/my-models", inner).models
        try #require(Set(models.map(\.displayName)) == ["A\nB", "C", "a.gguf", "sub"])
        let report = await fixture.preview(models)
        #expect(Set(report.archiveOrder.map { models[$0].displayName }) == ["A\nB", "C"])
        #expect(report.warnings.map(\.title) == ["2 selected models will be archived as part of A\\nB"])
        #expect(report.warnings.allSatisfy { !$0.detail.contains("\n") })
        _ = try await fixture.archive(models, after: report)
        #expect(await fixture.scan("~/my-models").models.isEmpty)

        let twice = [models, models].map { $0.filter { $0.displayName == "sub" }[0] }
        #expect(await fixture.preview(twice).archiveOrder == [0])
    }

    // MARK: - Which models are left out

    /// A model with `files` below `folder`, which need not exist.
    private func model(_ folder: String, _ files: String..., links: [String] = [], provider: ProviderID = .custom) -> LocalModel {
        let records = files.map { ModelFileRecord(relativePath: $0, absolutePath: "\(folder)/\($0)", sizeBytes: 1) }
        return LocalModel(
            providerId: provider, displayName: folder, rootPath: "/nowhere", relativePath: folder, fullPath: folder,
            totalBytes: 0, allocatedBytes: 0, fileCount: files.count, files: records,
            symlinks: links.map { SymlinkRecord(linkPath: $0, target: "/elsewhere") }
        )
    }

    /// An Ollama model in `/nowhere/ollama`, whose blob is at `blobPath`, as if `blobs` were a link. `links` are other
    /// manifests of it.
    private func ollamaModel(_ name: String, blobPath: String, links: [String] = []) -> LocalModel {
        let manifest = "/nowhere/ollama/manifests/\(name)"
        return LocalModel(
            providerId: .ollama, displayName: name, rootPath: "/nowhere/ollama", relativePath: "manifests/\(name)",
            fullPath: manifest, totalBytes: 0, allocatedBytes: 0, fileCount: 2, files: [
                ModelFileRecord(relativePath: "manifests/\(name)", absolutePath: manifest, sizeBytes: 1),
                ModelFileRecord(relativePath: "blobs/x", absolutePath: blobPath, sizeBytes: 1),
            ], symlinks: links.map { SymlinkRecord(linkPath: $0, target: "../blobs/x") }
        )
    }

    @Test("Of models with the same files, the one of the more specific provider is archived, or else the first")
    func sameFiles() {
        let (custom, other) = (model("/nowhere/a", "x"), model("/nowhere/a", "x", provider: .omlx))
        for (models, archived) in [([custom, custom], 0), ([custom, other], 1), ([other, custom], 0), ([custom, other, custom], 1)] {
            let overlaps = OverlappingModels(among: models)
            #expect(overlaps.separate == [archived])
            #expect(overlaps.parts == [archived: models.indices.filter { $0 != archived }])
            #expect(overlaps.conflicts.isEmpty)
        }
    }

    @Test("A model inside a folder that is itself inside another goes with the outermost one")
    func threeLevels() {
        let models = [model("/nowhere/a/b/c", "x"), model("/nowhere/a", "b/c/x", "b/y", "z"), model("/nowhere/a/b", "c/x", "y")]
        let overlaps = OverlappingModels(among: models)
        #expect(overlaps.separate == [1] && overlaps.parts == [1: [0, 2]] && overlaps.conflicts.isEmpty)
    }

    @Test("A model is archived by itself if the folder around it is left out because of another model")
    func partOfFolderThatIsLeftOut() {
        let models = [model("/nowhere/a", "b/x", "y"), model("/nowhere/a/b", "x"), ollamaModel("m", blobPath: "/nowhere/a/y")]
        let overlaps = OverlappingModels(among: models)
        #expect(overlaps.separate == [1, 2] && overlaps.parts.isEmpty)
        #expect(overlaps.conflicts.map(\.model) == [0] && overlaps.conflicts.map(\.other) == [2])
    }

    @Test("Models with other files don't overlap, even if one folder's path starts with the other's")
    func noOverlap() {
        let models = [
            model("/nowhere/a", "x"), model("/nowhere/a b", "x"), model("/nowhere/a\u{301}", "x"),
            ollamaModel("m", blobPath: "/nowhere/blobs/x"), ollamaModel("n", blobPath: "/nowhere/blobs/x"),
        ]
        let overlaps = OverlappingModels(among: models)
        #expect(overlaps.separate == Array(models.indices) && overlaps.parts.isEmpty && overlaps.conflicts.isEmpty)
    }

    @Test("A folder that doesn't list the files of a model inside it isn't archived with that model")
    func unlistedModelInFolder() {
        // Such as a file that was added between the scans of the two locations.
        let overlaps = OverlappingModels(among: [model("/nowhere/a", "x"), model("/nowhere/a/b", "y")])
        #expect(overlaps.separate.count == 1 && overlaps.parts.isEmpty && overlaps.conflicts.count == 1)
    }

    @Test("A model's links are part of the folder around it only if a scan of that folder lists them", arguments: [true, false])
    func modelWithOnlyLinks(isListed: Bool) {
        // A scan leaves out what is in a package, such as `Tool.app`.
        let folder = model("/nowhere/a", "x", links: isListed ? ["b/link"] : [])
        let overlaps = OverlappingModels(among: [model("/nowhere/a/b", links: ["link"]), folder])
        #expect(overlaps.parts == (isListed ? [1: [0]] : [:]))
        #expect(overlaps.separate.count == 1 && overlaps.conflicts.count == (isListed ? 0 : 1))
    }

    @Test("An Ollama model overlaps with a folder that has only one of its links, or its file by a name in other case")
    func ollamaModelWithOneItemInFolder() {
        let other = "/nowhere/blobs/x"
        for (tag, folder) in [
            (ollamaModel("m", blobPath: other, links: ["manifests-v2/m"]), model("/nowhere/ollama/manifests-v2", "extra", links: ["m"])),
            (ollamaModel("m", blobPath: "/nowhere/a/SHA"), model("/nowhere/a", "extra", "sha")),
        ] {
            for models in [[tag, folder], [folder, tag]] {
                let overlaps = OverlappingModels(among: models)
                #expect(overlaps.separate.map { models[$0].id } == [tag.id])
                #expect(overlaps.parts.isEmpty && overlaps.conflicts.count == 1)
            }
        }
    }

    @Test("Two Ollama folders whose models have a manifest file in common overlap")
    func sharedManifest() {
        // As if `manifests-v2` in both were a link to the same folder.
        let models = ["a", "b"].map { root in
            LocalModel(
                providerId: .ollama, displayName: root, rootPath: "/nowhere/\(root)", relativePath: "manifests/m",
                fullPath: "/nowhere/\(root)/manifests/m", totalBytes: 0, allocatedBytes: 0, fileCount: 2, files: [
                    ModelFileRecord(relativePath: "manifests/m", absolutePath: "/nowhere/\(root)/manifests/m", sizeBytes: 1),
                    ModelFileRecord(relativePath: "manifests-v2/m", absolutePath: "/nowhere/v2/m", sizeBytes: 1),
                ]
            )
        }
        let overlaps = OverlappingModels(among: models)
        #expect(overlaps.separate == [0] && overlaps.conflicts.map(\.model) == [1] && overlaps.parts.isEmpty)
    }

    @Test("A Hugging Face repo overlaps with the folder that has its stored files, even if the hub's store is a link to it")
    func linkedHuggingFaceStore() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let hash = String(repeating: "c3", count: 32)
        try sandbox.writeFile("weights/store/c3/\(hash)", data: Self.weights)
        try sandbox.writeFile("hub/models--org--A/refs/main", data: Data("r".utf8))
        let home = PathHelpers.canonicalFolder(sandbox.homeURL).path
        try FileManager.default.createSymbolicLink(atPath: "\(home)/hub/blobs", withDestinationPath: "\(home)/weights/store")

        let repo = LocalModel(
            providerId: .huggingFace, displayName: "org/A", rootPath: "\(home)/hub", relativePath: "models--org--A",
            fullPath: "\(home)/hub/models--org--A", totalBytes: 0, allocatedBytes: 0, fileCount: 2, files: [
                ModelFileRecord(relativePath: "blobs/etag", absolutePath: "\(home)/hub/blobs/c3/\(hash)", sizeBytes: 1),
                ModelFileRecord(relativePath: "refs/main", absolutePath: "\(home)/hub/models--org--A/refs/main", sizeBytes: 1),
            ]
        )
        let overlaps = OverlappingModels(among: [model("\(home)/weights/store", "c3/\(hash)", "extra.gguf"), repo])
        #expect(overlaps.separate == [1] && overlaps.conflicts.map(\.model) == [0] && overlaps.parts.isEmpty)
    }

    @Test("A folder that is also a Hugging Face repo goes with the repo, whose archive holds the files that its links lead to")
    func huggingFaceRepoAsFolder() {
        let hub = "/nowhere/hub"
        let hash = String(repeating: "c3", count: 32)
        let repo = LocalModel(
            providerId: .huggingFace, displayName: "org/A", rootPath: hub, relativePath: "models--org--A",
            fullPath: "\(hub)/models--org--A", totalBytes: 0, allocatedBytes: 0, fileCount: 2, files: [
                ModelFileRecord(relativePath: "blobs/etag", absolutePath: "\(hub)/blobs/c3/\(hash)", sizeBytes: 1),
                ModelFileRecord(relativePath: "snapshots/r/a.gguf", absolutePath: "\(hub)/models--org--A/snapshots/r/a.gguf", sizeBytes: 1),
            ]
        )
        let folder = model("\(hub)/models--org--A", "snapshots/r/a.gguf", links: ["blobs/etag"])
        let overlaps = OverlappingModels(among: [folder, repo])
        #expect(overlaps.separate == [1] && overlaps.parts == [1: [0]] && overlaps.conflicts.isEmpty)
    }
}
