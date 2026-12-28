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
            let fm = FileManager.default
            do {
                return try vault.everyArchive(index: index())
            } catch VaultStoreError.vaultNotMounted where fm.fileExists(atPath: vault.rootURL.path) {
                // If either of these throws, there may be archives in it.
                _ = try fm.contentsOfDirectory(atPath: vault.rootURL.path)
                do {
                    _ = try fileStatus(vault.archivesRootURL.path, followLinks: true)
                } catch let error as POSIXError where error.code == .ENOENT {
                    return [] // Nothing was archived yet.
                }
                // The vault lost its metadata and index. Archiving creates both again before cleanup looks for archives.
                return try vault.everyArchive(index: VaultIndexLoadResult(manifests: [], corruptFiles: []))
            }
        }
    }

    /// Only what the vault's index said about its archives.
    public init(manifests: [ArchiveManifest]) {
        archives = .success(manifests.map { VaultArchive(manifest: $0, differentManifests: [], unlistedFolder: nil) })
    }

    /// Why the archives couldn't be read. If it's `vaultNotMounted`, nothing is known about them.
    /// After any other error, cleanup keeps every shared file, because an archive may need it.
    public var error: (any Error)? {
        if case .failure(let error) = archives { error } else { nil }
    }
}

/// The files in Hugging Face's shared store on this Mac that archives need, because they hold only links to them. Cleanup
/// keeps those files, so they aren't reclaimable even if every repo that uses them is removed.
public struct SharedFilesNeededByArchives: Sendable {
    struct Need: Sendable {
        let archive: VaultArchive
        let paths: Set<String>
    }

    private let needs: [Need]
    /// True if an archive can't be read, so it may need any shared file.
    private let mayNeedAny: Bool

    /// For when there is no vault.
    public static let none = SharedFilesNeededByArchives(of: [], by: .none)

    /// Looks for files of `models` that `archives` need.
    public init(of models: [LocalModel], by archives: KnownArchives) {
        switch archives.archives {
        case .success(let archives):
            let sources = models.filter(\.usesHuggingFaceSharedStore)
            needs = archives.compactMap { archive in
                var paths: Set<String> = []
                for manifest in archive.allManifests where manifest.isIncomplete {
                    for model in sources {
                        let repoURL = URL(fileURLWithPath: model.fullPath)
                        let blobs = HuggingFaceSharedBlobStore.storeBlobs(in: model.files, ofRepoAt: repoURL, neededBy: manifest)
                        paths.formUnion(blobs.map(\.path))
                    }
                }
                return paths.isEmpty ? nil : Need(archive: archive, paths: paths)
            }
            mayNeedAny = false
        case .failure(let error):
            needs = []
            mayNeedAny = if case VaultStoreError.vaultNotMounted = error { false } else { true }
        }
    }

    /// The files that cleanup will keep for an archive when `models` are archived, by path. `models` must be among those
    /// this was created with.
    public func paths(whenArchiving models: [LocalModel]) -> Set<String> {
        if mayNeedAny { return Set(models.flatMap(HuggingFaceSharedBlobStore.storeBlobs).map(\.path)) }
        return needs(whenArchiving: models).reduce(into: []) { $0.formUnion($1.paths) }
    }

    /// The archives that will still need files when `models` are archived.
    func needs(whenArchiving models: [LocalModel]) -> [Need] {
        let replacedKeys = Set(models.map(\.id)) // Archiving these again makes their old archives in the index go away.
        return needs.filter { $0.archive.unlistedFolder != nil || !replacedKeys.contains($0.archive.manifest.modelKey) }
    }
}
