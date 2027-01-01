import Foundation

/// Which model a manifest in an Ollama models folder belongs to.
///
/// Older Ollama versions keep manifests as files in `manifests`. Current ones use `manifests-v2`, where each is a link to a
/// file in `blobs/`, and may write a pulled model to both folders. To Ollama those are one model, and so they are here.
struct OllamaModelName: Hashable {
    static let manifestsFolder = "manifests"
    static let manifestsV2Folder = "manifests-v2"

    /// The registry's name in `manifests` and in `manifests-v2`. Ollama accepts either in both folders.
    private static let defaultHosts = ["registry.ollama.ai", "ollama.com"]

    /// Where the model's manifest is in `manifests`, relative to that folder, such as `registry.ollama.ai/library/llama3/8b`.
    let path: String
    /// Set only for a file that isn't where Ollama looks for manifests, so that it counts as a model of its own.
    private let folder: String?

    /// `manifestPath` is relative to the models folder.
    init(manifestPath: String) {
        var parts = manifestPath.split(separator: "/").map(String.init)
        let folder = parts.isEmpty ? "" : parts.removeFirst()
        guard parts.count == 4 else {
            path = parts.joined(separator: "/")
            self.folder = folder
            return
        }
        // `manifests-v2` can't have ":" in the name of a folder, because of Windows.
        let host = parts[0].replacingOccurrences(of: "%3A", with: ":", options: .caseInsensitive)
        parts[0] = Self.isDefaultHost(host) ? Self.defaultHosts[0] : host
        path = parts.joined(separator: "/")
        self.folder = nil
    }

    private static func isDefaultHost(_ host: String) -> Bool {
        defaultHosts.contains { $0.caseInsensitiveCompare(host) == .orderedSame }
    }

    /// The path that Ollama gives the model's manifest in `manifests`, relative to the models folder.
    var defaultManifestPath: String { "\(folder ?? Self.manifestsFolder)/\(path)" }

    /// The path that a model's ID has for the manifest at `manifestPath`. Both are relative to the models folder.
    ///
    /// It's the same for every place where Ollama looks for the model's manifest, so that its archive still matches if Ollama
    /// moves it, such as from `manifests/ollama.com` to `manifests-v2`.
    static func pathInID(ofManifestAt manifestPath: String) -> String {
        guard isPath(manifestPath, in: manifestsFolder) || isPath(manifestPath, in: manifestsV2Folder) else { return manifestPath }
        return OllamaModelName(manifestPath: manifestPath).defaultManifestPath
    }

    /// `pathInID` as in app versions before MM-54. They take every path in `manifests` as it is, so to them the models in
    /// `manifests/ollama.com` aren't the ones in `manifests/registry.ollama.ai`.
    static func pathInIDOfOlderVersions(ofManifestAt manifestPath: String) -> String {
        isPath(manifestPath, in: manifestsV2Folder) ? pathInID(ofManifestAt: manifestPath) : manifestPath
    }

    /// False if only the case differs, because some disks have another folder there, where Ollama doesn't look. Only an edited
    /// archive can have such a path, and with the ID of the model in `folder`, archiving that one would delete it.
    private static func isPath(_ path: String, in folder: String) -> Bool { path.hasPrefix(folder + "/") }

    /// Whether a manifest of the model could be at `path`, or in it if that is a folder. `path` is relative to the models folder
    /// and is or is in a folder for manifests.
    func canHaveManifest(atOrIn path: String) -> Bool {
        let parts = path.split(separator: "/")
        let rest = self.path.split(separator: "/").dropFirst(parts.count - 1)
        return OllamaModelName(manifestPath: (parts + rest).joined(separator: "/")) == self
    }

    /// Whether Ollama uses the manifest at `path` rather than the one at `otherPath`, if a model has both. The paths are
    /// relative to the models folder.
    static func isPreferred(_ path: String, to otherPath: String) -> Bool {
        func rank(_ path: String) -> Int {
            let host = path.split(separator: "/").dropFirst().first.map(String.init) ?? ""
            // The name that current versions give the registry in this folder.
            let isUsualHost = host.caseInsensitiveCompare(defaultHosts[isPath(path, in: manifestsV2Folder) ? 1 : 0]) == .orderedSame
            return (isPath(path, in: manifestsV2Folder) ? 0 : 2) + (isUsualHost ? 0 : 1)
        }
        return (rank(path), path) < (rank(otherPath), otherPath)
    }

    /// Where Ollama looks for the model's manifest, relative to the models folder. Empty if it doesn't look for one with this
    /// name. The name can be from a damaged archive, so these never lead out of the folders for manifests.
    var usualManifestPaths: [String] {
        guard folder == nil, !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return [] }
        let host = String(path.prefix { $0 != "/" })
        let rest = path.dropFirst(host.count)
        var hosts = Self.isDefaultHost(host) ? Self.defaultHosts : [host]
        if host.contains(":") { hosts.append(host.replacingOccurrences(of: ":", with: "%3A")) }
        return [Self.manifestsFolder, Self.manifestsV2Folder].flatMap { folder in hosts.map { "\(folder)/\($0)\(rest)" } }
    }
}
