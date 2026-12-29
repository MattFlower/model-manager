import Foundation

/// Tells which models of a selection can't each be archived, because removing one from this Mac takes files of another with
/// it. Scan locations can be inside each other, so two models can list the same files. An Ollama model, for example, is also
/// a part of the custom folder's model that has the whole Ollama folder in it.
///
/// Files in a store that several models can use don't count if all the models use them from there, because cleanup keeps those
/// until the last of the models is removed.
///
/// Models are given by their positions in the selection.
struct OverlappingModels {
    /// The models that can be archived one after the other.
    private(set) var separate: [Int]
    /// Those that a model in `separate` has all files of, by that model. Its archive holds them too.
    private(set) var parts: [Int: [Int]] = [:]
    /// Those that have only some files in common with another model, which is archived instead.
    private(set) var conflicts: [(model: Int, other: Int)] = []

    init(among models: [LocalModel]) {
        separate = Array(models.indices)
        guard models.count > 1 else { return }

        // If two models have the same files, or neither has all files of the other, the first one here is archived. That's the
        // one whose provider knows more about it, as for two locations with the same path. From here on, a model is given by
        // its position in `ranked`.
        let ranked = models.indices.sorted { (models[$0].providerId.specificityRank, $0) < (models[$1].providerId.specificityRank, $1) }
        let contents = ranked.map { Contents(models[$0]) }
        var containers: [Int: Set<Int>] = [:]
        var earlierConflicts: [Int: Set<Int>] = [:]
        for (first, others) in Self.overlaps(among: contents) {
            for second in others {
                if contents[first].hasAllFiles(of: contents[second]) {
                    containers[second, default: []].insert(first)
                } else if contents[second].hasAllFiles(of: contents[first]) {
                    containers[first, default: []].insert(second)
                } else {
                    earlierConflicts[second, default: []].insert(first)
                }
            }
        }

        // The parts of a model that isn't archived have to be archived by themselves, so look again after leaving one out.
        var candidates = Array(contents.indices)
        var outermost = candidates
        while true {
            outermost = candidates.filter { containers[$0]?.isDisjoint(with: candidates) ?? true }
            let conflict = outermost.lazy.compactMap { model in
                outermost.first { earlierConflicts[model]?.contains($0) == true }.map { (model: model, other: $0) }
            }.first
            guard let conflict else { break }
            candidates.removeAll { $0 == conflict.model }
            conflicts.append((ranked[conflict.model], ranked[conflict.other]))
        }
        separate = outermost.map { ranked[$0] }.sorted()
        for model in candidates {
            if let container = outermost.first(where: { containers[model]?.contains($0) == true }) {
                parts[ranked[container], default: []].append(ranked[model])
            }
        }
    }

    /// The pairs of models where removing one takes something of the other: for each model, those that come after it.
    private static func overlaps(among contents: [Contents]) -> [Int: Set<Int>] {
        var modelsByRemovedItem: [Data: [Int]] = [:]
        for (index, content) in contents.enumerated() {
            for item in content.removedItems { modelsByRemovedItem[item, default: []].append(index) }
        }
        var overlaps: [Int: Set<Int>] = [:]
        for (index, content) in contents.enumerated() {
            for other in content.places.compactMap({ modelsByRemovedItem[$0] }).joined() where other != index {
                overlaps[min(index, other), default: []].insert(max(index, other))
            }
        }
        return overlaps
    }

    /// Where a model is and what it consists of. Paths are in UTF-8, because some volumes can hold two names that are equal as
    /// strings but not as bytes.
    private struct Contents {
        /// Its folder or only file, or an Ollama model's main manifest.
        let path: Data
        /// The files that an archive of the model holds.
        let files: Set<Data>
        /// Where the model has links, including those to files in Hugging Face's shared store. An archive holds those files
        /// instead of the links.
        let links: Set<Data>
        /// What cleanup of the model removes with everything in it, whether or not the scan listed that: what is at `path`, and
        /// an Ollama model's other manifests. Files in a store that several models can use aren't here, because cleanup keeps
        /// them while another model needs them.
        let removedItems: Set<Data>
        /// The folders of the links that lead from the hub to a Hugging Face repo that is stored elsewhere. Cleanup of the repo
        /// needs those links, but an archive doesn't hold them.
        let linkFolders: Set<Data>

        init(_ model: LocalModel) {
            func paths(_ files: [ModelFileRecord]) -> Set<Data> { Set(files.compactMap(\.absolutePath).map { Data($0.utf8) }) }
            guard model.providerId == .ollama else {
                let path = PathHelpers.canonicalFolder(URL(fileURLWithPath: model.fullPath)).path
                self.path = Data(path.utf8)
                let storeFiles = model.files.filter(model.isInSharedStore)
                files = paths(model.files.filter { !model.isInSharedStore($0) }).union(storeFiles.compactMap(\.absolutePath).map {
                    // The hub's `blobs` can be a link, and a scan doesn't follow that.
                    let url = URL(fileURLWithPath: $0)
                    let folder = PathHelpers.canonicalFolder(url.deletingLastPathComponent())
                    return Data(folder.appendingPathComponent(url.lastPathComponent).path.utf8)
                })
                removedItems = [self.path]
                let folders = model.providerId == .huggingFace
                    ? PathHelpers.foldersNeeded(toFollow: model.huggingFaceRepoEntryURL.path) : []
                linkFolders = Set(folders.map { Data(PathHelpers.canonicalFolder(URL(fileURLWithPath: $0)).path.utf8) })
                links = Set((model.symlinks.map(\.linkPath) + storeFiles.map(\.relativePath)).map { Data("\(path)/\($0)".utf8) })
                return
            }
            // The paths of manifests and blobs are canonical already. A manifest can be a link itself, which isn't to be followed.
            files = paths(model.files)
            path = Data(model.fullPath.utf8)
            links = Set(model.symlinks.map { link in
                let url = URL(fileURLWithPath: model.rootPath).appendingPathComponent(link.linkPath)
                let folder = PathHelpers.canonicalFolder(url.deletingLastPathComponent())
                return Data(folder.appendingPathComponent(url.lastPathComponent).path.utf8)
            })
            removedItems = paths(model.files.filter { !model.isInSharedStore($0) }).union(links)
            linkFolders = []
        }

        /// The path of everything that archiving the model needs, and of every folder around that.
        var places: Set<Data> {
            var places: Set<Data> = []
            for item in files.union(links).union([path]).union(linkFolders) {
                var place = item
                while !place.isEmpty, places.insert(place).inserted {
                    place = Data(place.prefix(upTo: place.lastIndex(of: UInt8(ascii: "/")) ?? place.startIndex))
                }
            }
            return places
        }

        /// Whether an archive of this model holds everything that one of `other` would.
        func hasAllFiles(of other: Contents) -> Bool {
            let isAround = other.path == path || other.path.starts(with: path + [UInt8(ascii: "/")])
            return isAround && other.files.isSubset(of: files) && other.links.isSubset(of: links)
        }
    }
}
