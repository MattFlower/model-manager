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
        let knownById = Dictionary(grouping: known, by: \.manifest.archiveId)
        let manifestsById = Dictionary(grouping: manifests, by: \.archiveId)
        let listed = manifests.map { manifest in
            // The manifest in the archive's folder may be another one.
            let others = (knownById[manifest.archiveId] ?? []).filter { vault.isEntry(manifest, for: $0) }.flatMap {
                $0.unlistedFolder == nil ? $0.differentManifests : [$0.manifest]
            }.filter { !vault.isCopy($0, of: manifest) }
            return VaultArchive(manifest: manifest, differentManifests: Self.differing(others, from: manifest), unlistedFolder: nil)
        }
        let unlisted = known.filter { archive in
            archive.unlistedFolder != nil
                && manifestsById[archive.manifest.archiveId]?.contains { vault.isEntry($0, for: archive) } != true
        }
        return KnownArchives(archives: .success(listed + unlisted))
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

/// The files in Hugging Face's shared store on this Mac that cleanup keeps although no other repo uses them, mostly because
/// an archive holds only a link to them. Cleanup removes a stored file with the last repo that lists it, unless it's still
/// needed then. So it isn't reclaimable even if every repo that uses it is removed.
public struct SharedFilesNeededByArchives: Sendable {
    struct Need: Sendable {
        /// The archive that holds only links to the files.
        var archive: VaultArchive?
        /// If there's no archive, the model with hard links to the files that something else in the cache links to. Cleanup of
        /// that model then keeps the stored files, but cleanup of other models doesn't.
        var linkedModel: String?
        /// If true, `linkedModel` uses the files itself, and `endsWithModel` uses them by other names in the store. This matters
        /// only if both are archived, because otherwise the files count as shared anyway.
        var isForOtherName = false
        /// The model whose archiving ends this need. Nil if none does.
        let endsWithModel: String?
        let paths: Set<String>
    }

    private let needs: [Need]
    /// True if an archive can't be read, so it may need any shared file.
    private let mayNeedAny: Bool

    public static let none = SharedFilesNeededByArchives(needs: [], mayNeedAny: false)
    /// For while the vault is being read.
    public static let unknown = SharedFilesNeededByArchives(needs: [], mayNeedAny: true)

    private init(needs: [Need], mayNeedAny: Bool) {
        self.needs = needs
        self.mayNeedAny = mayNeedAny
    }

    /// Looks for files of `models` that `archives` or links in the cache need.
    public init(of models: [LocalModel], by archives: KnownArchives) {
        let sources = models.filter(\.usesHuggingFaceSharedStore)
        var needs = Self.needs(ofLinksInto: sources, among: models) + Self.needs(ofOtherNamesIn: sources)
        switch archives.archives {
        case .success(let archives):
            needs += archives.compactMap { archive in
                var paths: Set<String> = []
                for manifest in archive.allManifests where manifest.mayLinkOutsideRepo {
                    for model in sources {
                        let repoURL = model.huggingFaceRepoEntryURL
                        let blobs = HuggingFaceSharedBlobStore.storeBlobs(in: model.files, ofRepoAt: repoURL, neededBy: manifest)
                        paths.formUnion(blobs.map(\.path))
                    }
                }
                guard !paths.isEmpty else { return nil }
                // Archiving a model again makes its old archive in the index go away, but not one whose ID only looks the same.
                let key = archive.manifest.modelKey
                let isReplaced = archive.unlistedFolder == nil
                    && !models.contains { $0.id == key && !archive.manifest.isReplaced(byModelWithID: $0.id) }
                return Need(archive: archive, endsWithModel: isReplaced ? key : nil, paths: paths)
            }
            mayNeedAny = false
        case .failure(let error):
            mayNeedAny = if case VaultStoreError.vaultNotMounted = error { false } else { true }
        }
        self.needs = needs
    }

    private static func needs(ofLinksInto sources: [LocalModel], among models: [LocalModel]) -> [Need] {
        var holders: [URL: HuggingFaceSharedBlobStore.StoreHolders] = [:] // By hub folder.
        return sources.flatMap { model -> [Need] in
            let repoURL = model.huggingFaceRepoEntryURL
            // Reading the whole hub takes a while, and most stored files have no hard links.
            let blobs = HuggingFaceSharedBlobStore.storeBlobs(in: model.files.filter { $0.hardLinkID != nil }, ofRepoAt: repoURL)
            guard !blobs.isEmpty else { return [] }
            let hubURL = repoURL.deletingLastPathComponent()
            let ofHub = holders[hubURL] ?? HuggingFaceSharedBlobStore.StoreHolders(hubURL: hubURL)
            holders[hubURL] = ofHub
            var pathsByItem: [FileIdentity: Set<String>] = [:]
            for blob in blobs {
                for item in ofHub.items(linkingTo: blob, throughRepoAt: repoURL) { pathsByItem[item, default: []].insert(blob.path) }
            }
            return pathsByItem.map { item, paths in
                // Cleanup of a model takes its links with it.
                let owner = models.first {
                    $0.providerId == .huggingFace
                        && (try? fileStatus($0.huggingFaceRepoEntryURL.path, followLinks: false)).map(FileIdentity.init) == item
                }
                return Need(linkedModel: model.id, endsWithModel: owner?.id, paths: paths)
            }
        }
    }

