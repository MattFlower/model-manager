import Foundation

private struct OllamaManifestDocument: Decodable {
    struct Descriptor: Decodable {
        let mediaType: String?
        let digest: String
        let size: Int64?
        /// Which tensor a layer has, for a model with a file for each.
        let name: String?
    }
    static let manifestMediaType = "application/vnd.docker.distribution.manifest.v2+json"
    static let listMediaType = "application/vnd.ollama.manifest.list.v2+json"

    let mediaType: String?
    let config: Descriptor?
    let layers: [Descriptor]?
    /// Ollama always writes this field, but it can be null or empty, such as for a cloud model.
    let hasLayersField: Bool
    /// The manifests of a list.
    let manifests: [OllamaManifestDocument]?
    /// Set for a manifest in a list if that has only the digest of the manifest's file in `blobs/`, which is usual.
    let digest: String?
    /// Which engine runs the model. Only newer manifests have it, and it may be only in the list.
    let runner: String?

    private enum CodingKeys: String, CodingKey { case mediaType, config, layers, manifests, digest, runner }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mediaType = try fields.decodeIfPresent(String.self, forKey: .mediaType)
        config = try fields.decodeIfPresent(Descriptor.self, forKey: .config)
        layers = try fields.decodeIfPresent([Descriptor].self, forKey: .layers)
        hasLayersField = fields.contains(.layers)
        manifests = try fields.decodeIfPresent([OllamaManifestDocument].self, forKey: .manifests)
        digest = try fields.decodeIfPresent(String.self, forKey: .digest)
        runner = try? fields.decodeIfPresent(String.self, forKey: .runner)
    }
}

/// What a manifest that isn't a list says about the model.
private struct OllamaModelVersion: Equatable {
    struct Layer: Equatable {
        let mediaType: String?
        let blob: String
        /// As bytes, because strings are equal if they differ only in how an accent is encoded.
        let name: [UInt8]?
    }
    let config: String
    let layers: [Layer]
    let runner: String
}

/// Where a model has a manifest: a file, or a link to a file in `blobs/`.
private struct OllamaManifestEntry {
    let url: URL
    let relativePath: String
    /// The target of the link, or nil if it's a file.
    let linkTarget: String?

    var isInManifestsFolder: Bool { relativePath.hasPrefix(OllamaModelName.manifestsFolder + "/") }
}

/// A manifest, a folder of manifests, or a whole models folder that can't be read. Its models might use any of the files in
/// `blobs/`.
struct UnreadableOllamaManifest: LocalizedError {
    let path: String

    var errorDescription: String? { "\(MessageText.singleLine(path)) can't be read." }
}

/// Another place for an Ollama models folder than the one that a model is in. Someone who uses two can make `blobs` in one a
/// link to `blobs` in the other, and then the models of both use the same files.
///
/// In the scan, there may have been nothing, such as if the folder is on a disk that wasn't connected, or only a link to the
/// model's own folder. There may be another folder by the time that files are deleted, so it counts then.
public struct OtherOllamaFolder: Codable, Sendable, Hashable {
    public let path: String
    /// False only if it was certain in the scan that there was no other folder with the same `blobs`.
    public let mayHaveSharedBlobsInScan: Bool

    /// `rootPath` is the models folder that the model is in.
    init(path: String, besides rootPath: String) {
        self.path = path
        do {
            let blobs = try Self.blobsFolder(in: rootPath)
            mayHaveSharedBlobsInScan = try blobs != nil && blobs == Self.blobsFolder(in: path)
                && FileIdentity(fileStatus(path, followLinks: true)) != FileIdentity(fileStatus(rootPath, followLinks: true))
        } catch {
            mayHaveSharedBlobsInScan = true
        }
    }

    /// Whether both folders have the same `blobs` now. Throws if that can't be told.
    func sharesBlobs(with rootPath: String) throws -> Bool {
        guard let blobs = try Self.blobsFolder(in: rootPath) else { return false }
        if let otherBlobs = try Self.blobsFolder(in: path) { return otherBlobs == blobs }
        // Its models may still exist, such as on a disk that was disconnected after the scan.
        if mayHaveSharedBlobsInScan { throw UnreadableOllamaManifest(path: path) }
        return false
    }

