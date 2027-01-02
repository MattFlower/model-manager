import Darwin
import Foundation

func fileStatus(_ path: String, followLinks: Bool) throws -> stat {
    var info = stat()
    guard (followLinks ? stat(path, &info) : lstat(path, &info)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return info
}

/// Tells whether two paths are the same file, however they are spelled.
struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }

    /// For `ModelFileRecord.hardLinkID`.
    var text: String { "\(device):\(inode)" }
}

/// Tells whether two paths that end in the same name are the same place, however the folders above it are spelled. Hard links
/// to one file in two folders are two places. For a link, that is the place of the link itself.
struct PlaceIdentity: Hashable {
    let folder: FileIdentity
    let item: FileIdentity

    init(_ path: String) throws {
        item = FileIdentity(try fileStatus(path, followLinks: false))
        folder = FileIdentity(try fileStatus((path as NSString).deletingLastPathComponent, followLinks: true))
    }
}

/// What `PathHelpers.walkDirectory` returns, and `LocalModel.unlistedHardLinks`.
typealias ModelFolderWalk = (
    files: [ModelFileRecord], symlinks: [SymlinkRecord], totalBytes: Int64, allocatedBytes: Int64,
    latestModified: Date?, latestAccessed: Date?, hasIncomplete: Bool, unlistedHardLinks: [String: [String]]
)

extension ModelFileRecord {
    /// This file of a scan, recorded as one of several hard links to a file.
    func hardLink(_ hardLinkID: String?, allocatedBytes: Int64, isShared: Bool) -> ModelFileRecord {
        ModelFileRecord(
            relativePath: relativePath,
            absolutePath: absolutePath,
            sizeBytes: sizeBytes,
            allocatedBytes: allocatedBytes,
            sha256: sha256,
            modifiedAt: modifiedAt,
            accessedAt: accessedAt,
            isSharedBlob: isShared,
            hardLinkID: hardLinkID
        )
    }
}

/// Hard links to one file share its disk space, and it stays on disk until the last of them is removed.
extension PathHelpers {
    /// For `ModelFileRecord.hardLinkID`: nil if the file has only one name, or can't be read.
    static func hardLinkID(ofFileAt url: URL) -> String? {
        guard let info = try? fileStatus(url.path, followLinks: false), info.st_nlink > 1 else { return nil }
        return FileIdentity(info).text
    }

    /// The record of a file that belongs to its model by itself, not as part of a folder. A file in a store that several
    /// models can use is always marked as shared.
    static func fileRecord(at url: URL, relativePath: String, isInSharedStore: Bool = false) -> ModelFileRecord {
        let attrs = fileAttributes(at: url)
        let hardLinkID = hardLinkID(ofFileAt: url)
        return ModelFileRecord(
            relativePath: relativePath,
            absolutePath: url.path,
            sizeBytes: attrs.size,
            allocatedBytes: attrs.allocated,
            modifiedAt: attrs.modified,
            accessedAt: attrs.accessed,
            isSharedBlob: isInSharedStore || hardLinkID != nil,
            hardLinkID: hardLinkID
        )
    }

    /// Walks the folder of a model like `walkDirectory`, but counts the disk space of each file in it once, however many
    /// names it has there, and marks files that also have a name outside the folder as shared.
    static func walkModelFolder(
        rootURL: URL, onUnopened: ((URL, any Error) -> Void)? = nil, onUnrecordedLink: ((String) -> Void)? = nil,
        place: (String) -> PlaceIdentity? = place(ofItemAt:)
    ) throws -> ModelFolderWalk {
        let rootURL = scannableFolder(rootURL, place: place)
        let walk = try walkDirectory(rootURL: rootURL, onUnopened: onUnopened, onUnrecordedLink: onUnrecordedLink, place: place)
        var files = walk.files
        var allocatedBytes = walk.allocatedBytes
        var hardLinks: [FileIdentity: (names: Int, indices: [Int])] = [:]
        for (index, file) in files.enumerated() {
            guard let path = file.absolutePath, let info = try? fileStatus(path, followLinks: false), info.st_nlink > 1 else { continue }
            hardLinks[FileIdentity(info), default: (Int(info.st_nlink), [])].indices.append(index)
        }
        let namesInFolder = hardLinkNames(in: rootURL)
        for (identity, (names, indices)) in hardLinks {
            // Compared by number, not by name, because a name may have changed since the walk.
            let isShared = names > max(indices.count, namesInFolder[identity]?.count ?? 0)
            for (position, index) in indices.enumerated() {
                let file = files[index]
                files[index] = file.hardLink(
                    identity.text, allocatedBytes: position == 0 ? file.allocatedBytes : 0, isShared: isShared
                )
                if position > 0 { allocatedBytes -= file.allocatedBytes }
            }
        }

        var unlisted: [String: [String]] = [:]
        for (identity, names) in namesInFolder {
            let listed = Set((hardLinks[identity]?.indices ?? []).map { files[$0].relativePath })
            let others = names.filter { !listed.contains($0) }
            if !others.isEmpty { unlisted[identity.text] = others.map { rootURL.path + "/" + $0 } }
        }
        return (files, walk.symlinks, walk.totalBytes, allocatedBytes, walk.latestModified, walk.latestAccessed, walk.hasIncomplete, unlisted)
    }

    /// The names that each file with several hard links has in `folder`, relative to it, including names that a walk leaves
    /// out. Doesn't use `FileManager`, which leaves out `._` files.
    static func hardLinkNames(in folder: URL) -> [FileIdentity: [String]] {
        let folder = scannableFolder(folder)
        var names: [FileIdentity: [String]] = [:]
        folder.path.withCString { path in
            var roots: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: path), nil]
            guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
            defer { fts_close(tree) }
            while let entry = fts_read(tree) {
                guard Int32(entry.pointee.fts_info) == FTS_F, let info = entry.pointee.fts_statp?.pointee,
                      info.st_nlink > 1 else { continue }
                let name = String(cString: entry.pointee.fts_path).dropFirst(folder.path.count + 1)
                names[FileIdentity(info), default: []].append(String(name))
            }
        }
        return names
    }
}
