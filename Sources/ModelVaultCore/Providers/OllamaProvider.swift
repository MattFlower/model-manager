import Foundation

private struct OllamaManifestDocument: Decodable {
    struct Descriptor: Decodable {
        let mediaType: String?
        let digest: String
        let size: Int64?
    }
    let config: Descriptor?
    let layers: [Descriptor]?
    /// Ollama always writes this field, but it can be null or empty, such as for a cloud model.
    let hasLayersField: Bool

    private enum CodingKeys: String, CodingKey { case config, layers }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        config = try fields.decodeIfPresent(Descriptor.self, forKey: .config)
        layers = try fields.decodeIfPresent([Descriptor].self, forKey: .layers)
        hasLayersField = fields.contains(.layers)
    }
}

/// A manifest, or a folder of manifests, that can't be read. Its models might use any of the files in `blobs/`.
struct UnreadableOllamaManifest: LocalizedError {
    let path: String

    var errorDescription: String? { "\(MessageText.singleLine(path)) can't be read." }
}

public struct OllamaProvider: ModelProvider {
    public let id: ProviderID = .ollama
    public let displayName = "Ollama"
    public let runningProcessNames = ["ollama", "Ollama"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        var candidates: [(path: String, label: String, source: String)] = []
        if let custom = env.envVars["OLLAMA_MODELS"], !custom.isEmpty {
            candidates.append((env.expand(custom), "Ollama Models (env)", "env:OLLAMA_MODELS"))
        }
        candidates.append((env.expand("~/.ollama/models"), "Ollama Models", "default"))
        return dedupeExistingDirectories(candidates, providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasExecutable(named: ["ollama"]) || env.hasAppBundle(named: ["Ollama.app"]) {
            return .installed
        }
        return .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root.path)
        let manifestsRoot = rootURL.appendingPathComponent("manifests")
        // Canonical, so that a scan of a folder around this one lists the blobs under the same paths.
        let blobsRoot = PathHelpers.canonicalFolder(rootURL.appendingPathComponent("blobs"))

        guard PathHelpers.isDirectory(at: manifestsRoot) else {
            return []
        }

        // Step 1: Discover all manifest files and parse their blob references
        struct ParsedManifest {
            let manifestURL: URL
            let manifestRelToRoot: String // e.g. manifests/registry.ollama.ai/library/llama3/latest
            let displayName: String       // e.g. llama3:latest or user/model:tag
            let digests: [String]         // normalized blob filenames "sha256-<hex>"
        }

        var parsed: [ParsedManifest] = []
        var globalBlobRefCounts: [String: Int] = [:]

        let manifestURLs = Self.collectRegularFiles(under: manifestsRoot)

        for fileURL in manifestURLs {
            guard !PathHelpers.isIgnoredSystemFile(name: fileURL.lastPathComponent) else {
                continue
            }

            guard let data = try? Data(contentsOf: fileURL),
                  let doc = try? JSONDecoder().decode(OllamaManifestDocument.self, from: data) else {
                continue
            }

            var rawDigests: [String] = []
            if let cfg = doc.config?.digest { rawDigests.append(cfg) }
            if let layers = doc.layers {
                rawDigests.append(contentsOf: layers.map(\.digest))
            }

            let normalizedDigests = Array(Set(rawDigests.map(Self.blobFileName(fromDigest:)))).sorted()
            for digest in normalizedDigests {
                globalBlobRefCounts[digest, default: 0] += 1
            }

            let relToRoot = PathHelpers.relativePath(of: fileURL, under: rootURL)
            let relToManifests = PathHelpers.relativePath(of: fileURL, under: manifestsRoot)
            let display = Self.formatDisplayName(fromManifestRelativePath: relToManifests)

            parsed.append(ParsedManifest(
                manifestURL: fileURL,
                manifestRelToRoot: relToRoot,
                displayName: display,
                digests: normalizedDigests
            ))
        }

        // Step 2: Build LocalModel entries with accurate exclusive vs shared blob accounting
        var models: [LocalModel] = []
        for item in parsed {
            var files: [ModelFileRecord] = []
            var totalBytes: Int64 = 0
            var allocatedBytes: Int64 = 0
            var latestMod: Date?
            var latestAcc: Date?
            var missingBlob = false

            // Manifest file itself
            let manifest = PathHelpers.fileRecord(at: item.manifestURL, relativePath: item.manifestRelToRoot)
            files.append(manifest)
            totalBytes += manifest.sizeBytes
            allocatedBytes += manifest.allocatedBytes
            latestMod = manifest.modifiedAt
            latestAcc = manifest.accessedAt

            // Referenced blobs
            for blobName in item.digests {
                let blobURL = blobsRoot.appendingPathComponent(blobName)
                guard fm.fileExists(atPath: blobURL.path) else {
                    missingBlob = true
                    continue
                }
                let bAttrs = PathHelpers.fileAttributes(at: blobURL)
                let refCount = globalBlobRefCounts[blobName] ?? 1
                let hardLinkID = PathHelpers.hardLinkID(ofFileAt: blobURL)
                let expectedSHA = blobName.hasPrefix("sha256-") ? String(blobName.dropFirst("sha256-".count)) : nil

                files.append(ModelFileRecord(
                    relativePath: "blobs/\(blobName)",
                    absolutePath: blobURL.path,
                    sizeBytes: bAttrs.size,
                    allocatedBytes: bAttrs.allocated,
                    sha256: expectedSHA,
                    modifiedAt: bAttrs.modified,
                    accessedAt: bAttrs.accessed,
                    isSharedBlob: refCount > 1 || hardLinkID != nil,
                    hardLinkID: hardLinkID
                ))

                totalBytes += bAttrs.size
                allocatedBytes += bAttrs.allocated
                if let m = bAttrs.modified, (latestMod == nil || m > latestMod!) { latestMod = m }
                if let a = bAttrs.accessed, (latestAcc == nil || a > latestAcc!) { latestAcc = a }
            }

            var meta = MetadataSniffer.sniff(
                name: item.displayName,
                files: files,
                defaultCategory: "Ollama Model",
                hostName: env.hostName
            )
            meta.format = meta.format ?? "Ollama GGUF"
            meta.ollamaManifestRelativePath = item.manifestRelToRoot

            models.append(LocalModel(
                providerId: .ollama,
                displayName: item.displayName,
                rootPath: root.path,
                relativePath: item.manifestRelToRoot,
                fullPath: item.manifestURL.path,
                totalBytes: totalBytes,
                allocatedBytes: allocatedBytes,
                fileCount: files.count,
                files: files,
                symlinks: [],
                ollamaBlobDigests: item.digests,
                modifiedAt: latestMod,
                accessedAt: latestAcc,
                metadata: meta,
                installStatus: installStatus,
                hasIncompleteFiles: missingBlob
            ))
        }

        return models
    }

