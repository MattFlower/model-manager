import Darwin
import Foundation

/// A network share, or a folder of one, that is mounted.
struct NetworkMount {
    let path: String
    /// Such as `//user@server/share/folder` or `server:/share/folder`.
    let source: String

    /// The names in `source`: the server's, and those of the folders on the way to the one that is mounted.
    var sourceComponents: [String] {
        // Sources that are URLs have names with `%20` and the like.
        let isURL = source.hasPrefix("//") || source.contains("://")
        return PathHelpers.components(source).map { isURL ? $0.removingPercentEncoding ?? String($0) : String($0) }
    }
}

/// Recognises a folder on a network share, whichever mount of the share its path goes through. The system gives each mount
/// its own device number and path, so `FileIdentity` and `realpath` don't.
enum NetworkFolderIdentity: Hashable {
    /// What is mounted, such as `//user@server/share`, and the folder's path in it. Two mounts can name a share differently,
    /// such as by the server's name and by its address. The names in the path are in UTF-8, because some shares can hold two
    /// whose names are equal as strings but not as bytes.
    case place(source: String, path: [Data])
    /// The number that the server gave the folder, and when it was created, because other shares can use the same number.
    /// Servers can leave these out, or have new numbers for each mount.
    case file(inode: ino_t, createdSeconds: Int, createdNanoseconds: Int)

    /// The identities of the folder at `path`, in which links have been followed: see `PathHelpers.canonicalFolder`. Two
    /// paths are the same folder if they have any in common. Empty if it's on a local disk, which can't be mounted twice, but
    /// can be a copy of another with the same numbers and dates, or if nothing is there.
    static func identities(ofFolderAt path: String) -> Set<NetworkFolderIdentity> {
        var volume = statfs()
        guard statfs(path, &volume) == 0, isOnNetwork(volume),
              let info = try? fileStatus(path, followLinks: true) else { return [] }
        return identities(
            path: path, mountPoint: string(volume.f_mntonname), source: string(volume.f_mntfromname), info: info
        )
    }

    static func identities(path: String, mountPoint: String, source: String, info: stat) -> Set<NetworkFolderIdentity> {
        var found: Set<NetworkFolderIdentity> = []
        let parts = PathHelpers.components(path), mountParts = PathHelpers.components(mountPoint)
        if !source.isEmpty, parts.starts(with: mountParts) {
            found.insert(.place(source: source, path: parts.dropFirst(mountParts.count).map { Data($0.utf8) }))
        }
        if info.st_birthtimespec.tv_sec > 0 {
            found.insert(.file(
                inode: info.st_ino,
                createdSeconds: info.st_birthtimespec.tv_sec,
                createdNanoseconds: info.st_birthtimespec.tv_nsec
            ))
        }
        return found
    }

    /// The names on the way to the folder from the server on, in UTF-8, whichever folder of the share is mounted. Nil if this
    /// isn't a place.
    var pathFromServer: [Data]? {
        guard case .place(let source, let path) = self else { return nil }
        return NetworkMount(path: "", source: source).sourceComponents.map { Data($0.utf8) } + path
    }

    /// The network shares that are mounted now.
    static func mounts() -> [NetworkMount] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        // With room for some that are mounted in the meantime.
        var volumes = Array(repeating: statfs(), count: Int(count) + 8)
        let found = getfsstat(&volumes, Int32(volumes.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        return volumes.prefix(Int(max(0, found))).filter(isOnNetwork).map {
            NetworkMount(path: string($0.f_mntonname), source: string($0.f_mntfromname))
        }
    }

    private static func isOnNetwork(_ volume: statfs) -> Bool {
        volume.f_flags & UInt32(MNT_LOCAL) == 0
    }

    /// A C string in a field of fixed size.
    private static func string<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