    /// For files with several names in a hub's store: while a repo uses one name, cleanup of other repos keeps the others too.
    /// Leaves out files that no repo uses by every name, because no order frees those.
    private static func needs(ofOtherNamesIn sources: [LocalModel]) -> [Need] {
        struct HubFile: Hashable { let hub: String, hardLinkID: String }
        var pathsByFile: [HubFile: [String: Set<String>]] = [:] // Then by model.
        for model in sources {
            for file in model.files where model.isInSharedStore(file) {
                guard let hardLinkID = file.hardLinkID, let path = file.absolutePath else { continue }
                pathsByFile[HubFile(hub: model.rootPath, hardLinkID: hardLinkID), default: [:]][model.id, default: []].insert(path)
            }
        }
        return pathsByFile.values.flatMap { pathsByModel -> [Need] in
            let all = pathsByModel.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            guard pathsByModel.values.contains(all) else { return [] }
            return pathsByModel.flatMap { id, paths in
                pathsByModel.compactMap { otherId, otherPaths in
                    let onlyOwn = paths.subtracting(otherPaths)
                    return onlyOwn.isEmpty ? nil : Need(linkedModel: id, isForOtherName: true, endsWithModel: otherId, paths: onlyOwn)
                }
            }
        }
    }

    /// The same without what archives need, for when another vault is chosen.
    public var withoutArchives: SharedFilesNeededByArchives {
        SharedFilesNeededByArchives(needs: needs.filter { $0.archive == nil }, mayNeedAny: false)
    }

    private static func storePaths(of model: LocalModel) -> Set<String> {
        Set(HuggingFaceSharedBlobStore.storeBlobs(of: model).map(\.path))
    }

    /// The order to archive `models` in, as positions in `models`, so that cleanup keeps as few stored files as possible. A file
    /// is freed if the last model that lists it comes after the models whose archiving ends the needs for it. `models` must be
    /// among those this was created with.
    public func archiveOrder(of models: [LocalModel]) -> [Int] {
        guard !needs.isEmpty else { return Array(models.indices) }
        return archiveOrder(of: models, storePaths: models.map(Self.storePaths(of:)))
    }

    /// `storePaths` has the paths of the stored files that each model lists.
    private func archiveOrder(of models: [LocalModel], storePaths: [Set<String>]) -> [Int] {
        let pathsByModel = Dictionary(zip(models.map(\.id), storePaths)) { $0.union($1) }
        // By model, the files that a model archived after it must list, or they stay on disk. Leaves out files that no other
        // model lists, because no order frees those.
        var requiredLater: [String: Set<String>] = [:]
        // The links between `models`. The files stay on disk only if `linked` is the last that lists them and comes before
        // `linking`.
        var links: [(linking: String, linked: String, paths: Set<String>)] = []
        for need in needs {
            guard let id = need.linkedModel ?? need.endsWithModel, let ownPaths = pathsByModel[id] else { continue }
            if need.linkedModel != nil, let linking = need.endsWithModel, let linkingPaths = pathsByModel[linking] {
                // If the linking model lists a file and comes later, the linked one isn't the last that does.
                let paths = need.paths.subtracting(linkingPaths)
                if !paths.isEmpty { links.append((linking, id, paths)) }
                continue
            }
            if need.isForOtherName { continue }
            let othersPaths = pathsByModel.reduce(into: Set<String>()) { if $1.key != id { $0.formUnion($1.value) } }
            // An old archive is gone by the time its own model is cleaned up.
            let paths = need.archive == nil ? need.paths : need.paths.subtracting(ownPaths)
            requiredLater[id, default: []].formUnion(paths.intersection(othersPaths))
        }
        guard !links.isEmpty || requiredLater.contains(where: { !$0.value.isEmpty }) else { return Array(models.indices) }

        // From last to first. A model that can come last of those that remain and has no such link is always a right choice,
        // because it can only help the others. Without links, no order frees every file if there is none. With links there may
        // be one that this misses. Sorted, so that the result doesn't depend on the order of `models`.
        var remaining = models.indices.sorted { models[$0].id < models[$1].id }
        var reversedOrder: [Int] = []
        var laterPaths: Set<String> = []
        while !remaining.isEmpty {
            let remainingIds = Set(remaining.map { models[$0].id })
            /// How bad it is if this model comes last of those that remain.
            func harm(_ index: Int) -> Int {
                let id = models[index].id
                let isLate = links.contains {
                    $0.linked == id && !remainingIds.contains($0.linking) && !$0.paths.isSubset(of: laterPaths)
                }
                if isLate || requiredLater[id]?.isSubset(of: laterPaths) == false { return 3 } // One of its files stays on disk.
                let linkedPaths = links.filter { $0.linking == id && remainingIds.contains($0.linked) }.map { link in
                    (paths: link.paths.subtracting(laterPaths), others: remainingIds.subtracting([link.linked]))
                }
                // A file that it links to stays on disk, unless another model that lists the file comes after the linked one.
                if linkedPaths.contains(where: { link in
                    link.paths.contains { path in !link.others.contains { pathsByModel[$0]?.contains(path) == true } }
                }) { return 2 }
                return linkedPaths.contains { !$0.paths.isEmpty } ? 1 : 0
            }
            let next = remaining.indices.reversed().min { harm(remaining[$0]) < harm(remaining[$1]) } ?? 0
            let index = remaining.remove(at: next)
            reversedOrder.append(index)
            laterPaths.formUnion(storePaths[index])
        }
        return reversedOrder.reversed()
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
            if need.isForOtherName, need.endsWithModel.flatMap({ position[$0] }) == nil { return nil }
            let end = need.endsWithModel.flatMap { position[$0] } ?? .max
            let paths = need.paths.filter { path in
                guard let last = lastUse[path], last < end else { return false }
                return need.linkedModel.map { position[$0] == last } ?? true
            }
            guard !paths.isEmpty else { return nil }
            return Need(archive: need.archive, linkedModel: need.linkedModel, isForOtherName: need.isForOtherName, endsWithModel: need.endsWithModel, paths: paths)
        }
    }
}