    /// Re-computes live local blob reference counts directly from disk (never relies on stale UI state before deleting blobs!).
    /// Keyed by blob name and without hard links, so these can't be used as `ScanResult.sharedBlobRefCounts`.
    /// Throws if any manifest can't be read, because that model might use any blob.
    public static func liveLocalBlobRefCounts(in modelsRootPath: String) throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for path in try manifestPaths(in: modelsRootPath) {
            guard let names = blobNames(inManifestAt: URL(fileURLWithPath: path)) else {
                throw UnreadableOllamaManifest(path: path)
            }
            for name in names { counts[name, default: 0] += 1 }
        }
        return counts
    }

    /// Everything in the `manifests` folder that isn't a folder. Follows links to folders, as Ollama does. Leaves out names
    /// that start with a dot, because a model's name can't. Throws if any folder can't be read.
    private static func manifestPaths(in modelsRootPath: String) throws -> [String] {
        var manifests: [String] = []
        var itemsToVisit = [URL(fileURLWithPath: modelsRootPath).appendingPathComponent("manifests").path]
        var seenFolders: Set<FileIdentity> = [] // Links can form loops.
        while let path = itemsToVisit.popLast() {
            do {
                let item = try fileStatus(path, followLinks: true)
                guard item.st_mode & S_IFMT == S_IFDIR else {
                    manifests.append(path)
                    continue
                }
                guard seenFolders.insert(FileIdentity(item)).inserted else { continue }
                let names = try FileManager.default.contentsOfDirectory(atPath: path).filter { !$0.hasPrefix(".") }
                itemsToVisit += names.map { path + "/" + $0 }
            } catch {
                throw UnreadableOllamaManifest(path: path)
            }
        }
        return manifests
    }

    /// The blobs that a model's manifest uses now, or nil if it can't be read. One that lacks something that Ollama always
    /// writes is damaged or in a format that isn't known here, so it counts as unreadable too.
    static func blobNames(inManifestAt url: URL) -> Set<String>? {
        // Reading something else, such as a named pipe, may never end.
        guard let file = try? fileStatus(url.path, followLinks: true), file.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(OllamaManifestDocument.self, from: data),
              let config = doc.config, doc.hasLayersField else { return nil }
        let names = ([config] + (doc.layers ?? [])).map { blobFileName(fromDigest: $0.digest) }
        guard names.allSatisfy({ $0.wholeMatch(of: #/sha256-[0-9A-Fa-f]{64}/#) != nil }) else { return nil }
        return Set(names)
    }

    private static func collectRegularFiles(under directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
               values.isRegularFile == true {
                urls.append(fileURL)
            }
        }
        return urls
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
