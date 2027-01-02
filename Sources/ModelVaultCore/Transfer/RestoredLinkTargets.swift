import Foundation

/// The targets for the links of a model that is being restored. `FileManager` puts each accent in a path after its letter, so the
/// model's folder and what is in it get such names, however they are encoded in a link that leads there. On a volume that tells
/// the encodings apart, those names must be changed in the link's target too. All others stay as archived, because the other
/// encoding can be the name of another file. Pre-flight uses these targets too, to check what the links will lead to.
struct RestoredLinkTargets {
    /// The names in the path of the model's folder, none of which is that of a link.
    private let model: [Substring]
    /// Whether names that differ only in case are the same in the model.
    private let ignoresCase: Bool
    /// The archived targets, by the names in the path of each link in the model, as `comparable` returns them.
    private var targets: [[String]: String] = [:]

    /// `modelURL` is where the model goes, with all links in its path followed.
    init(modelURL: URL, links: [SymlinkRecord]) {
        model = PathHelpers.componentsResolvedByName(modelURL.path)
        var folder = modelURL.deletingLastPathComponent()
        while folder.path != "/", !PathHelpers.itemExists(at: folder.path) { folder.deleteLastPathComponent() }
        // Of a link, this would be the value of the volume with the link.
        let volume = try? PathHelpers.canonicalFolder(folder).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        ignoresCase = volume?.volumeSupportsCaseSensitiveNames != true
        // Of two links with the same path, restoring keeps the last one.
        for link in links { targets[comparable(PathHelpers.componentsResolvedByName(link.linkPath))] = link.target }
    }

    func target(of link: SymlinkRecord) -> String {
        var linksFollowed = 0
        let folder = model + PathHelpers.componentsResolvedByName(link.linkPath).dropLast()
        return follow(link.target, from: folder, linksFollowed: &linksFollowed).target
    }

    /// `target` with the names that it must have once the model is restored, and where it then leads from `folder`. Follows other
    /// links on the way, because a name after one that leads out of the model isn't in the model.
    private func follow(
        _ target: String, from folder: [Substring], linksFollowed: inout Int
    ) -> (target: String, location: [Substring]) {
        var location = PathHelpers.isAbsolute(target) ? [] : folder
        var names = target.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(Substring.init)
        var isOnWayToModel = false // If so, all names up to the model are known to be those in its path.
        for (index, name) in names.enumerated() where !name.isEmpty && name != "." {
            if name == ".." {
                _ = location.popLast()
                continue
            }
            let linkTarget: String?
            // By bytes, because another folder's path can differ from the model's only in how an accent is encoded.
            let isOnModelPath = zip(location, model).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
            if isOnModelPath, location.count >= model.count {
                names[index] = Self.nameCreatedByFileManager(name)
                location.append(names[index])
                linkTarget = targets[comparable(location.dropFirst(model.count))]
            } else if isOnModelPath, isOnWayToModel || isGoneButLeadsToModel(names[index...], from: location) {
                names[index] = Self.nameCreatedByFileManager(name)
                location.append(model[location.count])
                isOnWayToModel = location.count < model.count
                linkTarget = nil
            } else if isOnModelPath, isNextFolder(name, onWayToModelFrom: location) {
                location.append(model[location.count])
                linkTarget = nil
            } else {
                location.append(name)
                linkTarget = PathHelpers.linkTarget(at: Self.path(location))
            }
            if let linkTarget, linksFollowed < MAXSYMLINKS {
                linksFollowed += 1
                location = follow(linkTarget, from: location.dropLast(), linksFollowed: &linksFollowed).location
            }
        }
        return (names.joined(separator: "/"), location)
    }

    /// Whether `folder`, which is above the model, has nothing with the first of `names`, but they are the names of the folders
    /// from there to the model. If only some of them are, they belong to something else that is gone.
    private func isGoneButLeadsToModel(_ names: ArraySlice<Substring>, from folder: [Substring]) -> Bool {
        PathHelpers.place(ofItemAt: Self.path(folder + names.prefix(1))) == nil
            && comparable(names.filter { !$0.isEmpty && $0 != "." }).starts(with: comparable(model.dropFirst(folder.count)))
    }

    /// Whether `name` in `folder`, which is above the model, is the model or the next folder above it.
    private func isNextFolder(_ name: Substring, onWayToModelFrom folder: [Substring]) -> Bool {
        guard let place = PathHelpers.place(ofItemAt: Self.path(folder + [name])) else { return false }
        return place == PathHelpers.place(ofItemAt: Self.path(Array(model.prefix(folder.count + 1))))
    }

    private func comparable(_ names: some Sequence<Substring>) -> [String] {
        names.map { ignoresCase ? VaultStore.ignoringCase(String($0)) : String($0) }
    }

    private static func nameCreatedByFileManager(_ name: Substring) -> Substring {
        // By scalar, because a slash and an accent after it are one character.
        Substring(PathHelpers.pathOpenedByFileManager("/" + name).unicodeScalars.dropFirst())
    }

    private static func path(_ names: [Substring]) -> String { "/" + names.joined(separator: "/") }
}
