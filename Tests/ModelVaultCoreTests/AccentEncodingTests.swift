import Foundation
import Testing
@testable import ModelVaultCore

/// A network share can hold two items whose names differ only in how an accent is encoded, but no volume that macOS can create
/// holds both for a letter like `é`. Most of these tests stand in for a share with `place`, or with models that are marked as
/// being on one. The others use a letter that is newer than HFS+, which takes its two encodings for two names.
@Suite("Models whose paths differ only in how an accent is encoded")
struct AccentEncodingTests {
    private static let composed = "caf\u{e9}"
    private static let decomposed = "cafe\u{301}"

    private func model(_ name: String, in root: String = "/share", ignoresAccentEncoding: Bool = false) -> LocalModel {
        var model = LocalModel(
            providerId: .stray, displayName: name, rootPath: root, relativePath: name, fullPath: "\(root)/\(name)",
            totalBytes: 1, allocatedBytes: 1, fileCount: 1,
            files: [ModelFileRecord(relativePath: "a.gguf", absolutePath: "\(root)/\(name)/a.gguf", sizeBytes: 1)]
        )
        model.ignoresAccentEncoding = ignoresAccentEncoding
        return model
    }

    private func archive(_ name: String, id: String, archivedAt: Double = 0, in root: String = "/share") -> ArchiveManifest {
        ArchiveManifest(
            archiveId: id, providerId: .stray, displayName: name, metadata: ModelMetadata(), originalRoot: root,
            originalRelativePath: name, archiveFolderRelativePath: "archives/stray/\(id)",
            archivedAt: Date(timeIntervalSince1970: archivedAt), totalBytes: 1, files: []
        )
    }

    /// Each entry as the path of its model and the ID of its archive.
    private func listed(_ entries: [CatalogEntry]) -> Set<[Data?]> {
        #expect(Set(entries.map(\.id)).count == entries.count)
        return Set(entries.map { [$0.local.map { Data($0.fullPath.utf8) }, $0.archive.map { Data($0.archiveId.utf8) }] })
    }

    private func row(_ name: String?, _ archiveId: String?) -> [Data?] {
        [name.map { Data("/share/\($0)".utf8) }, archiveId.map { Data($0.utf8) }]
    }

    /// Two different items on the Mac's own volume, for `place`.
    private func twoPlaces() throws -> (PlaceIdentity, PlaceIdentity) {
        let one = try PlaceIdentity("/usr/bin"), other = try PlaceIdentity("/usr/lib")
        try #require(one != other)
        return (one, other)
    }

    @Test("Both models are listed, each with its own archive")
    func bothListed() {
        let models = [model(Self.composed), model(Self.decomposed)]
        #expect(models[0].id == models[1].id)
        #expect(listed(CatalogEntry.entries(models: models, archives: [])) == [row(Self.composed, nil), row(Self.decomposed, nil)])

        let archives = [archive(Self.composed, id: "C"), archive(Self.decomposed, id: "D", archivedAt: 1)]
        let entries = CatalogEntry.entries(models: models, archives: archives)
        #expect(listed(entries) == [row(Self.composed, "C"), row(Self.decomposed, "D")])
        let transferring = CatalogEntry.entries(models: models, archives: archives, transferring: [entries[0].id])
        #expect(transferring.map(\.isTransferring) == [true, false])
    }

    @Test("A model isn't listed with the archive of the other one")
    func archiveOfOtherModel() {
        for (name, other) in [(Self.composed, Self.decomposed), (Self.decomposed, Self.composed)] {
            let entries = CatalogEntry.entries(models: [model(name)], archives: [archive(other, id: "other")])
            #expect(listed(entries) == [row(name, nil), row(nil, "other")])
        }
    }

    @Test("Both archives are listed if neither model is on the Mac")
    func onlyArchives() {
        let archives = [
            archive(Self.composed, id: "C"), archive(Self.decomposed, id: "old"), archive(Self.decomposed, id: "new", archivedAt: 1),
        ]
        for archives in [archives, archives.reversed()] {
            #expect(listed(CatalogEntry.entries(models: [], archives: archives)) == [row(nil, "C"), row(nil, "new")])
        }
    }

    @Test("On a volume that ignores how accents are encoded, a model is listed with an archive that encodes them in another way")
    func volumeIgnoresEncoding() {
        let models = [model(Self.decomposed, ignoresAccentEncoding: true)]
        let archives = [archive(Self.composed, id: "C", archivedAt: 1)]
        #expect(listed(CatalogEntry.entries(models: models, archives: archives)) == [row(Self.decomposed, "C")])
        // Its own archive comes first, and the other one can still be found.
        let both = archives + [archive(Self.decomposed, id: "D")]
        #expect(listed(CatalogEntry.entries(models: models, archives: both)) == [row(Self.decomposed, "D"), row(nil, "C")])
    }

    @Test("An archive isn't listed with a model whose name only has another letter that looks the same")
    func otherLetter() {
        let models = [model("\(Self.decomposed)/K", ignoresAccentEncoding: true)]
        for folder in [Self.composed, Self.decomposed] {
            let kelvin = archive("\(folder)/\u{212a}", id: "kelvin")
            #expect(kelvin.modelKey == models[0].id)
            #expect(listed(CatalogEntry.entries(models: models, archives: [kelvin])) == [row("\(Self.decomposed)/K", nil), row(nil, "kelvin")])
        }
        #expect(listed(CatalogEntry.entries(models: models, archives: [archive("\(Self.composed)/K", id: "C")])) == [row("\(Self.decomposed)/K", "C")])
    }

    @Test("An archive isn't listed with a model if its path encodes accents in a way that wasn't looked for on disk")
    func mixedEncoding() {
        let models = [model("\(Self.decomposed)/\(Self.decomposed)", ignoresAccentEncoding: true)]
        let mixed = archive("\(Self.composed)/\(Self.decomposed)", id: "mixed")
        let composed = archive("\(Self.composed)/\(Self.composed)", id: "C")
        #expect(listed(CatalogEntry.entries(models: models, archives: [mixed])) == [row(models[0].displayName, nil), row(nil, "mixed")])
        #expect(listed(CatalogEntry.entries(models: models, archives: [mixed, composed])) == [row(models[0].displayName, "C"), row(nil, "mixed")])
    }

