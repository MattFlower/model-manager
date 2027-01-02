import Foundation

/// A path can have an accent as part of its letter (`é` as one character) or after it (`e` and an accent). `==` on strings
/// ignores the difference, and so do a Mac's own disks, but some network shares can hold two items whose paths differ only in
/// that. These functions ask the disk. `place` is there for tests, because no volume that macOS can create holds both.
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
    /// it may open another item or none. True if it finds nothing and nothing is there.
    static func isOpenedByFileManager(
        _ path: String, place: (String) -> PlaceIdentity? = place(ofItemAt:)
    ) -> Bool {
        let openedPath = pathOpenedByFileManager(path)
        return openedPath.utf8.elementsEqual(path.utf8) || place(openedPath) == place(path)
    }

    /// The URL of what is at `path`. It is the one that `URL(fileURLWithPath:)` makes, with each accent after its letter, unless
    /// that leads to something else. Then it keeps the path as it is, and so do the URLs that `FileManager` lists in it, but not
    /// those made from it, such as with `appendingPathComponent`: of those, only `path` can be relied on.
    static func url(ofItemAt path: String, place: (String) -> PlaceIdentity? = place(ofItemAt:)) -> URL {
        let absolutePath = isAbsolute(path) ? path : FileManager.default.currentDirectoryPath + "/" + path
        if isOpenedByFileManager(absolutePath, place: place) { return URL(fileURLWithPath: path) }
        return URL(fileURLWithFileSystemRepresentation: absolutePath, isDirectory: false, relativeTo: nil)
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
    /// Adds `path` unless the list has it already.
    public mutating func addPath(_ path: String) {
        if !contains(where: { $0.utf8.elementsEqual(path.utf8) }) { append(path) }
    }

    public mutating func removePaths(_ paths: [String]) {
        let removed = Set(paths.map { Data($0.utf8) })
        removeAll { removed.contains(Data($0.utf8)) }
    }
}