    /// The `blobs` folder of a models folder, or nil if there is certainly none.
    private static func blobsFolder(in path: String) throws -> FileIdentity? {
        do {
            return FileIdentity(try fileStatus(path + "/blobs", followLinks: true))
        } catch let error as POSIXError where [.ENOENT, .ENOTDIR].contains(error.code) {
            return nil
        } catch {
            throw UnreadableOllamaManifest(path: path)
        }
    }
}

public struct OllamaProvider: ModelProvider {
    public let id: ProviderID = .ollama
    public let displayName = "Ollama"
    public let runningProcessNames = ["ollama", "Ollama"]

    private let place: @Sendable (String) -> PlaceIdentity?

    public init() {
        self.init(place: { PathHelpers.place(ofItemAt: $0) })
    }

    /// `place` is a parameter so that tests don't need a network share.
    init(place: @escaping @Sendable (String) -> PlaceIdentity?) {
        self.place = place
    }

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories(possibleRoots(env: env), providerId: id, place: place)
    }

    /// Where Ollama may keep models, whether or not there is a folder.
    private func possibleRoots(env: ProviderEnvironment) -> [(path: String, label: String, source: String)] {
        var candidates: [(path: String, label: String, source: String)] = []
        if let custom = env.envVars["OLLAMA_MODELS"], !custom.isEmpty {
            candidates.append((env.expand(custom), "Ollama Models (env)", "env:OLLAMA_MODELS"))
        }
        candidates.append((env.expand("~/.ollama/models"), "Ollama Models", "default"))
        return candidates
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasExecutable(named: ["ollama"]) || env.hasAppBundle(named: ["Ollama.app"]) {
            return .installed
        }
        return .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        scanCountingBlobs(root: root, env: env, installStatus: installStatus).models
    }

    /// Also returns how many models use each blob, as `liveLocalBlobRefCounts` does. If a manifest can't be read, that is an
    /// error, and every blob of the models is marked as shared. `readLiveBlobs` reads the manifests again to count the users.
    func scanCountingBlobs(
        root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus,
        readLiveBlobs: (_ modelsRootPath: String, _ otherFolders: [OtherOllamaFolder]) throws -> [BlobsByModel]
            = OllamaProvider.liveLocalBlobs
    ) -> (models: [LocalModel], blobRefCounts: Result<[String: Int], any Error>) {
        let rootURL = PathHelpers.url(ofItemAt: root.path, place: place)
        // Canonical, so that a scan of a folder around this one lists the blobs under the same paths.
        let blobsFolder = rootURL.appendingPathComponent("blobs")
        let blobsRoot = PathHelpers.followingLinks(blobsFolder, place: place) ?? blobsFolder

        // Step 1: Find the manifests of each model and parse their blob references
        struct ParsedModel {
            let name: OllamaModelName
            let entries: [OllamaManifestEntry] // The one that identifies the model comes first.
            let digests: [String]              // normalized blob filenames "sha256-<hex>"
        }

        var parsed: [ParsedModel] = []
        var seenFolders: Set<FileIdentity> = []

        let entriesByName = Dictionary(grouping: Self.manifestEntries(in: rootURL, seenFolders: &seenFolders, place: place)) {
            OllamaModelName(manifestPath: $0.relativePath)
        }
        for (name, allEntries) in entriesByName {
            var entries: [OllamaManifestEntry] = []
            var digests: Set<String> = []
            for entry in allEntries {
                guard let used = Self.blobNames(inManifestAt: entry.url, modelsRootPath: root.path) else { continue }
                entries.append(entry)
                digests.formUnion(used)
            }
            // A link can lead to a manifest that is gone. The model still works if it has another one.
            guard entries.contains(where: { PathHelpers.itemExists(at: $0.url.path) }) else { continue }

            func rank(_ entry: OllamaManifestEntry) -> Int {
                if !PathHelpers.itemExists(at: entry.url.path) { return 3 }
                if entry.relativePath == name.defaultManifestPath { return 0 }
                return entry.isInManifestsFolder ? 1 : 2
            }
            entries.sort { (rank($0), $0.relativePath) < (rank($1), $1.relativePath) }
            parsed.append(ParsedModel(name: name, entries: entries, digests: digests.sorted()))
        }

        // Step 2: Count the users of each blob like cleanup does, so that a scan doesn't promise space that cleanup won't free.
        // In UTF-8, because some volumes can hold two names that are equal as strings but not as bytes.
        let otherFolders = possibleRoots(env: env).filter { Data($0.path.utf8) != Data(root.path.utf8) }
            .map { OtherOllamaFolder(path: $0.path, besides: root.path) }
        let liveBlobs = Result { try readLiveBlobs(root.path, otherFolders) }
        // Models may have been updated since step 1. Each one counts for its files as listed here and for those that it uses
        // now. Two totals can't be compared instead, because a file may have gone from one model to another.
        let listedBlobs = BlobsByModel(uniqueKeysWithValues: parsed.map { ($0.name, Set($0.digests.map { $0.lowercased() })) })
        let knownRefCounts = (try? liveBlobs.get()).map { folders in
            let inThisFolder = (folders.first ?? [:]).merging(listedBlobs) { $0.union($1) }
            return Self.refCounts(of: [inThisFolder] + folders.dropFirst())
        }

        // Step 3: Build LocalModel entries with accurate exclusive vs shared blob accounting
        var models: [LocalModel] = []
        for item in parsed.sorted(by: { $0.name.path < $1.name.path }) {
            let mainEntry = item.entries[0]
            let displayName = Self.formatDisplayName(fromManifestRelativePath: item.name.path)
            var files: [ModelFileRecord] = []
            var totalBytes: Int64 = 0
            var allocatedBytes: Int64 = 0
            var latestMod: Date?
            var latestAcc: Date?
            var missingBlob = false

            // Manifest files. A linked manifest is one of the referenced blobs.
            for entry in item.entries where entry.linkTarget == nil {
                let manifest = PathHelpers.fileRecord(at: entry.url, relativePath: entry.relativePath)
                files.append(manifest)
                totalBytes += manifest.sizeBytes
                allocatedBytes += manifest.allocatedBytes
                latestMod = [latestMod, manifest.modifiedAt].compactMap { $0 }.max()
                latestAcc = [latestAcc, manifest.accessedAt].compactMap { $0 }.max()
            }

            // Referenced blobs
            for blobName in item.digests {
                let blobURL = blobsRoot.appendingPathComponent(blobName)
                guard PathHelpers.itemExists(at: blobURL.path) else {
                    missingBlob = true
                    continue
                }
                let bAttrs = PathHelpers.fileAttributes(at: blobURL)
                let mayHaveOtherUsers = knownRefCounts.map { ($0[blobName.lowercased()] ?? 0) > 1 } ?? true
                let hardLinkID = PathHelpers.hardLinkID(ofFileAt: blobURL)

                files.append(ModelFileRecord(
                    relativePath: "blobs/\(blobName)",
                    absolutePath: blobURL.path,
                    sizeBytes: bAttrs.size,
                    allocatedBytes: bAttrs.allocated,
                    sha256: Self.sha256(inBlobName: blobName), // A linked manifest can have any name.
                    modifiedAt: bAttrs.modified,
                    accessedAt: bAttrs.accessed,
                    isSharedBlob: mayHaveOtherUsers || hardLinkID != nil,
                    hardLinkID: hardLinkID
                ))

                totalBytes += bAttrs.size
                allocatedBytes += bAttrs.allocated
                if let m = bAttrs.modified, (latestMod == nil || m > latestMod!) { latestMod = m }
                if let a = bAttrs.accessed, (latestAcc == nil || a > latestAcc!) { latestAcc = a }
            }

            var meta = MetadataSniffer.sniff(
                name: displayName,
                files: files,
                defaultCategory: "Ollama Model",
                hostName: env.hostName
            )
            meta.format = meta.format ?? "Ollama GGUF"
            meta.ollamaManifestRelativePath = mainEntry.relativePath

            models.append(LocalModel(
                providerId: .ollama,
                displayName: displayName,
                rootPath: root.path,
                relativePath: mainEntry.relativePath,
                fullPath: mainEntry.url.path,
                totalBytes: totalBytes,
                allocatedBytes: allocatedBytes,
                fileCount: files.count,
                files: files,
                symlinks: item.entries.compactMap { entry in
                    entry.linkTarget.map { SymlinkRecord(linkPath: entry.relativePath, target: $0) }
                },
                ollamaBlobDigests: item.digests,
                otherOllamaFolders: otherFolders,
                modifiedAt: latestMod,
                accessedAt: latestAcc,
                metadata: meta,
                installStatus: installStatus,
                hasIncompleteFiles: missingBlob
            ))
        }

        return (models, liveBlobs.map(Self.refCounts))
    }

    /// The names of the blobs that each model in a models folder uses, in lower case, because two manifests may write a digest
    /// differently.
    typealias BlobsByModel = [OllamaModelName: Set<String>]

    private static func refCounts(of folders: [BlobsByModel]) -> [String: Int] {
        folders.flatMap(\.values).joined().reduce(into: [:]) { counts, name in counts[name, default: 0] += 1 }
    }

    /// Re-computes how many models use each blob directly from disk (never relies on stale UI state before deleting blobs!).
    /// Also counts the models in those of `otherFolders` that have the same `blobs` now.
    /// Keyed by blob name in lower case, as in `BlobsByModel`, and without hard links, so these can't be used as
    /// `ScanResult.sharedBlobRefCounts`.
    /// Throws if any manifest can't be read, because that model might use any blob, or if `modelsRootPath` has no folder for
    /// manifests, because then it may be the wrong folder.
    public static func liveLocalBlobRefCounts(
        in modelsRootPath: String, otherFolders: [OtherOllamaFolder] = []
    ) throws -> [String: Int] {
        let manifestsFolders = manifestsFolders(in: PathHelpers.url(ofItemAt: modelsRootPath).path)
        guard !manifestsFolders.allSatisfy(isMissing) else { throw UnreadableOllamaManifest(path: manifestsFolders[0]) }
        return refCounts(of: try liveLocalBlobs(in: modelsRootPath, otherFolders: otherFolders))
    }

    /// The blobs behind `liveLocalBlobRefCounts`: first those of the models in `modelsRootPath`, then those of each other
    /// folder that counts. Without any folder for manifests, which Ollama deletes when they are empty, there are no models.
    static func liveLocalBlobs(in modelsRootPath: String, otherFolders: [OtherOllamaFolder]) throws -> [BlobsByModel] {
        let rootPath = PathHelpers.url(ofItemAt: modelsRootPath).path
        let otherPaths = try otherFolders.filter { try $0.sharesBlobs(with: rootPath) }.map { PathHelpers.url(ofItemAt: $0.path).path }
        var seenFolders: Set<FileIdentity> = []
        return try ([rootPath] + otherPaths).map { folder in
            var blobsByModel: BlobsByModel = [:]
            for path in try manifestPaths(in: folder, seenFolders: &seenFolders, onUnreadable: { throw $0 }) {
                guard let names = blobNames(inManifestAt: PathHelpers.url(ofItemAt: path), modelsRootPath: folder) else {
                    throw UnreadableOllamaManifest(path: path)
                }
                let name = OllamaModelName(manifestPath: String(path.dropFirst(folder.count + 1)))
                blobsByModel[name, default: []].formUnion(names.map { $0.lowercased() })
            }
            return blobsByModel
        }
    }

    private static func manifestsFolders(in modelsRootPath: String) -> [String] {
        [OllamaModelName.manifestsFolder, OllamaModelName.manifestsV2Folder].map { modelsRootPath + "/" + $0 }
    }

    /// Everything in the folders for manifests that isn't a folder. Follows links to folders, as Ollama does. Leaves out
    /// names that start with a dot, because a model's name can't. Calls `onUnreadable` for what can't be read.
    ///
    /// Skips the folders in `seenFolders`, and adds those that it lists. Links can form loops, and two models folders can
    /// have the same manifests.
    private static func manifestPaths(
        in modelsRootPath: String, seenFolders: inout Set<FileIdentity>,
        onUnreadable: (UnreadableOllamaManifest) throws -> Void
    ) rethrows -> [String] {
        var manifests: [String] = []
        // Older Ollama versions have only the first folder, and current ones delete either when it's empty.
        var itemsToVisit = manifestsFolders(in: modelsRootPath).filter { !isMissing($0) }
        while let path = itemsToVisit.popLast() {
            do {
                let item = try fileStatus(path, followLinks: true)
                guard item.st_mode & S_IFMT == S_IFDIR else {
                    manifests.append(path)
                    continue
                }
                guard !seenFolders.contains(FileIdentity(item)) else { continue }
                let names = try PathHelpers.namesInFolder(at: path).filter { !$0.hasPrefix(".") }
                seenFolders.insert(FileIdentity(item))
                itemsToVisit += names.map { path + "/" + $0 }
            } catch {
                // Not an error if it is a link to a manifest that was deleted from `blobs/`.
                guard linkedBlobName(at: path, modelsRootPath: modelsRootPath) != nil else {
                    try onUnreadable(UnreadableOllamaManifest(path: path))
                    continue
                }
                manifests.append(path)
            }
        }
        return manifests
    }

    /// True only if there is certainly nothing at `path`, not even a link that leads nowhere.
    private static func isMissing(_ path: String) -> Bool {
        do {
            _ = try fileStatus(path, followLinks: false)
            return false
        } catch {
            return (error as? POSIXError)?.code == .ENOENT
        }
    }

    /// The blobs that `model` uses now, or nil if any of the manifests that the scan found can't be read. If `copiesFolder` is
    /// given, reads the manifests that aren't links from there.
    static func blobNames(usedBy model: LocalModel, copiesFolder: URL? = nil) -> Set<String>? {
        let rootURL = PathHelpers.url(ofItemAt: model.rootPath)
        let manifests = model.ollamaManifestFiles.map { (copiesFolder ?? rootURL).appendingPathComponent($0) }
            + model.symlinks.map { rootURL.appendingPathComponent($0.linkPath) }
        var names: Set<String> = []
        for url in manifests {
            guard let used = blobNames(inManifestAt: url, modelsRootPath: model.rootPath) else { return nil }
            names.formUnion(used)
        }
        return names
    }

    enum BlobLocation {
        case path(String)
        case missing
        /// It belongs to the model, but its contents are known to be wrong, so what it names can't be told.
        case damaged
    }

    /// The blobs that a model's manifest uses now, or nil if it can't be read. If it's a link to a blob, that is one of them.
    static func blobNames(inManifestAt url: URL, modelsRootPath: String) -> Set<String>? {
        func locateBlob(_ name: String) -> BlobLocation {
            let path = modelsRootPath + "/blobs/" + name
            return isMissing(path) ? .missing : .path(path)
        }
        guard let linkedBlob = linkedBlobName(at: url.path, modelsRootPath: modelsRootPath) else {
            return blobNames(inDocumentAt: url.path, locateBlob: locateBlob)
        }
        return blobNames(inManifestBlob: linkedBlob, locateBlob: locateBlob)
    }

    /// The blobs that a manifest in `blobs/` uses, itself included, or nil if it can't be read.
    static func blobNames(inManifestBlob name: String, locateBlob: (String) -> BlobLocation) -> Set<String>? {
        // Without the manifest, nothing can use the rest of the model's files.
        guard case .path(let path) = locateBlob(name) else { return [name] }
        return blobNames(inDocumentAt: path, locateBlob: locateBlob)?.union([name])
    }

    /// The blobs that a manifest, or any manifest in a list, uses now. Nil if it can't be read.
    static func blobNames(inDocumentAt path: String, locateBlob: (String) -> BlobLocation) -> Set<String>? {
        blobNames(inDocumentAt: path, locateBlob: locateBlob, isInList: false)
    }

    private static func blobNames(
        inDocumentAt path: String, locateBlob: (String) -> BlobLocation, isInList: Bool
    ) -> Set<String>? {
        guard let doc = document(at: path) else { return nil }
        guard doc.mediaType == OllamaManifestDocument.listMediaType else { return blobNames(in: doc) }

        // Ollama doesn't support lists in lists, and an empty one is damaged.
        guard !isInList, let manifests = doc.manifests, !manifests.isEmpty else { return nil }
        var names: Set<String> = []
        var missingManifests: Set<String> = []
        for manifest in manifests {
            guard let digest = manifest.digest, manifest.config == nil, manifest.layers == nil else {
                guard let used = blobNames(in: manifest) else { return nil }
                names.formUnion(used)
                continue
            }
            guard let blob = validBlobName(fromDigest: digest) else { return nil }
            switch locateBlob(blob) {
            case .missing:
                // `ollama pull` downloads only the manifest that this Mac can run, so the others use nothing here.
                missingManifests.insert(blob)
            case .damaged:
                names.insert(blob)
            case .path(let path):
                guard let used = blobNames(inDocumentAt: path, locateBlob: locateBlob, isInList: true) else { return nil }
                names.formUnion(used.union([blob]))
            }
        }
        // With none of them, the model is incomplete.
        return names.isEmpty ? missingManifests : names
    }

    private static func document(at path: String) -> OllamaManifestDocument? {
        // Reading something else, such as a named pipe, may never end.
        guard let file = try? fileStatus(path, followLinks: true), file.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: PathHelpers.url(ofItemAt: path)) else { return nil }
        return try? JSONDecoder().decode(OllamaManifestDocument.self, from: data)
    }

    /// The engines in the order in which Ollama looks for them in a list of manifests, which depends on the Mac.
    private static let runnersInOrder = isAppleSilicon ? ["mlx", "llamacpp", "ggml"] : ["llamacpp", "ggml", "mlx"]

    /// Also true if this app is built for Intel and runs in Rosetta, because Ollama doesn't.
    private static let isAppleSilicon: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }()

    /// Whether Ollama would use the same version of a model with the manifest at `path` as with the one at `otherPath`. False
    /// if it can't be told. Either can be a list, and then this is about the manifest in it that Ollama prefers of those that
    /// `locateBlob` or `locateOtherBlob` finds.
    ///
    /// The manifests can still differ in the entries for other manifests: `ollama pull` adds some to the file in `manifests`,
    /// so that older Ollama versions don't delete those manifests from `blobs/`.
    static func isSameVersion(
        manifestAt path: String, locateBlob: (String) -> BlobLocation,
        asManifestAt otherPath: String, locateOtherBlob: (String) -> BlobLocation
    ) -> Bool {
        guard let version = usedVersion(ofManifestAt: path, locateBlob: locateBlob) else { return false }
        return version == usedVersion(ofManifestAt: otherPath, locateBlob: locateOtherBlob)
    }

    private static func usedVersion(ofManifestAt path: String, locateBlob: (String) -> BlobLocation) -> OllamaModelVersion? {
        guard let doc = document(at: path) else { return nil }
        guard doc.mediaType == OllamaManifestDocument.listMediaType else { return version(of: doc) }
        enum Listed { case missing, unreadable, version(OllamaModelVersion) }
        func find(_ listed: OllamaManifestDocument) -> Listed {
            guard let digest = listed.digest, listed.config == nil, listed.layers == nil else {
                return version(of: listed).map(Listed.version) ?? .unreadable
            }
            guard let blob = validBlobName(fromDigest: digest) else { return .unreadable }
            switch locateBlob(blob) {
            case .missing: return .missing // `ollama pull` downloads only one.
            case .damaged: return .unreadable
            case .path(let path):
                return document(at: path).flatMap { version(of: $0, runnerInList: listed.runner) }.map(Listed.version) ?? .unreadable
            }
        }
        let manifests = doc.manifests ?? []
        // Like Ollama, which tries the next engine if the first manifest for one is missing, even if the list has another for it.
        for runner in runnersInOrder {
            switch manifests.first(where: { $0.runner?.lowercased() == runner }).map(find) {
            case .version(let version): return version
            case .unreadable: return nil
            case .missing, nil: continue
            }
        }
        // For other engines, the order isn't known, so they must all be of the same version.
        var found: OllamaModelVersion?
        for listed in manifests {
            switch find(listed) {
            case .version(let version) where found == nil || found == version: found = version
            case .version, .unreadable: return nil
            case .missing: continue
            }
        }
        return found
    }

    /// Nil for a list, and if the manifest is damaged.
    private static func version(of doc: OllamaManifestDocument, runnerInList: String? = nil) -> OllamaModelVersion? {
        guard doc.mediaType != OllamaManifestDocument.listMediaType, blobNames(in: doc) != nil, let config = doc.config
        else { return nil }
        func blob(_ descriptor: OllamaManifestDocument.Descriptor) -> String { blobFileName(fromDigest: descriptor.digest) }
        let manifestTypes = [OllamaManifestDocument.manifestMediaType, OllamaManifestDocument.listMediaType]
        let layers = (doc.layers ?? []).filter { !manifestTypes.contains($0.mediaType ?? "") }
        return OllamaModelVersion(
            config: blob(config),
            layers: layers.map { .init(mediaType: $0.mediaType, blob: blob($0), name: $0.name.map { Array($0.utf8) }) },
            runner: [doc.runner, runnerInList].compactMap { $0?.lowercased() }.first { !$0.isEmpty } ?? ""
        )
    }

    /// The blobs that a manifest that isn't a list uses. Nil if it lacks something that Ollama always writes, because then it
    /// is damaged or in a format that isn't known here.
    private static func blobNames(in doc: OllamaManifestDocument) -> Set<String>? {
        guard let config = doc.config, doc.hasLayersField else { return nil }
        let descriptors = [config] + (doc.layers ?? [])
        let names = descriptors.compactMap { validBlobName(fromDigest: $0.digest) }
        return names.count == descriptors.count ? Set(names) : nil
    }

    private static func validBlobName(fromDigest digest: String) -> String? {
        let name = blobFileName(fromDigest: digest)
        return name.wholeMatch(of: #/sha256-[0-9A-Fa-f]{64}/#) == nil ? nil : name
    }

    /// The SHA-256 that a file called `name` has unless it is damaged, if that is the name of an Ollama blob. Nil for other
    /// files, such as a blob that is still being downloaded. The folder doesn't matter, because `blobs` can be a link to one
    /// with any name.
    static func sha256(inBlobName name: String) -> String? {
        name.wholeMatch(of: #/sha256-([0-9A-Fa-f]{64})/#).map { $0.1.lowercased() }
    }

    /// The name of the blob that the link at `path` leads to, whether or not the blob is there. Nil if there is no link, or
    /// one that leads elsewhere.
    static func linkedBlobName(at path: String, modelsRootPath: String) -> String? {
        var path = path
        for _ in 0..<MAXSYMLINKS { // It can lead there through other links, which can form loops.
            guard let target = PathHelpers.linkTarget(at: path) else { return nil }
            if let name = blobName(atTarget: target, ofLinkAt: path, modelsRootPath: modelsRootPath) { return name }
            path = fullPath(ofTarget: target, ofLinkAt: path)
        }
        return nil
    }

    private static func fullPath(ofTarget target: String, ofLinkAt path: String) -> String {
        target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target
    }

    private static func blobName(atTarget target: String, ofLinkAt path: String, modelsRootPath: String) -> String? {
        let fullTarget = fullPath(ofTarget: target, ofLinkAt: path)
        let name = (fullTarget as NSString).lastPathComponent
        guard name != "..", let blobs = try? fileStatus(modelsRootPath + "/blobs", followLinks: true),
              let folder = try? fileStatus((fullTarget as NSString).deletingLastPathComponent, followLinks: true),
              FileIdentity(folder) == FileIdentity(blobs) else { return nil }
        return name
    }

    /// The target that Ollama gives a link to a blob. It is relative, so it also works in another models folder.
    private static func linkTarget(toBlob blobName: String, from relativePath: String) -> String {
        String(repeating: "../", count: relativePath.split(separator: "/").count - 1) + "blobs/" + blobName
    }

    /// The target for `link`, a link to a blob, in the models folder at `modelsRootPath`. The link's folder must exist.
    static func linkTarget(for link: SymlinkRecord, modelsRootPath: String) -> String {
        let blob = (link.target as NSString).lastPathComponent
        let target = linkTarget(toBlob: blob, from: link.linkPath)
        // A relative target leads elsewhere if the link's folder is itself a link.
        let path = modelsRootPath + "/" + link.linkPath
        return blobName(atTarget: target, ofLinkAt: path, modelsRootPath: modelsRootPath) == nil
            ? modelsRootPath + "/blobs/" + blob : target
    }

    /// The manifests that a scan lists: files, and links to blobs.
    private static func manifestEntries(
        in rootURL: URL, seenFolders: inout Set<FileIdentity>, place: (String) -> PlaceIdentity?
    ) -> [OllamaManifestEntry] {
        manifestPaths(in: rootURL.path, seenFolders: &seenFolders, onUnreadable: { _ in }).compactMap { path in
            let relativePath = String(path.dropFirst(rootURL.path.count + 1))
            let linkedBlob = linkedBlobName(at: path, modelsRootPath: rootURL.path)
            let isFile = (try? fileStatus(path, followLinks: false)).map { $0.st_mode & S_IFMT == S_IFREG } ?? false
            guard linkedBlob != nil || isFile else { return nil }
            // Canonical, like the paths of the blobs.
            let url = PathHelpers.url(ofItemAt: path, place: place)
            let folder = PathHelpers.followingLinks(url.deletingLastPathComponent(), place: place) ?? url.deletingLastPathComponent()
            return OllamaManifestEntry(
                url: folder.appendingPathComponent(url.lastPathComponent), relativePath: relativePath,
                linkTarget: linkedBlob.map { linkTarget(toBlob: $0, from: relativePath) }
            )
        }
    }

    /// The manifests that the model with a manifest at `relativePath` has now, relative to the models folder, including links
    /// to blobs that are gone. Calls `onUnreadable` with each path that can't be read where the model may have another one, such
    /// as that of a folder that can't be opened.
    static func manifestPaths(
        ofModelAt relativePath: String, in modelsRootPath: String, onUnreadable: (String) -> Void = { _ in }
    ) -> [String] {
        let rootPath = PathHelpers.url(ofItemAt: modelsRootPath).path
        let name = OllamaModelName(manifestPath: relativePath)
        func relative(_ path: String) -> String { String(path.dropFirst(rootPath.count + 1)) }
        var seenFolders: Set<FileIdentity> = []
        let listed = manifestPaths(in: rootPath, seenFolders: &seenFolders, onUnreadable: { item in
            let path = relative(item.path)
            // If a folder can't be listed but can be searched, the lookups below tell whether the manifest is there.
            if name.canHaveManifest(atOrIn: path), access(item.path, X_OK) != 0 { onUnreadable(path) }
        }).map(relative).filter { OllamaModelName(manifestPath: $0) == name }.sorted()
        // Listing misses those in a folder that can't be listed, and those with a name in other case on a volume that ignores
        // case. Ollama finds them by their path.
        let listedPlaces = Set(listed.compactMap { try? PlaceIdentity(rootPath + "/" + $0) })
        return listed + name.usualManifestPaths.filter { path in
            let fullPath = rootPath + "/" + path
            do {
                return try !listedPlaces.contains(PlaceIdentity(fullPath)) && !PathHelpers.isDirectory(at: PathHelpers.url(ofItemAt: fullPath))
            } catch let error as POSIXError where [.ENOENT, .ENOTDIR, .ENAMETOOLONG].contains(error.code) {
                return false // There is certainly nothing.
            } catch {
                onUnreadable(path)
                return false
            }
        }
    }

    public static func blobFileName(fromDigest digest: String) -> String {
        digest.replacingOccurrences(of: ":", with: "-")
    }

    public static func formatDisplayName(fromManifestRelativePath relPath: String) -> String {
        // Typical layout: registry.ollama.ai/library/llama3.3/70b
        let parts = relPath.split(separator: "/").map(String.init)
        guard parts.count >= 4 else { return relPath }
        let registry = parts[0]
        let namespace = parts[1]
        let model = parts[2]
        let tag = parts[3...].joined(separator: "/")
        if registry == "registry.ollama.ai" && namespace == "library" {
            return "\(model):\(tag)"
        }
        if registry == "registry.ollama.ai" {
            return "\(namespace)/\(model):\(tag)"
        }
        return "\(registry)/\(namespace)/\(model):\(tag)"
    }
}