    @Test("Hard links to one file in two folders are two places")
    func hardLinksInTwoFolders() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let file = try sandbox.writeFile("A/a.gguf", data: Data(count: 10))
        let other = try sandbox.writeFile("B/b", data: Data()).deletingLastPathComponent().appendingPathComponent("a.gguf")
        try FileManager.default.linkItem(at: file, to: other)
        #expect(PathHelpers.place(ofItemAt: file.path) != PathHelpers.place(ofItemAt: other.path))
        let item = try #require(URL(string: "file:///share/caf%C3%A9/a.gguf"))
        let path = PathHelpers.relativePath(ofListed: item, under: URL(fileURLWithPath: "/share", isDirectory: true)) {
            PathHelpers.place(ofItemAt: $0.utf8.elementsEqual(item.path.utf8) ? file.path : other.path)
        }
        #expect(path.utf8.elementsEqual("\(Self.composed)/a.gguf".utf8))
    }

    @Test("Two archives that would be restored to the same place can't be restored together")
    func restoredToSamePlace() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = TransferOptions(restoreHomeDirectory: sandbox.homeURL.path)
        let archives = [Self.composed, Self.decomposed, "other"].map { archive($0, id: $0, in: "~/models") }
        func blocking(_ archives: [ArchiveManifest]) async -> [String] {
            await engine.preflightRestore(manifests: archives, options: options).blockingWarnings.map(\.title)
        }
        func title(_ name: String) -> String { "Another selected archive would be restored to the same place as \(name)" }
        #expect(await blocking(archives) == [title(Self.decomposed)])
        for archive in archives.prefix(2) { #expect(await blocking([archive, archives[2]]).isEmpty) }

        // `FileManager` keeps the sign for kelvin, but to the Mac's own disk it is a K.
        #expect(await blocking(["K", "\u{212a}"].map { archive($0, id: $0, in: "~/models") }) == [title("\u{212a}")])
        let volume = try sandbox.homeURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let blockedByCase = volume.volumeSupportsCaseSensitiveNames == true ? [] : [title("model")]
        for folder in ["~/models", "~/new/folder"] { // Also if the folder isn't there yet.
            #expect(await blocking(["Model", "model"].map { archive($0, id: $0, in: folder) }) == blockedByCase)
        }
    }

    @Test("Two Ollama archives can't be restored together if their folders are the same one and so are their manifests")
    func restoredToSameOllamaFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        try sandbox.writeFile(".ollama/models/blobs/sha256-1", data: Data())
        try sandbox.moveAndLink(".ollama/models")
        func blocking(_ roots: [String], _ names: [String], folder: String = "manifests/registry.ollama.ai") async -> [String] {
            let archives = zip(roots, names).map { root, name in
                ArchiveManifest(
                    archiveId: root, providerId: .ollama, displayName: root, metadata: ModelMetadata(), originalRoot: root,
                    originalRelativePath: "\(root == roots[0] ? "manifests/registry.ollama.ai" : folder)/library/\(name)/latest",
                    archiveFolderRelativePath: "archives/ollama/x", archivedAt: Date(), totalBytes: 0, files: []
                )
            }
            let options = TransferOptions(restoreHomeDirectory: sandbox.homeURL.path)
            return await engine.preflightRestore(manifests: archives, options: options).blockingWarnings.map(\.title)
        }
        let roots = ["~/.ollama/models", "~/elsewhere/.ollama/models"]
        // To Ollama, a model with its manifest in one of the other places is the same one.
        for folder in ["manifests/registry.ollama.ai", "manifests/ollama.com", "manifests-v2/ollama.com"] {
            #expect(await blocking(roots, ["a", "a"], folder: folder)
                == ["Another selected archive would be restored to the same place as \(roots[1])"])
        }
        #expect(await blocking(roots, ["a", "b"]).isEmpty)
        #expect(await blocking([roots[0], "~/other"], ["a", "a"]).isEmpty)

        // Two folders can also share only the one with the manifests.
        try sandbox.writeFile("first/manifests/ollama.com/library/b/latest", data: Data())
        try FileManager.default.createDirectory(at: sandbox.homeURL.appendingPathComponent("second"), withIntermediateDirectories: true)
        try #require(symlink("../first/manifests", sandbox.homeURL.path + "/second/manifests") == 0)
        #expect(await blocking(["~/first", "~/second"], ["a", "a"], folder: "manifests/ollama.com")
            == ["Another selected archive would be restored to the same place as ~/second"])
    }

    @Test("An archive isn't restored through a link if macOS would open something else than where that leads")
    func restoredThroughLink() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        // Without links in it, because `place` gets the paths that links lead to.
        let home = PathHelpers.canonicalFolder(sandbox.homeURL)
        // Not with `FileManager`, which would put the accent after the letter.
        for folder in ["/\(Self.composed)", "/\(Self.composed)/M", "/\(Self.composed)/\(Self.composed)", "/plain"] {
            try #require(mkdir(home.path + folder, 0o755) == 0)
        }
        for (link, target) in [
            ("link", Self.composed), ("plain/M", "../\(Self.composed)/M"), ("plain/gone", "../\(Self.composed)/gone"),
            ("plain/name", "../\(Self.composed)"), ("good", "plain"),
        ] { try #require(symlink(target, home.path + "/" + link) == 0) }

        func isBlocked(_ path: String, place: (String) -> PlaceIdentity?) -> Bool {
            switch TransferEngine.resolveRestoreDestination(for: home.appendingPathComponent(path), isSingleFile: false, place: place) {
            case .resolved: false
            case .unusableLink, .nonDirectoryParent: true
            }
        }
        let (one, other) = try twoPlaces()
        for path in ["link/M", "plain/M", "plain/gone", "plain/name"] {
            #expect(isBlocked(path) { $0.utf8.elementsEqual(PathHelpers.pathOpenedByFileManager($0).utf8) ? one : other }, "\(path)")
            #expect(!isBlocked(path, place: PathHelpers.place(ofItemAt:)), "\(path)") // The Mac's own disk.
        }
        #expect(!isBlocked("good/M") { _ in nil })
    }

    @Test("A model that was found by two scans is listed once")
    func foundTwice() {
        #expect(listed(CatalogEntry.entries(models: [model("a"), model("a")], archives: [])) == [row("a", nil)])
    }

    @Test("Whether a volume ignores how accents are encoded is told by what is on disk")
    func accentEncodingOnDisk() throws {
        let (one, other) = try twoPlaces()
        func ignores(_ path: String, _ items: [Data: PlaceIdentity]) -> Bool {
            PathHelpers.ignoresAccentEncoding(at: path) { items[Data($0.utf8)] }
        }
        let (composed, decomposed) = (Data(Self.composed.utf8), Data(Self.decomposed.utf8))
        for path in [Self.composed, Self.decomposed] {
            #expect(ignores(path, [composed: one, decomposed: one]))
            #expect(!ignores(path, [composed: one, decomposed: other]))
            #expect(!ignores(path, [Data(path.utf8): one]))
            #expect(!ignores(path, [:]))
        }
        #expect(!ignores("K.gguf", [Data("K.gguf".utf8): one]))
    }

    @Test("Two models that are hard links in one folder each keep their own archive")
    func hardLinksInOneFolder() throws {
        let (one, _) = try twoPlaces()
        func scanned(_ names: [String]) -> [LocalModel] {
            // In a custom folder, IDs keep the name as on disk.
            var models = names.map { model($0) }
            ProviderRegistry.findWhatIgnoresAccentEncoding(in: &models) { _ in one }
            return models
        }
        #expect(scanned([Self.decomposed, "other"]).map(\.ignoresAccentEncoding) == [true, false])
        // Listed twice, as by a scan of the folder and of one inside it.
        #expect(scanned([Self.decomposed, Self.decomposed]).map(\.ignoresAccentEncoding) == [true, true])
        let models = scanned([Self.decomposed, Self.composed])
        #expect(models.map(\.ignoresAccentEncoding) == [false, false])
        let archives = [archive(Self.composed, id: "C")]
        #expect(models[0].archives(in: ArchiveManifest.byKey(archives)).isEmpty)
        #expect(listed(CatalogEntry.entries(models: models, archives: archives)) == [row(Self.decomposed, nil), row(Self.composed, "C")])
    }

    @Test("A model that macOS can't open by its name is recognised, also if only one of its files has such a name")
    func notOpened() throws {
        let (one, other) = try twoPlaces()
        func path(of model: LocalModel, _ items: [String: PlaceIdentity]) -> String? {
            let items = Dictionary(items.map { (Data($0.key.utf8), $0.value) }) { first, _ in first }
            return TransferEngine.pathNotOpened(of: model) { items[Data($0.utf8)] }
        }
        let (composed, decomposed) = (model(Self.composed), model(Self.decomposed))
        #expect(path(of: composed, [composed.fullPath: one]) == composed.fullPath)
        #expect(TransferEngine.pathNotOpened(of: composed) { $0.utf8.elementsEqual(composed.fullPath.utf8) ? one : other } == composed.fullPath)
        #expect(path(of: decomposed, [decomposed.fullPath: one]) == nil)
        #expect(TransferEngine.pathNotOpened(of: composed) { _ in one } == nil)
        // If it is gone since the scan, the other one is what would be removed.
        #expect(path(of: composed, [decomposed.fullPath: one]) == composed.fullPath)
        #expect(path(of: composed, [:]) == nil)
        // If nothing is at either path, the folders above tell.
        let inFolder = model(Self.composed + "/M")
        #expect(path(of: inFolder, [composed.fullPath: one]) == inFolder.fullPath)
        for (otherPlace, notOpened) in [(other, inFolder.fullPath), (one, nil)] {
            #expect(TransferEngine.pathNotOpened(of: inFolder) {
                $0.utf8.elementsEqual(composed.fullPath.utf8) ? one : $0.utf8.elementsEqual(decomposed.fullPath.utf8) ? otherPlace : nil
            } == notOpened)
        }
        #expect(path(of: inFolder, ["/share": one]) == nil)

        let folder = LocalModel(
            providerId: .stray, displayName: "M", rootPath: "/share", relativePath: "M", fullPath: "/share/M",
            totalBytes: 1, allocatedBytes: 1, fileCount: 1,
            files: [ModelFileRecord(relativePath: "x", absolutePath: "/share/M/\(Self.composed).gguf", sizeBytes: 1)]
        )
        #expect(path(of: folder, ["/share/M": one, "/share/M/\(Self.composed).gguf": other]) == "/share/M/\(Self.composed).gguf")
    }

    @Test("A model isn't archived if macOS can't open one of its links by its name, or if two of its names look the same")
    func linkNotOpened() throws {
        let (one, other) = try twoPlaces()
        let (composed, decomposed) = ("sub/\(Self.composed)", "sub/\(Self.decomposed)")
        func model(links: [String], files: [String] = ["a.gguf"], provider: ProviderID = .stray) -> LocalModel {
            LocalModel(
                providerId: provider, displayName: "M", rootPath: "/share", relativePath: "M", fullPath: "/share/M",
                totalBytes: 1, allocatedBytes: 1, fileCount: files.count,
                files: files.map { ModelFileRecord(relativePath: $0, absolutePath: "/share/M/\($0)", sizeBytes: 1) },
                symlinks: links.map { SymlinkRecord(linkPath: $0, target: "a.gguf") }
            )
        }
        func path(of model: LocalModel, in walk: ModelFolderWalk? = nil, twin: PlaceIdentity?) -> Data? {
            TransferEngine.pathNotOpened(of: model, in: walk) { $0.unicodeScalars.contains("\u{e9}") ? one : twin }.map { Data($0.utf8) }
        }
        let onDisk = Data("/share/M/\(composed)".utf8)
        for twin in [other, nil] {
            #expect(path(of: model(links: [composed]), twin: twin) == onDisk)
            #expect(path(of: model(links: [decomposed, composed]), twin: twin) == onDisk)
            #expect(path(of: model(links: [decomposed]), twin: twin) == nil)
            // The manifests of an Ollama model are relative to its location.
            #expect(path(of: model(links: [composed], provider: .ollama), twin: twin) == Data("/share/\(composed)".utf8))
        }
        #expect(path(of: model(links: [composed]), twin: one) == nil) // As on a Mac's own disks.

        // Two hard links in one folder look like one item with both names.
        #expect(path(of: model(links: [composed, decomposed]), twin: one) == Data("/share/M/\(decomposed)".utf8))
        #expect(path(of: model(links: [], files: [composed, decomposed]), twin: one) == Data("/share/M/\(decomposed)".utf8))
        #expect(path(of: model(links: [composed], files: [decomposed]), twin: one) == onDisk)

        // What is there now counts, not what the scan found.
        let links = model(links: [decomposed, composed]).symlinks
        let walk: ModelFolderWalk = ([], links, 0, 0, nil, nil, false, [:])
        #expect(path(of: model(links: [decomposed]), in: walk, twin: other) == onDisk)
        #expect(path(of: model(links: [composed]), in: ([], [], 0, 0, nil, nil, false, [:]), twin: other) == nil)
    }

    @Test("Files and links in a model are recorded by their names on disk if the usual encoding leads to something else")
    func filesAndLinksInModel() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let folder = sandbox.homeURL.path + "/models/M"
        try sandbox.writeFile("models/M/config.json", data: Data("{}".utf8))
        // Not with `FileManager`, which would put the accent after the letter.
        try #require(mkdir("\(folder)/\(Self.composed)", 0o755) == 0)
        for name in [".gguf", "/b.gguf"] {
            let file = open("\(folder)/\(Self.composed)\(name)", O_CREAT | O_WRONLY, 0o644)
            try #require(file >= 0 && write(file, "weights", 7) == 7 && close(file) == 0)
        }
        let links = ["link-\(Self.composed)": Self.composed, "\(Self.composed)/link": "\(Self.decomposed)/", "plain": "/gone"]
        for (link, target) in links { try #require(symlink(target, "\(folder)/\(link)") == 0) }

        let (one, other) = try twoPlaces()
        for (tellsApart, name) in [(true, Self.composed), (false, Self.decomposed)] {
            let place: @Sendable (String) -> PlaceIdentity? = { tellsApart && $0.unicodeScalars.contains("\u{e9}") ? one : other }
            let env = sandbox.environment()
            let custom = CustomFolderProvider(folders: ["~/models"], place: place)
            let root = try #require(await custom.discoverRoots(env: env).first)
            let stray = StrayModelScanner(
                claimedRoots: [], minimumSingleFileBytes: 1, networkIdentities: { _ in [] }, networkMounts: { [] }, place: place
            )
            for models in [
                try await custom.scan(root: root, env: env, installStatus: .unknown),
                try await stray.scan(directory: sandbox.homeURL.path + "/models", env: env),
            ] {
                let model = try #require(models.first)
                #expect(models.count == 1)
                #expect(Set(model.files.map { Data($0.relativePath.utf8) })
                    == Set(["config.json", "\(name).gguf", "\(name)/b.gguf"].map { Data($0.utf8) }))
                // Targets are always as on disk.
                #expect(Set(model.symlinks.map { [Data($0.linkPath.utf8), Data($0.target.utf8)] }) == Set([
                    ["link-\(name)", Self.composed], ["\(name)/link", "\(Self.decomposed)/"], ["plain", "/gone"],
                ].map { $0.map { Data($0.utf8) } }))
            }
        }
        #expect(PathHelpers.linkTarget(at: "\(folder)/config.json") == nil)
        #expect(PathHelpers.linkTarget(at: "\(folder)/missing") == nil)
    }

    @Test("The same blob in two Ollama locations is counted for each, unless another model might need it")
    func blobsOfBothLocations() {
        let models = [Self.composed, Self.decomposed].map { name in
            let root = "/share/\(name)", manifest = "manifests/registry.ollama.ai/library/m/latest"
            return LocalModel(
                providerId: .ollama, displayName: "m", rootPath: root, relativePath: manifest, fullPath: "\(root)/\(manifest)",
                totalBytes: 8192, allocatedBytes: 8192, fileCount: 1,
                files: [ModelFileRecord(relativePath: "blobs/b", absolutePath: "\(root)/blobs/b", sizeBytes: 8192)]
            )
        }
        // The two paths are equal as strings, so they have one count.
        for (count, expected) in [(nil, (16384, 0)), (1, (16384, 0)), (2, (0, 16384))] as [(Int?, (Int64, Int64))] {
            let counts = count.map { ["/share/\(Self.composed)/blobs/b": $0] } ?? [:]
            #expect(ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: counts) == expected)
        }
        #expect(ScanResult(models: models, roots: [], installStatuses: [:], sharedBlobRefCounts: [:]).totalLocalAllocatedBytes == 16384)
    }

    @Test("The preview knows who uses the blobs of both Ollama locations if they lead to the same folders")
    func previewOfBothLocations() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        _ = try sandbox.createOllamaSharedBlobFixtures()
        let locations = [Self.composed, Self.decomposed].map { sandbox.homeURL.path + "/" + $0 }
        try #require(mkdir(locations[0], 0o755) == 0) // Not with `FileManager`, which would put the accent after the letter.
        for name in ["manifests", "blobs"] {
            try #require(symlink("../.ollama/models/\(name)", "\(locations[0])/\(name)") == 0)
        }
        var models: [LocalModel] = []
        for (location, name) in zip(locations, ["llama3:8b", "llama3-coder:8b"]) {
            let scan = await ProviderRegistry(providers: [OllamaProvider()])
                .scanAll(env: sandbox.environment(extraEnv: ["OLLAMA_MODELS": location]))
            models.append(try #require(scan.models.first { $0.displayName == name && $0.rootPath.utf8.elementsEqual(location.utf8) }))
        }
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let report = await engine.preflightArchive(
            models: models, options: TransferOptions(nasSafetyBufferBytes: 1024 * 1024), checkProcesses: false
        )
        // Nothing else uses their files. They share the weights, so those count once.
        let sizes = Dictionary(models.flatMap(\.files).map { ($0.relativePath, $0.allocatedBytes) }) { size, _ in size }
        #expect(sizes.count == 5)
        #expect(report.reclaimableLocalBytes == sizes.values.reduce(0, +))
    }

    @Test("A model in plain folders is also recognised if the link that cleanup finds it by has such a name")
    func notOpenedByCleanup() throws {
        let (one, other) = try twoPlaces()
        func model(_ providerId: ProviderID, root: String, _ path: String, files: [String], hubPath: String? = nil) -> LocalModel {
            LocalModel(
                providerId: providerId, displayName: "M", rootPath: root, relativePath: path, fullPath: "/plain/\(path)",
                totalBytes: 1, allocatedBytes: 1, fileCount: 1,
                files: files.map { ModelFileRecord(relativePath: $0, absolutePath: "/plain/\($0)", sizeBytes: 1) },
                huggingFaceHubPath: hubPath
            )
        }
        let manifest = "manifests/registry.ollama.ai/library/m/latest"
        for (name, isOpened) in [(Self.composed, false), (Self.decomposed, true)] {
            let share = "/share/\(name)"
            let cases = [
                (model(.ollama, root: share, manifest, files: [manifest, "blobs/b"]), "\(share)/\(manifest)"),
                (model(.huggingFace, root: "/link", "models--o--m", files: ["blobs/b"], hubPath: share), "\(share)/models--o--m"),
                (model(.comfyUI, root: share, "llm/m", files: ["a.gguf"]), nil) // Cleanup doesn't use its location.
            ]
            for (model, path) in cases {
                let found = TransferEngine.pathNotOpened(of: model) { $0.unicodeScalars.contains("\u{e9}") ? one : other }
                #expect(found.map { Data($0.utf8) } == (isOpened ? nil : path.map { Data($0.utf8) }), "\(model.providerId)")
                #expect(TransferEngine.pathNotOpened(of: model) { _ in one } == nil) // Both lead to the same item.
            }
        }
    }

    @Test("A stray model's ID has its path as on disk only if the usual encoding leads to something else")
    func strayPath() throws {
        let (one, other) = try twoPlaces()
        let root = URL(fileURLWithPath: "/share", isDirectory: true)
        // Like a URL from listing the folder, this keeps the name as it is.
        let item = try #require(URL(string: "file:///share/caf%C3%A9/a.gguf"))
        try #require(item.path.utf8.elementsEqual("/share/\(Self.composed)/a.gguf".utf8))
        func path(_ place: (String) -> PlaceIdentity?) -> Data {
            Data(PathHelpers.relativePath(ofListed: item, under: root, place: place).utf8)
        }
        let (composed, decomposed) = (Data("\(Self.composed)/a.gguf".utf8), Data("\(Self.decomposed)/a.gguf".utf8))
        #expect(path { $0.utf8.elementsEqual(item.path.utf8) ? one : other } == composed)
        #expect(path { $0.utf8.elementsEqual(item.path.utf8) ? one : nil } == composed)
        #expect(path { _ in one } == decomposed)
        #expect(path { _ in nil } == decomposed)
    }

    @Test("A stray scan keeps the path it is given if the usual encoding leads to something else, and only then")
    func strayLocation() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        // Not with `FileManager`, which would put the accent after the letter.
        let folder = sandbox.homeURL.path + "/" + Self.composed
        try #require(mkdir(folder, 0o755) == 0)
        try sandbox.writeFile("\(Self.composed)/sub/a.gguf", data: Data(count: 10))
        let link = sandbox.homeURL.path + "/link"
        try #require(symlink(folder, link) == 0)

        let (one, other) = try twoPlaces()
        func scan(_ location: String, tellsApart: Bool) async throws -> [LocalModel] {
            try await StrayModelScanner(
                claimedRoots: [], minimumSingleFileBytes: 1, networkIdentities: { _ in [] }, networkMounts: { [] },
                place: { tellsApart && $0.unicodeScalars.contains("\u{e9}") ? one : other }
            ).scan(directory: location, env: sandbox.environment())
        }
        for location in [folder, "\(folder)/sub", "\(folder)/sub/a.gguf", link] {
            let model = try #require(await scan(location, tellsApart: true).first)
            for path in [model.fullPath, try #require(model.files.first?.absolutePath)] {
                #expect(Data(path.utf8).suffix(17) == Data("/\(Self.composed)/sub/a.gguf".utf8), "\(location)")
            }
        }
        // As in the IDs of archives.
        for location in [folder, "\(folder)/sub", "\(folder)/sub/a.gguf"] {
            let model = try #require(await scan(location, tellsApart: false).first)
            #expect(model.rootPath.utf8.elementsEqual(URL(fileURLWithPath: model.rootPath).path.utf8), "\(location)")
        }
    }

    @Test("A scan of a custom folder keeps its path, and those that links lead to, if the usual encoding leads to something else")
    func customFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        // Not with `FileManager`, which would put the accent after the letter.
        let folder = sandbox.homeURL.path + "/" + Self.composed
        try #require(mkdir(folder, 0o755) == 0)
        try sandbox.writeFile("\(Self.composed)/model/a.gguf", data: Data(count: 10))
        try sandbox.writeFile("\(Self.composed)/b.gguf", data: Data(count: 10))
        try sandbox.writeFile("links/keep.txt", data: Data())
        let links = sandbox.homeURL.path + "/links"
        for (link, target) in [("folder", folder), ("model", "\(folder)/model"), ("b.gguf", "\(folder)/b.gguf")] {
            try #require(symlink(target, "\(links)/\(link)") == 0)
        }

        let (one, other) = try twoPlaces()
        func scan(_ location: String, tellsApart: Bool) async throws -> (root: DiscoveredRoot, models: [LocalModel]) {
            let provider = CustomFolderProvider(folders: [location]) {
                tellsApart && $0.unicodeScalars.contains("\u{e9}") ? one : other
            }
            let env = sandbox.environment()
            #expect(provider.missingFolders(env: env).isEmpty)
            let root = try #require(await provider.discoverRoots(env: env).first)
            return (root, try await provider.scan(root: root, env: env, installStatus: .unknown))
        }
        func isInFolder(_ path: String, encodedAs name: String) -> Bool {
            Data(path.utf8).range(of: Data("/\(name)/".utf8)) != nil
        }
        for (tellsApart, name) in [(true, Self.composed), (false, Self.decomposed)] {
            for location in [folder, "\(folder)/", "\(links)/folder", links] {
                let (root, models) = try await scan(location, tellsApart: tellsApart)
                #expect(root.path.utf8.elementsEqual(location.utf8))
                if location != links { #expect(isInFolder(root.canonicalPath + "/", encodedAs: name), "\(location)") }
                // `links` also has the folder itself as a model.
                #expect(models.count == (location == links ? 3 : 2), "\(location)")
                for model in models {
                    #expect(model.rootPath.utf8.elementsEqual(location.utf8))
                    // On a Mac's own disk, what is found by listing a folder is spelled as on disk, and only links are not.
                    if tellsApart || location == links { #expect(isInFolder(model.fullPath + "/", encodedAs: name), "\(location)") }
                    let file = try #require(model.files.first?.absolutePath)
                    if tellsApart { #expect(isInFolder(file, encodedAs: name), "\(location)") }
                }
            }
        }
    }

    @Test("A scan of a Hugging Face, Ollama or ComfyUI location keeps its path if the usual encoding leads to something else")
    func appLocations() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let home = sandbox.homeURL.path
        // Not with `FileManager`, which would put the accent after the letter.
        let (folder, link) = ("\(home)/\(Self.composed)", "\(home)/link")
        try #require(mkdir(folder, 0o755) == 0 && symlink(folder, link) == 0)
        try sandbox.createHuggingFaceModel()
        _ = try sandbox.createOllamaSharedBlobFixtures()
        try sandbox.writeFile("models/checkpoints/a.safetensors", data: Data(count: 10))
        try sandbox.writeFile("models/llm/b/b.gguf", data: Data(count: 10))
        for (source, name) in [(".cache/huggingface/hub", "hub"), (".ollama/models", "ollama"), ("models", "models")] {
            try #require(rename("\(home)/\(source)", "\(folder)/\(name)") == 0)
        }

        let (one, other) = try twoPlaces()
        for (tellsApart, name) in [(true, Self.composed), (false, Self.decomposed)] {
            func isInFolder(_ path: String) -> Bool { Data(path.utf8).range(of: Data("/\(name)/".utf8)) != nil }
            let place: @Sendable (String) -> PlaceIdentity? = {
                tellsApart && $0.unicodeScalars.contains("\u{e9}") ? one : other
            }
            for location in [folder, link] {
                let config = "Library/Application Support/ComfyUI/extra_models_config.yaml"
                try sandbox.writeFile(config, data: Data("base_path: \(location)\n".utf8))
                let env = sandbox.environment(extraEnv: ["HF_HOME": location, "OLLAMA_MODELS": location + "/ollama"])
                let providers: [(provider: any ModelProvider, models: Int)] = [
                    (HuggingFaceProvider(place: place), 1), (OllamaProvider(place: place), 2), (ComfyUIProvider(place: place), 2)
                ]
                for (provider, count) in providers {
                    let comment = Comment(rawValue: "\(provider.displayName), \(location), \(tellsApart)")
                    let root = try #require(await provider.discoverRoots(env: env).first, comment)
                    let models = try await provider.scan(root: root, env: env, installStatus: .unknown)
                    #expect(models.count == count, comment)
                    // IDs have to stay as they were on a Mac's own disks. Ollama's location is used as it is given.
                    if location == folder, tellsApart || provider.id != .ollama { #expect(isInFolder(root.path), comment) }
                    for model in models {
                        #expect(model.rootPath.utf8.elementsEqual(root.path.utf8), comment)
                        #expect(model.symlinks.count == (provider.id == .huggingFace ? 2 : 0), comment)
                        #expect(!model.hasIncompleteFiles && !model.isMetadataStub && !model.files.isEmpty, comment)
                        #expect(isInFolder(root.canonicalPath), comment)
                        // On a Mac's own disk, what is found by listing a folder is spelled as on disk, and only links are not.
                        if tellsApart { #expect(([model.fullPath] + model.files.compactMap(\.absolutePath)).allSatisfy(isInFolder), comment) }
                    }
                }
            }
        }
    }

    @Test("A path isn't shortened to ~ if it is in another folder than the home folder, whose path only encodes an accent in another way")
    func otherHome() throws {
        let (one, other) = try twoPlaces()
        let (composed, decomposed) = ("/share/\(Self.composed)", "/share/\(Self.decomposed)")
        for (home, sibling) in [(composed, decomposed), (decomposed, composed)] {
            func shortened(_ path: String, _ siblingPlace: PlaceIdentity?, homePlace: PlaceIdentity? = one) -> Data {
                Data(PathHelpers.abbreviateHome(path, home: home) { $0.utf8.elementsEqual(home.utf8) ? homePlace : siblingPlace }.utf8)
            }
            for rest in ["", "/models", "/models/\(Self.composed)"] {
                for siblingPlace in [other, nil, one] { #expect(shortened(home + rest, siblingPlace) == Data("~\(rest)".utf8)) }
                for siblingPlace in [other, nil] { #expect(shortened(sibling + rest, siblingPlace) == Data((sibling + rest).utf8)) }
                #expect(shortened(sibling + rest, one) == Data("~\(rest)".utf8)) // As on a Mac's own disks.
                // As on a share that was just disconnected.
                #expect(shortened(home + rest, nil, homePlace: nil) == Data("~\(rest)".utf8))
                #expect(shortened(sibling + rest, nil, homePlace: nil) == Data((sibling + rest).utf8))
            }
            #expect(shortened(sibling + "s/models", one) == Data((sibling + "s/models").utf8))
        }
    }

    @Test("On a Mac's own disk, a path in the home folder is shortened to ~ however its accents are encoded")
    func homeOnOwnDisk() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let homes = [Self.composed, Self.decomposed].map { sandbox.homeURL.path + "/" + $0 }
        try #require(mkdir(homes[0], 0o755) == 0)
        for home in homes {
            for path in homes { #expect(PathHelpers.abbreviateHome(path + "/models", home: home) == "~/models") }
        }
    }

    @Test("A list of paths can have two that differ only in how an accent is encoded")
    func listOfPaths() {
        let (composed, decomposed) = ("/share/\(Self.composed)", "/share/\(Self.decomposed)")
        var paths: [String] = []
        #expect([composed, decomposed, composed, decomposed].map { paths.addPath($0) } == [true, true, false, false])
        #expect(paths.map { Data($0.utf8) } == [composed, decomposed].map { Data($0.utf8) })
        paths.removePaths([composed, "/share/other"])
        #expect(paths.map { Data($0.utf8) } == [Data(decomposed.utf8)])
    }

    @Test("Two paths that differ only in how an accent is encoded are both scanned, unless they lead to the same item")
    func repeatedLocations() async throws {
        let (composed, decomposed) = ("/share/\(Self.composed)", "/share/\(Self.decomposed)")
        let (one, other) = try twoPlaces()
        func scanned(_ place: (String) -> PlaceIdentity?) -> [Data] {
            PathHelpers.withoutRepeats([composed, decomposed, composed, decomposed], place: place).map { Data($0.utf8) }
        }
        #expect(scanned { _ in one } == [Data(composed.utf8)])
        #expect(scanned { $0.utf8.elementsEqual(composed.utf8) ? one : other } == [composed, decomposed].map { Data($0.utf8) })
        #expect(scanned { _ in nil } == [composed, decomposed].map { Data($0.utf8) }) // It isn't known if they are the same.

        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let handle = try FileHandle(forWritingTo: sandbox.writeFile("\(Self.composed)/a.gguf", data: Data()))
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()
        let models = await ProviderRegistry(providers: []).scanAll(
            env: sandbox.environment(), includeStrayScanIn: ["~/\(Self.composed)", "~/\(Self.decomposed)"]
        ).models
        #expect(models.count == 1)
    }

    @Test("Archiving a model replaces the archive that is listed with it")
    func replacedArchives() {
        func replaced(_ model: LocalModel, _ archives: [ArchiveManifest]) -> [String] {
            model.archives(in: ArchiveManifest.byKey(archives)).map(\.archiveId)
        }
        let (c, d) = (archive(Self.composed, id: "C", archivedAt: 1), archive(Self.decomposed, id: "D"))
        for ignoresAccentEncoding in [false, true] {
            #expect(replaced(model(Self.composed, ignoresAccentEncoding: ignoresAccentEncoding), [d, c]) == ["C"])
            #expect(replaced(model(Self.decomposed, ignoresAccentEncoding: ignoresAccentEncoding), [d, c]) == ["D"])
            #expect(replaced(model(Self.decomposed, ignoresAccentEncoding: ignoresAccentEncoding), [c]) == (ignoresAccentEncoding ? ["C"] : []))
        }
        // Both are of this model, but the older one is listed by itself.
        let mixed = model("\(Self.composed)/\(Self.decomposed)", ignoresAccentEncoding: true)
        let archives = [Self.decomposed, Self.composed].enumerated().map { archive("\($1)/\($1)", id: "\($0)", archivedAt: Double($0)) }
        #expect(replaced(mixed, archives) == ["1"])
        #expect(CatalogEntry.entries(models: [mixed], archives: archives).first { $0.local != nil }?.archive?.archiveId == "1")
    }

    @Test("A restored model is listed with its archive, although restoring encodes the accent in another way")
    func restoredModel() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("models/keep.txt", data: Data())
        // Not with `FileManager`, which would put the accent after the letter.
        let folder = sandbox.homeURL.path + "/models/" + Self.composed
        try #require(mkdir(folder, 0o755) == 0)
        try sandbox.writeFile("models/\(Self.composed)/weights.gguf", data: Data(repeating: 1, count: 4096))

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = TransferOptions(nasSafetyBufferBytes: 1024 * 1024, restoreHomeDirectory: sandbox.homeURL.path)
        func scan() async -> [LocalModel] {
            await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/models"]).models
        }
        let archive = try await engine.archive(model: try #require(await scan().first), options: options)
        #expect(await scan().isEmpty)
        _ = try await engine.restore(manifest: archive, options: options)

        let restored = await scan()
        try #require(restored.count == 1 && !restored[0].id.utf8.elementsEqual(archive.modelKey.utf8))
        let entries = CatalogEntry.entries(models: restored, archives: try vault.loadAllManifests())
        #expect(entries.map(\.state) == [.both])

        let preflight = await engine.preflightArchive(models: restored, options: options, checkProcesses: false)
        #expect(preflight.warnings.map(\.title) == ["Archive already exists for \(restored[0].displayName)"])
        let newArchive = try await engine.archive(model: restored[0], options: options)
        #expect(try vault.loadAllManifests().map(\.archiveId) == [newArchive.archiveId])
    }

    /// A folder with one model, `models/M`, and a vault for it.
    private struct Setup {
        static let newerComposed = "\u{11938}"
        static let newerDecomposed = "\u{11935}\u{11930}"

        let sandbox: SyntheticSandbox
        let volume: CaseSensitiveVolume?
        let folder: String
        let engine: TransferEngine
        let options: TransferOptions
        var model: String { folder + "/models/M" }

        init(onOwnDisk: Bool = false) throws {
            sandbox = try SyntheticSandbox()
            volume = onOwnDisk ? nil : try CaseSensitiveVolume()
            folder = volume?.url.path ?? sandbox.homeURL.path
            engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
            options = TransferOptions(
                nasSafetyBufferBytes: 1024, localRestoreSafetyBufferBytes: 1024, restoreHomeDirectory: sandbox.homeURL.path,
                keepLocalCopyOnArchive: true
            )
            try FileManager.default.createDirectory(atPath: model, withIntermediateDirectories: true)
            try write(1, to: "models/M/weights.gguf")
        }

        func cleanup() {
            volume?.cleanup()
            sandbox.cleanup()
        }

        /// Not with `FileManager`, which would put the accent after the letter. The same goes for the links.
        func write(_ byte: UInt8, to path: String) throws {
            let file = open("\(folder)/\(path)", O_CREAT | O_TRUNC | O_WRONLY, 0o644)
            try #require(file >= 0)
            defer { close(file) }
            try #require(Darwin.write(file, [UInt8](repeating: byte, count: 4096), 4096) == 4096)
        }

        func setLink(to target: String) throws {
            unlink(model + "/current")
            try #require(symlink(target, model + "/current") == 0)
        }

        func scan() async throws -> LocalModel {
            let models = await ProviderRegistry(providers: []).scanAll(customFolders: [folder + "/models"]).models
            try #require(models.count == 1)
            return models[0]
        }

        func exists(_ path: String) -> Bool { (try? fileStatus(path, followLinks: false)) != nil }
    }

    @Test("Restoring is blocked if the local copy has a second hard link whose name differs only in how an accent is encoded")
    func secondHardLink() async throws {
        let setup = try Setup()
        defer { setup.cleanup() }
        let (first, second) = ("\(setup.model)/\(Setup.newerDecomposed).gguf", "\(setup.model)/\(Setup.newerComposed).gguf")
        try setup.write(2, to: "models/M/\(Setup.newerDecomposed).gguf")
        let archive = try await setup.engine.archive(model: try await setup.scan(), options: setup.options)
        try #require(link(first, second) == 0)

        let blocking = await setup.engine.preflightRestore(manifests: [archive], options: setup.options).blockingWarnings
        #expect(blocking.map(\.title) == ["Restoring M would delete local files that its archive lacks"])
        #expect(blocking.first?.detail.hasPrefix(
            "The local copy has 1 file(s) or link(s) that restoring wouldn't bring back, such as one of the two named \(Setup.newerDecomposed).gguf. "
        ) == true)
        #expect(blocking.first?.detail.contains("can't be archived again with both") == true)
        await #expect(throws: TransferError.self) { try await setup.engine.restore(manifest: archive, options: setup.options) }
        #expect(setup.exists(first) && setup.exists(second))

        // Neither name is in the archive.
        let other = archive.replacingFiles(archive.files.filter { $0.relativePath == "weights.gguf" })
        let both = await setup.engine.preflightRestore(manifests: [other], options: setup.options).blockingWarnings
        #expect(both.first?.detail.hasPrefix("The local copy has 2 file(s) or link(s) that restoring wouldn't bring back, ") == true)

        unlink(second)
        #expect(await setup.engine.preflightRestore(manifests: [archive], options: setup.options).blockingWarnings.isEmpty)
        _ = try await setup.engine.restore(manifest: archive, options: setup.options)
        #expect(setup.exists(first))
    }

    @Test("A model isn't freed if one of its links now leads to a name that differs only in how an accent is encoded")
    func changedLinkTarget() async throws {
        let setup = try Setup()
        defer { setup.cleanup() }
        let (target, other) = ("../../\(Setup.newerComposed)", "../../\(Setup.newerDecomposed)")
        try setup.write(3, to: Setup.newerComposed)
        try setup.write(4, to: Setup.newerDecomposed)
        try setup.setLink(to: target)
        let archive = try await setup.engine.archive(model: try await setup.scan(), options: setup.options)
        func free() async throws { _ = try await setup.engine.freeLocalSpaceIfArchived(model: try await setup.scan(), manifest: archive) }

        try setup.setLink(to: other)
        await #expect(throws: TransferError.self) { try await free() }
        #expect(setup.exists(setup.model))

        try setup.setLink(to: target)
        try await free()
        #expect(!setup.exists(setup.model))
    }

    @Test("A model can be freed with an archive that lists a file twice, as older versions saved two such hard links")
    func fileListedTwice() async throws {
        let setup = try Setup(onOwnDisk: true)
        defer { setup.cleanup() }
        let archive = try await setup.engine.archive(model: try await setup.scan(), options: setup.options)
        let file = try #require(archive.files.first)
        func free(_ files: [ModelFileRecord]) async throws {
            _ = try await setup.engine.freeLocalSpaceIfArchived(model: try await setup.scan(), manifest: archive.replacingFiles(files))
        }

        // Each of the two counts, even if only one has a checksum.
        try setup.write(2, to: "models/M/weights.gguf")
        let withoutChecksum = ModelFileRecord(relativePath: file.relativePath, sizeBytes: file.sizeBytes)
        for files in [[file, file], [withoutChecksum, file], [file, withoutChecksum]] {
            await #expect(throws: TransferError.self) { try await free(files) }
        }
        try setup.write(1, to: "models/M/weights.gguf")
        try await free([file, file])
        #expect(!setup.exists(setup.model))
    }

    @Test("On a Mac's own disk, a model can be freed if an older version restored it and changed how an accent in a link's target is encoded", arguments: [false, true], [false, true])
    func restoredLinkTarget(isAbsolute: Bool, leadsToNothing: Bool) async throws {
        let setup = try Setup(onOwnDisk: true)
        defer { setup.cleanup() }
        func target(_ name: String) -> String { (isAbsolute ? setup.folder : "../..") + "/" + name }
        if !leadsToNothing { try setup.write(3, to: Self.composed) }
        try setup.setLink(to: target(Self.composed))
        let archive = try await setup.engine.archive(model: try await setup.scan(), options: setup.options)
        try setup.setLink(to: target(Self.decomposed)) // As older versions restored it.
        let model = try await setup.scan()
        try #require(model.symlinks.first?.target.utf8.elementsEqual(archive.symlinks[0].target.utf8) == false)

        _ = try await setup.engine.freeLocalSpaceIfArchived(model: model, manifest: archive)
        #expect(!setup.exists(setup.model))
    }
}
