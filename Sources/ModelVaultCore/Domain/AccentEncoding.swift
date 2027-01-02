import Foundation

/// A path can have an accent as part of its letter (`é` as one character) or after it (`e` and an accent). `==` on strings
/// ignores the difference, and so do a Mac's own disks, but some network shares can hold two items whose paths differ only in
/// that. These functions ask the disk. `place` is there for tests, because no volume that macOS can create holds both, except
/// for letters that are newer than its file system.
extension PathHelpers {
    static func place(ofItemAt path: String) -> PlaceIdentity? { try? PlaceIdentity(path) }

    /// The path that `FileManager` opens if it gets the absolute path `path`: with each accent after its letter.
    static func pathOpenedByFileManager(_ path: String) -> String {
        path.utf8.allSatisfy { $0 < 0x80 } ? path : URL(fileURLWithPath: path, isDirectory: false).path
    }

    /// Whether `path` leads to the same item if all of its accents are part of their letters, and if all are after them. False if
    /// nothing is there, or if there is only one way to encode them.
    static func ignoresAccentEncoding(
        at path: String, place: (String) -> PlaceIdentity? = place(ofItemAt:)
    ) -> Bool {
        let encodings = [path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
        if Set(encodings.map { Data($0.utf8) }).count == 1 { return false }
        let places = Set(encodings.map(place))
        return places.count == 1 && !places.contains(nil)
    }

    /// Whether `FileManager` opens what is at `path` if it gets that path. On a volume that tells the encodings of accents apart,
    /// it may open another item or none. If nothing is at either path, the nearest folder above decides, because something new
    /// would go there.
    static func isOpenedByFileManager(
        _ path: String, place: (String) -> PlaceIdentity? = place(ofItemAt:)
    ) -> Bool {
        var path = path
        while true {
            let openedPath = pathOpenedByFileManager(path)
            if openedPath.utf8.elementsEqual(path.utf8) { return true }
            let (openedPlace, ownPlace) = (place(openedPath), place(path))
            if openedPlace != nil || ownPlace != nil { return openedPlace == ownPlace }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    /// What to tell the user instead of revealing the item at `path`, or nil if Finder shows that item. Like `FileManager`, it
    /// can show another one, also if it gets a URL that keeps the path as it is.
    public static func problemRevealingInFinder(_ path: String) -> String? {
        isOpenedByFileManager(path) ? nil : "Finder can't show this model. \(TransferError.accentEncodingProblem(at: path))"
    }

    /// The URL of what is at `path`. It is the one that `URL(fileURLWithPath:)` makes, with each accent after its letter, unless
    /// that leads to something else. Then it keeps the path as it is, and so do the URLs that `FileManager` lists in it, but not
    /// those made from it, such as with `appendingPathComponent`: of those, only `path` can be relied on.
    static func url(ofItemAt path: String, place: (String) -> PlaceIdentity? = place(ofItemAt:)) -> URL {
        let absolutePath = isAbsolute(path) ? path : FileManager.default.currentDirectoryPath + "/" + path
        if isOpenedByFileManager(absolutePath, place: place) { return URL(fileURLWithPath: path) }
        return URL(fileURLWithFileSystemRepresentation: absolutePath, isDirectory: false, relativeTo: nil)
    }

    /// `url`, or another URL for the same path if `FileManager` would open something else with `url`, as it can with one that was
    /// made with `appendingPathComponent`.
    static func openableURL(_ url: URL) -> URL {
        isOpenedByFileManager(url.path) ? url : self.url(ofItemAt: url.path)
    }

    /// Whether `path` leads to anything. As `fileExists(atPath:)`, which can look at another item whose path only encodes an
    /// accent in another way.
    static func itemExists(at path: String) -> Bool { (try? fileStatus(path, followLinks: true)) != nil }

    /// The names of everything in the folder that `path` leads to. As `contentsOfDirectory(atPath:)`, which can list another
    /// folder whose path only encodes an accent in another way.
    static func namesInFolder(at path: String) throws -> [String] {
        if isOpenedByFileManager(path) { return try FileManager.default.contentsOfDirectory(atPath: path) }
        return try FileManager.default.contentsOfDirectory(at: scannableFolder(url(ofItemAt: path)), includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
    }

    /// What `url` leads to if every link in its path is followed, or nil if nothing is there. As `canonicalFolder`, but also right
    /// if `FileManager` can't open that by its path.
    static func followingLinks(_ url: URL, place: (String) -> PlaceIdentity? = place(ofItemAt:)) -> URL? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return self.url(ofItemAt: String(cString: path), place: place)
    }

    /// The folder to list for a scan of the one at `url`. As `listableFolder`, but also right if `FileManager` can't open what a
    /// link leads to by its path. Only for scans that open nothing but this URL and those listed in it: see `url(ofItemAt:)`.
    static func scannableFolder(_ url: URL, place: (String) -> PlaceIdentity? = place(ofItemAt:)) -> URL {
        isSymlink(at: url) ? followingLinks(url, place: place) ?? url : url
    }

    /// The path in the folder at `rootURL` of an item that was found by listing that folder or those in it.
    /// `relativePath(of:under:)` always encodes accents in the same way, and archives have them like that. But where that path
    /// leads to something else, such as another model or file, this is the path as it is on disk, to tell the two apart.
    static func relativePath(
        ofListed itemURL: URL, under rootURL: URL, place: (String) -> PlaceIdentity? = place(ofItemAt:)
    ) -> String {
        let path = relativePath(of: itemURL, under: rootURL)
        if isOpenedByFileManager(itemURL.path, place: place) { return path }
        let pathOnDisk = components(itemURL.path).suffix(components(path).count).joined(separator: "/")
        return pathOnDisk == path ? pathOnDisk : path
    }

    /// Where the link at `path` says that it leads, or nil if it can't be read whole or isn't valid UTF-8, because a string can't
    /// hold it then. Unlike this, `destinationOfSymbolicLink` can read another link whose path only encodes an accent in another
    /// way, and returns an empty string for a target that isn't valid UTF-8.
    static func linkTarget(at path: String) -> String? {
        var target = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = readlink(path, &target, target.count)
        // A full buffer may hold only the start, and macOS can't make a link with a target that fills it, so not restore it either.
        guard length >= 0, length < target.count else { return nil }
        return String(validating: target.prefix(length).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// `paths` without repeats, and without those that only encode an accent in another way than an earlier one and lead to the
    /// same item, as on a Mac's own disks.
    static func withoutRepeats(_ paths: [String], place: (String) -> PlaceIdentity? = place(ofItemAt:)) -> [String] {
        paths.reduce(into: []) { distinct, path in
            let isRepeat = distinct.contains {
                if $0.utf8.elementsEqual(path.utf8) { return true }
                guard $0 == path, let earlierPlace = place($0) else { return false }
                return earlierPlace == place(path)
            }
            if !isRepeat { distinct.append(path) }
        }
    }
}

/// For lists of paths. These compare in UTF-8, because two folders can have paths that are equal as strings but not as bytes.
extension [String] {
    /// Adds `path` unless the list has it already. Returns whether it was added.
    @discardableResult
    public mutating func addPath(_ path: String) -> Bool {
        if contains(where: { $0.utf8.elementsEqual(path.utf8) }) { return false }
        append(path)
        return true
    }

    public mutating func removePaths(_ paths: [String]) {
        let removed = Set(paths.map { Data($0.utf8) })
        removeAll { removed.contains(Data($0.utf8)) }
    }
}
