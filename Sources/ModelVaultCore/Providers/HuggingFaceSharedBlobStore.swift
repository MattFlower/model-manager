import Darwin
import Foundation

/// Hugging Face's cache-wide shared blob store, used by `huggingface_hub` 1.32 and later.
///
/// Files downloaded through Xet are stored once, at `<hub>/blobs/<xx>/<xet-hash>`, and each repo's
/// `blobs/<etag>` is a symlink to `../../blobs/<xx>/<xet-hash>`. The weights are therefore outside the repo
/// folder, and may belong to several repos. `<xet-hash>.refs` lists the repo blobs that link to a file.
///
/// Layout and deletion rules: https://huggingface.co/docs/hub/local-cache#shared-blob-store
enum HuggingFaceSharedBlobStore {
    /// Walks a `models--<org>--<repo>` folder like `PathHelpers.walkDirectory`, but reports each blob that lives in
    /// the shared store as a file of the repo (read from the store) instead of as a symlink.
    static func walkRepo(
        at repoURL: URL
    ) throws -> (files: [ModelFileRecord], symlinks: [SymlinkRecord], totalBytes: Int64, allocatedBytes: Int64, latestModified: Date?, latestAccessed: Date?, hasIncomplete: Bool) {
        var walk = try PathHelpers.walkDirectory(rootURL: repoURL)
        let hubURL = repoURL.deletingLastPathComponent()
        var remainingLinks: [SymlinkRecord] = []
        var linksByBlob: [URL: [SymlinkRecord]] = [:]

        // Hard links to one file share its disk space, and it stays on disk while it has a name outside the repo.
        // `replaceStoreLinks` makes such files.
        var hardLinks: [FileIdentity: (names: Int, indices: [Int])] = [:]
        for (index, file) in walk.files.enumerated() {
            guard let path = file.absolutePath, let info = try? fileStatus(path, followLinks: false), info.st_nlink > 1 else { continue }
            hardLinks[FileIdentity(info), default: (Int(info.st_nlink), [])].indices.append(index)
        }
        let namesInRepo = hardLinks.isEmpty ? [:] : hardLinkCounts(in: repoURL)
        for (identity, (names, indices)) in hardLinks {
            for (position, index) in indices.enumerated() {
                let file = walk.files[index]
                walk.files[index] = ModelFileRecord(
                    relativePath: file.relativePath,
                    absolutePath: file.absolutePath,
                    sizeBytes: file.sizeBytes,
                    allocatedBytes: position == 0 ? file.allocatedBytes : 0,
                    modifiedAt: file.modifiedAt,
                    accessedAt: file.accessedAt,
                    isSharedBlob: names > max(indices.count, namesInRepo[identity] ?? 0),
                    hardLinkID: identity.text
                )
                if position > 0 { walk.allocatedBytes -= file.allocatedBytes }
            }
        }

        for link in walk.symlinks {
            let linkURL = repoURL.appendingPathComponent(link.linkPath)
            if link.linkPath.hasPrefix("blobs/"), let blobURL = storeBlob(linkedFrom: linkURL, hubURL: hubURL) {
                linksByBlob[blobURL, default: []].append(link)
                continue
            }
            if link.linkPath.hasPrefix("blobs/"), !FileManager.default.fileExists(atPath: linkURL.path) {
                walk.hasIncomplete = true // The stored file is gone, so this repo is missing one of its blobs.
            }
            remainingLinks.append(link)
        }

        for (blobURL, links) in linksByBlob {
            let attrs = PathHelpers.fileAttributes(at: blobURL)
            let isShared = holderCount(of: blobURL) > links.count
            let info = try? fileStatus(blobURL.path, followLinks: false)
            let hardLinkID = info.flatMap { $0.st_nlink > 1 ? FileIdentity($0).text : nil }
            for (index, link) in links.enumerated() {
                walk.files.append(ModelFileRecord(
                    relativePath: link.linkPath,
                    absolutePath: blobURL.path,
                    sizeBytes: attrs.size,
                    allocatedBytes: index == 0 ? attrs.allocated : 0, // One file on disk, however many links.
                    modifiedAt: attrs.modified,
                    accessedAt: attrs.accessed,
                    isSharedBlob: isShared,
                    hardLinkID: hardLinkID
                ))
                walk.totalBytes += attrs.size
            }
            walk.allocatedBytes += attrs.allocated
            walk.latestModified = [walk.latestModified, attrs.modified].compactMap { $0 }.max()
            walk.latestAccessed = [walk.latestAccessed, attrs.accessed].compactMap { $0 }.max()
        }

        walk.files.sort { $0.relativePath < $1.relativePath }
        walk.symlinks = remainingLinks
        return walk
    }

