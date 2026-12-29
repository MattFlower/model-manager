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
    /// Ollama can move a model from `manifests` to `manifests-v2`. The ID stays the same, so that its archive does too. It does
    /// change if the model was in `manifests/ollama.com`, where a link doesn't tell that it was. Older archives have that path
    /// in their ID.
    static func pathInID(ofManifestAt manifestPath: String) -> String {
        // In any case, because most disks ignore it, and the path can be from an edited archive.
        guard manifestPath.lowercased().hasPrefix(manifestsV2Folder + "/") else { return manifestPath }
        return OllamaModelName(manifestPath: manifestPath).defaultManifestPath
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
