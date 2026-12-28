import Foundation

/// The archives in a vault, as they were when it was last read.
public struct KnownArchives: Sendable {
    let archives: Result<[VaultArchive], any Error>

    /// For when there is no vault.
    public static let none = KnownArchives(manifests: [])

    /// Reads the manifest of every archive in the vault, so this can take a while on a network share. `index` returns the
    /// result of the vault's `loadManifestIndex`.
    public init(in vault: VaultStore, index: () throws -> VaultIndexLoadResult) {
        archives = Result {
            do {
                return try vault.everyArchive(index: index())
            } catch VaultStoreError.vaultNotMounted where FileManager.default.fileExists(atPath: vault.rootURL.path) {
                // Nothing was archived yet, or the vault lost its metadata and index. Archiving creates both again before
                // cleanup looks for archives.
                return try vault.everyArchiveWithoutIndex()
            }
        }
    }

    /// Only what the vault's index said about its archives.
    public init(manifests: [ArchiveManifest]) {
        archives = .success(manifests.map { VaultArchive(manifest: $0, differentManifests: [], unlistedFolder: nil) })
    }

    /// These archives with what the vault's index says now. Still includes those that the index doesn't list, because only
    /// reading every archive's manifest could tell whether they are still there.
    public func updated(withIndex manifests: [ArchiveManifest], of vault: VaultStore) -> KnownArchives {
        guard case .success(let known) = archives else { return self }
        var unlisted = known.filter { $0.unlistedFolder != nil }
        var others = Dictionary(known.map { ($0.manifest.archiveId, $0.differentManifests) }) { $0 + $1 }
        for manifest in manifests {
            // The index lists these now, but maybe not with the manifest that is in their folder.
            let end = unlisted.partition { vault.lists(manifest, archiveIn: $0.unlistedFolder ?? "", with: $0.manifest) }
            others[manifest.archiveId, default: []] += unlisted[end...].map(\.manifest)
            unlisted.removeSubrange(end...)
        }
        return KnownArchives(archives: .success(manifests.map {
            VaultArchive(manifest: $0, differentManifests: Self.differing(others[$0.archiveId] ?? [], from: $0), unlistedFolder: nil)
        } + unlisted))
    }

    /// `manifests` without repeats and copies of `manifest`. Compares what would be saved, because `==` ignores how a path
    /// spells its accents, and links to both spellings can lead to different files.
    private static func differing(_ manifests: [ArchiveManifest], from manifest: ArchiveManifest) -> [ArchiveManifest] {
        guard !manifests.isEmpty else { return [] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var seen: Set<Data> = []
        if let data = try? encoder.encode(manifest) { seen.insert(data) }
        return manifests.filter { other in
            guard let data = try? encoder.encode(other) else { return true }
            return seen.insert(data).inserted
        }
    }

    init(archives: Result<[VaultArchive], any Error>) {
        self.archives = archives
    }

    /// Why the archives couldn't be read. If it's `vaultNotMounted`, nothing is known about them.
    /// After any other error, cleanup keeps every shared file, because an archive may need it.
    public var error: (any Error)? {
        if case .failure(let error) = archives { error } else { nil }
    }
}

/// The files in Hugging Face's shared store on this Mac that archives need because they hold only a link to them. Cleanup
/// removes a stored file with the last repo that lists it, unless an archive still needs it then. So it isn't reclaimable
/// even if every repo that uses it is removed.
public struct SharedFilesNeededByArchives: Sendable {
    struct Need: Sendable {
        let archive: VaultArchive
        /// The files aren't needed any more once this model is archived. Nil if that doesn't change it.
        let endsWithModel: String?
        let paths: Set<String>
    }

    private let needs: [Need]
    /// True if an archive can't be read, so it may need any shared file.
    private let mayNeedAny: Bool

    /// For when there is no vault.
    public static let none = SharedFilesNeededByArchives(of: [], by: .none)
    /// For while the vault is being read.
    public static let unknown = SharedFilesNeededByArchives(of: [], by: KnownArchives(archives: .failure(CancellationError())))

