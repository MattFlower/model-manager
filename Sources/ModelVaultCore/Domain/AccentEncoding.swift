import Foundation

/// A path can have an accent as part of its letter (`é` as one character) or after it (`e` and an accent). `==` on strings
/// ignores the difference, and so do a Mac's own disks, but some network shares can hold two items whose paths differ only in
/// that. These functions ask the disk. `place` is there for tests, because no volume that macOS can create holds both.
extension PathHelpers {
    static func place(ofItemAt path: String) -> PlaceIdentity? { try? PlaceIdentity(path) }

    /// The path that `FileManager` opens if it gets the absolute path `path`: with each accent after its letter. Unlike `==` on
    /// strings, this keeps letters apart that only look the same, such as a K and the sign for kelvin.
    static func pathOpenedByFileManager(_ path: String) -> String {
        path.utf8.allSatisfy { $0 < 0x80 } ? path : URL(fileURLWithPath: path, isDirectory: false).path
    }

    /// Whether `path` leads to the same item however its accents are encoded. False if nothing is there, or if there is only one
    /// way to encode them.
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
}
