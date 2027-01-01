import Darwin
import Foundation

/// Recognises a folder on a network share, whichever mount of the share its path goes through. The system gives each mount
/// its own device number and path, so `FileIdentity` and `realpath` don't.
enum NetworkFolderIdentity: Hashable {
    /// What is mounted, such as `//user@server/share`, and the folder's path in it. Two mounts can name a share differently,
    /// such as by the server's name and by its address.
    case place(source: String, path: [Substring])
    /// The number that the server gave the folder, and when it was created, because other shares can use the same number.
    /// Servers can leave these out, or have new numbers for each mount.
    case file(inode: ino_t, createdSeconds: Int, createdNanoseconds: Int)

    /// The identities of the folder at `path`, in which links have been followed: see `PathHelpers.canonicalFolder`. Two
    /// paths are the same folder if they have any in common. Empty if it's on a local disk, which can't be mounted twice, but
    /// can be a copy of another with the same numbers and dates, or if nothing is there.
    static func identities(ofFolderAt path: String) -> Set<NetworkFolderIdentity> {
        var volume = statfs()
        guard statfs(path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) == 0,
              let info = try? fileStatus(path, followLinks: true) else { return [] }
        return identities(
            path: path, mountPoint: string(volume.f_mntonname), source: string(volume.f_mntfromname), info: info
        )
    }

    static func identities(path: String, mountPoint: String, source: String, info: stat) -> Set<NetworkFolderIdentity> {
        var found: Set<NetworkFolderIdentity> = []
        let parts = PathHelpers.components(path), mountParts = PathHelpers.components(mountPoint)
        if !source.isEmpty, parts.starts(with: mountParts) {
            found.insert(.place(source: source, path: Array(parts.dropFirst(mountParts.count))))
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

    /// A C string in a field of fixed size.
    private static func string<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