    /// Looks for files of `models` that `archives` need.
    public init(of models: [LocalModel], by archives: KnownArchives) {
        let sources = models.filter(\.usesHuggingFaceSharedStore)
        switch archives.archives {
        case .success(let archives):
            needs = archives.compactMap { archive in
                var paths: Set<String> = []
                for manifest in archive.allManifests where manifest.isIncomplete {
                    for model in sources {
                        let repoURL = URL(fileURLWithPath: model.fullPath)
                        let blobs = HuggingFaceSharedBlobStore.storeBlobs(in: model.files, ofRepoAt: repoURL, neededBy: manifest)
                        paths.formUnion(blobs.map(\.path))
                    }
                }
                // Archiving a model again makes its old archive in the index go away.
                let endsWithModel = archive.unlistedFolder == nil ? archive.manifest.modelKey : nil
                return paths.isEmpty ? nil : Need(archive: archive, endsWithModel: endsWithModel, paths: paths)
            }
            mayNeedAny = false
        case .failure(let error):
            needs = []
            mayNeedAny = if case VaultStoreError.vaultNotMounted = error { false } else { true }
        }
    }

    private static func storePaths(of model: LocalModel) -> Set<String> {
        Set(HuggingFaceSharedBlobStore.storeBlobs(of: model).map(\.path))
    }

    /// The order to archive `models` in, as positions in `models`: first those that need files that only others of them list.
    /// Those files would stay on disk if the last model that lists them was archived earlier. `models` must be among those
    /// this was created with.
    public func archiveOrder(of models: [LocalModel]) -> [Int] {
        guard !needs.isEmpty else { return Array(models.indices) }
        return archiveOrder(of: models, storePaths: models.map(Self.storePaths(of:)))
    }

    /// `storePaths` has the paths of the stored files that each model lists.
    private func archiveOrder(of models: [LocalModel], storePaths: [Set<String>]) -> [Int] {
        let pathsByModel = Dictionary(zip(models.map(\.id), storePaths)) { $0.union($1) }
        let allPaths = storePaths.reduce(into: Set<String>()) { $0.formUnion($1) }
        let first = Set(needs.compactMap { need -> String? in
            guard let id = need.endsWithModel, let ownPaths = pathsByModel[id] else { return nil }
            return need.paths.contains { allPaths.contains($0) && !ownPaths.contains($0) } ? id : nil
        })
        return models.indices.filter { first.contains(models[$0].id) }.sorted { models[$0].id < models[$1].id }
            + models.indices.filter { !first.contains(models[$0].id) }
    }

    /// The files of `models` that cleanup will keep when `models` are archived in the order of `archiveOrder`, by path.
    /// `models` must be among those this was created with.
    public func paths(whenArchiving models: [LocalModel]) -> Set<String> {
        if mayNeedAny { return models.reduce(into: []) { $0.formUnion(Self.storePaths(of: $1)) } }
        return needs(whenArchiving: models).reduce(into: []) { $0.formUnion($1.paths) }
    }

    /// What will still need files of `models` when cleanup gets to them, with only those files.
    func needs(whenArchiving models: [LocalModel]) -> [Need] {
        guard !needs.isEmpty else { return [] }
        var position: [String: Int] = [:]
        var lastUse: [String: Int] = [:]
        let storePaths = models.map(Self.storePaths(of:))
        for (step, index) in archiveOrder(of: models, storePaths: storePaths).enumerated() {
            position[models[index].id] = position[models[index].id] ?? step
            for path in storePaths[index] { lastUse[path] = step }
        }
        return needs.compactMap { need in
            let end = need.endsWithModel.flatMap { position[$0] } ?? .max
            let paths = need.paths.filter { path in lastUse[path].map { $0 < end } ?? false }
            return paths.isEmpty ? nil : Need(archive: need.archive, endsWithModel: need.endsWithModel, paths: paths)
        }
    }
}