    /// How many names each file with several hard links has in `folder`, including names that a walk leaves out. Doesn't
    /// use `FileManager`, which leaves out `._` files.
    private static func hardLinkCounts(in folder: URL) -> [FileIdentity: Int] {
        var counts: [FileIdentity: Int] = [:]
        folder.path.withCString { path in
            var roots: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: path), nil]
            guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
            defer { fts_close(tree) }
            while let entry = fts_read(tree) {
                guard Int32(entry.pointee.fts_info) == FTS_F, let info = entry.pointee.fts_statp?.pointee,
                      info.st_nlink > 1 else { continue }
                counts[FileIdentity(info), default: 0] += 1
            }
        }
        return counts
    }

    /// The files of a walked repo that live in the shared store rather than in the repo folder.
    static func storeBlobs(in files: [ModelFileRecord], ofRepoAt repoURL: URL) -> Set<URL> {
        let store = repoURL.deletingLastPathComponent().appendingPathComponent("blobs").pathComponents
        return Set(files.compactMap(\.absolutePath).map { URL(fileURLWithPath: $0) }.filter {
            storeEntry($0.pathComponents, in: store) != nil
        })
    }

    /// The shared files of a walked repo that no other repo in the cache and no archive links to, so they may be
    /// deleted with it.
    ///
    /// `.refs` may leave out a repo, so this checks every link of every repo on disk. Call it before removing the repo,
    /// while links that go through it can still be followed. If part of the cache or any archive can't be read, no file
    /// qualifies.
    static func storeBlobsUsedOnly(
        byRepoAt repoURL: URL,
        files: [ModelFileRecord],
        archives: () throws -> [ArchiveManifest]
    ) -> Set<URL> {
        let blobs = storeBlobs(in: files, ofRepoAt: repoURL)
        guard !blobs.isEmpty,
              let usedElsewhere = try? filesLinked(
                  from: otherRepos(than: repoURL), linkTargets: linkTargets(of: archives(), inHubOf: repoURL)
              ) else { return [] }
        return blobs.filter { blob in
            guard let file = try? fileStatus(blob.path, followLinks: false) else { return false }
            return !usedElsewhere.contains(FileIdentity(file))
        }
    }

    /// The shared files of a walked repo that `archive` links to but doesn't hold. If that can't be established, all of
    /// the repo's shared files.
    static func storeBlobs(in files: [ModelFileRecord], ofRepoAt repoURL: URL, neededBy archive: ArchiveManifest) -> Set<URL> {
        let blobs = storeBlobs(in: files, ofRepoAt: repoURL)
        let targets = linkTargets(of: [archive], inHubOf: repoURL)
        guard !blobs.isEmpty, !targets.isEmpty else { return [] }
        guard let needed = try? filesLinked(from: [], linkTargets: targets) else { return blobs }
        return blobs.filter { blob in
            guard let file = try? fileStatus(blob.path, followLinks: false) else { return true }
            return needed.contains(FileIdentity(file))
        }
    }

    /// Where the archives' links to files they don't hold lead in the hub folder that holds `repoURL`. That may not be
    /// the hub an archive came from, but a stored file is named after its contents, so this one has the same data.
    private static func linkTargets(of archives: [ArchiveManifest], inHubOf repoURL: URL) -> [String] {
        let hubPath = repoURL.deletingLastPathComponent().path
        return archives.flatMap { $0.unarchivedFiles(inRoot: hubPath) }.map(\.path)
    }

    /// The other folders (models, datasets, spaces) of the hub folder that holds `repoURL`.
    private static func otherRepos(than repoURL: URL) throws -> [String] {
        let hubURL = repoURL.deletingLastPathComponent()
        let ownEntry = FileIdentity(try fileStatus(repoURL.path, followLinks: false))
        return try FileManager.default.contentsOfDirectory(atPath: hubURL.path).filter { $0 != "blobs" }.compactMap { name in
            let path = hubURL.appendingPathComponent(name).path
            guard let entry = try reachableFileStatus(path, followLinks: false) else { return nil }
            return FileIdentity(entry) == ownEntry ? nil : path
        }
    }

    /// Every file that a link anywhere in `folders` leads to, and every file at or under `linkTargets`. Links to folders
    /// are followed too. Throws if anything can't be read.
    private static func filesLinked(from folders: [String], linkTargets: [String]) throws -> Set<FileIdentity> {
        let fm = FileManager.default
        var linked: Set<FileIdentity> = []
        var foldersToRead: [(path: String, viaLink: Bool)] = []
        // Whether each folder was reached through a link. Links can form loops, so a folder is read again only when
        // a link leads to it for the first time.
        var seenFolders: [FileIdentity: Bool] = [:]

        func visit(_ path: String, viaLink: Bool) throws {
            guard let item = try reachableFileStatus(path, followLinks: false),
                  let target = try reachableFileStatus(path) else { return }
            let viaLink = viaLink || item.st_mode & S_IFMT == S_IFLNK
            if target.st_mode & S_IFMT == S_IFDIR {
                let seenViaLink = seenFolders[FileIdentity(target)]
                if seenViaLink == nil || (viaLink && seenViaLink == false) {
                    seenFolders[FileIdentity(target)] = viaLink
                    foldersToRead.append((path, viaLink))
                }
            } else if viaLink {
                linked.insert(FileIdentity(target))
            }
        }

        for path in folders { try visit(path, viaLink: false) }
        for path in linkTargets { try visit(path, viaLink: true) }
        while let folder = foldersToRead.popLast() {
            for name in try fm.contentsOfDirectory(atPath: folder.path) {
                try visit(folder.path + "/" + name, viaLink: folder.viaLink)
            }
        }
        return linked
    }

    /// `holderCount` for every shared blob of `models`, keyed like `ScanResult.sharedBlobRefCounts`.
    static func holderCounts(for models: [LocalModel]) -> [String: Int] {
        var counts: [String: Int] = [:]
        var countedPaths: Set<String> = []
        for model in models where model.files.contains(where: \.isSharedBlob) {
            let stored = storeBlobs(in: model.files, ofRepoAt: URL(fileURLWithPath: model.fullPath))
            for file in model.files where file.isSharedBlob {
                guard let path = file.absolutePath, let key = file.sharedBlobKey, countedPaths.insert(path).inserted else { continue }
                let url = URL(fileURLWithPath: path)
                guard counts[key] != .max, let file = try? fileStatus(path, followLinks: false) else {
                    counts[key] = .max
                    continue
                }
                // Every name of the file holds it, except that a name in a store stands for the repos that link there.
                let names = Int(file.st_nlink)
                let holders = stored.contains(url) ? holderCount(of: url) : names
                counts[key] = holders == .max ? .max : (counts[key] ?? names) + holders - names
            }
        }
        return counts
    }

    /// How many repo blobs and extra hard links keep this file's data on disk.
    /// `Int.max` when that can't be established, because such a file is never deleted.
    private static func holderCount(of blobURL: URL) -> Int {
        guard let references = liveReferences(to: blobURL), let file = try? fileStatus(blobURL.path, followLinks: false) else {
            return .max
        }
        return references.count + Int(file.st_nlink) - 1
    }

    /// The `<hub>/blobs/<xx>/<xet-hash>` file that `linkURL` resolves to, or nil if it leads anywhere else.
    private static func storeBlob(linkedFrom linkURL: URL, hubURL: URL) -> URL? {
        let storeURL = hubURL.appendingPathComponent("blobs", isDirectory: true)
        guard let entry = storeEntry(
            linkURL.resolvingSymlinksInPath().pathComponents,
            in: storeURL.resolvingSymlinksInPath().pathComponents
        ) else { return nil }
        let blobURL = storeURL.appendingPathComponent(entry)
        guard let file = try? fileStatus(blobURL.path, followLinks: false), isRegularFile(file) else { return nil }
        return blobURL
    }

    /// Whether `path` is where the hub's shared store would keep a file. Looks only at the path, not at the disk.
    static func isStoreFile(_ path: String, hubPath: String) -> Bool {
        let store = URL(fileURLWithPath: hubPath).appendingPathComponent("blobs")
        return storeEntry(URL(fileURLWithPath: path).pathComponents, in: store.pathComponents) != nil
    }

    /// `<xx>/<xet-hash>` if `path` is exactly that inside `store`, otherwise nil.
    private static func storeEntry(_ path: [String], in store: [String]) -> String? {
        guard path.count == store.count + 2, path.starts(with: store), let hash = path.last,
              hash.utf8.count == 64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              path[store.count] == hash.prefix(2) else {
            return nil
        }
        return "\(hash.prefix(2))/\(hash)"
    }

    /// Replaces a walked repo's links to shared files with hard links to the same files. That takes no disk space, and the
    /// repo folder then holds its own weights, like one downloaded without the shared store.
    ///
    /// Returns the shared files the repo no longer needs. A file that can't be hard-linked, such as one on another
    /// volume, keeps its link and isn't returned.
    static func replaceStoreLinks(inRepoAt repoURL: URL, files: [ModelFileRecord]) -> Set<URL> {
        var replaced = storeBlobs(in: files, ofRepoAt: repoURL)
        for file in files {
            guard let blobURL = file.absolutePath.map({ URL(fileURLWithPath: $0) }), replaced.contains(blobURL) else { continue }
            if !replaceLink(at: repoURL.appendingPathComponent(file.relativePath), withHardLinkTo: blobURL) {
                replaced.remove(blobURL)
            }
        }
        return replaced
    }

    /// Returns false, and leaves the link as it was, if it doesn't lead to `fileURL` or can't be replaced.
    private static func replaceLink(at linkURL: URL, withHardLinkTo fileURL: URL) -> Bool {
        guard let entry = try? fileStatus(linkURL.path, followLinks: false), entry.st_mode & S_IFMT == S_IFLNK,
              let target = try? fileStatus(linkURL.path, followLinks: true),
              let file = try? fileStatus(fileURL.path, followLinks: false), isRegularFile(file),
              FileIdentity(target) == FileIdentity(file) else { return false }
        let newPath = linkURL.path + ".modelvault-\(UUID().uuidString)"
        guard link(fileURL.path, newPath) == 0 else { return false }
        guard rename(newPath, linkURL.path) == 0 else {
            unlink(newPath)
            return false
        }
        return true
    }

    /// Deletes a shared file with `remove` if no repo links to it any more, and returns the bytes that freed.
    ///
    /// Call this after removing or replacing the repo's own link, for files from `storeBlobsUsedOnly`. Any doubt (unknown
    /// store version, missing or unreadable `.refs`, lock held by a download that is about to link the file) keeps the file.
    static func removeIfUnreferenced(_ blobURL: URL, remove: (URL) throws -> Void) -> Int64 {
        let lock = open(blobURL.path + ".lock", O_WRONLY | O_CREAT | O_NOFOLLOW, 0o666)
        guard lock >= 0 else { return 0 }
        defer { close(lock) }
        fchmod(lock, 0o666) // Other users of a shared cache take the same lock.

        guard flock(lock, LOCK_EX | LOCK_NB) == 0,
              liveReferences(to: blobURL)?.isEmpty == true,
              let file = try? fileStatus(blobURL.path, followLinks: false), isRegularFile(file) else {
            return 0
        }
        let allocated = PathHelpers.fileAttributes(at: blobURL).allocated
        do {
            try remove(blobURL)
        } catch {
            return 0
        }
        return file.st_nlink == 1 ? allocated : 0
    }

    static func manifestURL(for blobURL: URL) -> URL {
        blobURL.appendingPathExtension("refs")
    }

    /// The `.refs` entries that still link to `blobURL`, or nil if the store or its manifest can't be trusted.
    /// Entries are hints: each one is checked on disk.
    private static func liveReferences(to blobURL: URL) -> Set<String>? {
        let storeURL = blobURL.deletingLastPathComponent().deletingLastPathComponent()
        let hubURL = storeURL.deletingLastPathComponent()
        let markerURL = storeURL.appendingPathComponent(".huggingface-shared-blobs")
        guard (try? String(contentsOf: markerURL, encoding: .utf8)) == "1\n",
              let manifest = try? String(contentsOf: manifestURL(for: blobURL), encoding: .utf8),
              let blob = try? fileStatus(blobURL.path, followLinks: false) else {
            return nil
        }
        let entries = Set(manifest.split(whereSeparator: \.isNewline).map(String.init))
        guard !entries.isEmpty else { return nil }

        var live: Set<String> = []
        for entry in entries {
            // A listed path counts if it is a symlink that leads to this very file, however the link is spelled.
            // A path that is gone, or leads to another file, is a stale entry. A link that is there but can't be
            // followed (it may have gone through a repo that was just removed) means we can't tell.
            let path = hubURL.appendingPathComponent(entry).path
            let link: stat
            do {
                link = try fileStatus(path, followLinks: false)
            } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
                continue
            } catch {
                return nil
            }
            guard link.st_mode & S_IFMT == S_IFLNK else { continue }
            guard let target = try? fileStatus(path, followLinks: true) else { return nil }
            if target.st_dev == blob.st_dev, target.st_ino == blob.st_ino {
                live.insert(entry)
            }
        }
        return live
    }

    private static func fileStatus(_ path: String, followLinks: Bool) throws -> stat {
        var info = stat()
        guard (followLinks ? stat(path, &info) : lstat(path, &info)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info
    }

    /// `fileStatus`, or nil if nothing is there. Throws only if that can't be established.
    private static func reachableFileStatus(_ path: String, followLinks: Bool = true) throws -> stat? {
        do {
            return try fileStatus(path, followLinks: followLinks)
        } catch let error as POSIXError where [.ENOENT, .ENOTDIR, .ELOOP].contains(error.code) {
            return nil
        }
    }

    private static func isRegularFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG
    }

    /// Tells whether two paths are the same file, however they are spelled.
    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }

        /// For `ModelFileRecord.hardLinkID`.
        var text: String { "\(device):\(inode)" }
    }
}
