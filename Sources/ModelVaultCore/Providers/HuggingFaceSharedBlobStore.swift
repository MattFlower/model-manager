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
    /// Walks a `models--<org>--<repo>` folder like `PathHelpers.walkModelFolder`, but reports each blob that lives in
    /// the shared store as a file of the repo (read from the store) instead of as a symlink.
    ///
    /// `holders` is for the hub folder that holds the repo. Pass it to walk several repos without reading the hub each time.
    static func walkRepo(at repoURL: URL, holders: StoreHolders? = nil) throws -> ModelFolderWalk {
        var walk = try PathHelpers.walkModelFolder(rootURL: repoURL)
        let hubURL = repoURL.deletingLastPathComponent()
        var remainingLinks: [SymlinkRecord] = []
        var linksByBlob: [URL: [SymlinkRecord]] = [:]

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

        lazy var holdersInHub = holders ?? StoreHolders(hubURL: hubURL)
        let filesInFolder = walk.files.indices
        for (blobURL, links) in linksByBlob {
            let attrs = PathHelpers.fileAttributes(at: blobURL)
            let hardLinkID = PathHelpers.hardLinkID(ofFileAt: blobURL)
            // The repo folder can also hold hard links to the stored file, such as when `replaceStoreLinks` could replace
            // only some of the links. They are names of the same file, so its disk space is counted for the links below.
            let hardLinks = hardLinkID == nil ? [] : filesInFolder.filter { walk.files[$0].hardLinkID == hardLinkID }
            let isShared = holdersInHub.isHeld(blobURL, outsideRepoAt: repoURL)
            for index in hardLinks {
                walk.allocatedBytes -= walk.files[index].allocatedBytes
                walk.files[index] = walk.files[index].hardLink(hardLinkID, allocatedBytes: 0, isShared: isShared)
            }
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

    /// The files of a walked repo that live in the shared store rather than in the repo folder.
    static func storeBlobs(in files: [ModelFileRecord], ofRepoAt repoURL: URL) -> Set<URL> {
        let store = repoURL.deletingLastPathComponent().appendingPathComponent("blobs").pathComponents
        return Set(files.compactMap(\.absolutePath).map { URL(fileURLWithPath: $0) }.filter {
            storeEntry($0.pathComponents, in: store) != nil
        })
    }

    /// The files of a Hugging Face model that live in the shared store rather than in its repo folder.
    static func storeBlobs(of model: LocalModel) -> Set<URL> {
        guard model.providerId == .huggingFace else { return [] }
        return storeBlobs(in: model.files, ofRepoAt: URL(fileURLWithPath: model.fullPath))
    }

    /// The shared files of a walked repo that no other repo in the cache and no archive links to, so they may be
    /// deleted with it.
    ///
    /// `.refs` may leave out a repo, so this checks every link of every repo on disk. Call it before removing the repo,
    /// while links that go through it can still be followed. If part of the cache or any archive can't be read, no file
    /// qualifies. A repo that has the data under another name, as one that was put back from the Trash does, doesn't need
    /// the shared file.
    static func storeBlobsUsedOnly(
        byRepoAt repoURL: URL,
        files: [ModelFileRecord],
        archives: () throws -> [ArchiveManifest]
    ) -> Set<URL> {
        let blobs = storeBlobs(in: files, ofRepoAt: repoURL)
        // Reading the archives can take a while, so look at the repos after that. They may have new links by then.
        guard !blobs.isEmpty,
              let neededByArchives = try? filesLinked(from: [], linkTargets: linkTargets(of: archives(), inHubOf: repoURL)),
              let neededByRepos = try? filesNeeded(byReposOtherThan: repoURL) else { return [] }
        return blobs.filter { blob in
            guard let file = try? fileStatus(blob.path, followLinks: false) else { return false }
            return !neededByArchives.contains(FileIdentity(file)) && !neededByRepos.contains(FileIdentity(file))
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
        var linked: Set<FileIdentity> = []
        try followLinks(from: folders, linkTargets: linkTargets) { _, file in linked.insert(FileIdentity(file)) }
        return linked
    }

    /// The files that links in the other repos of the hub lead to, except those that they lead to only by names that remain
    /// without the repo and the shared store, such as hard links in another repo. Those names keep the data on disk, so the
    /// links don't need the stored file. Throws if anything can't be read.
    private static func filesNeeded(byReposOtherThan repoURL: URL) throws -> Set<FileIdentity> {
        let storeURL = repoURL.deletingLastPathComponent().appendingPathComponent("blobs")
        let removed = Set(try [storeURL, repoURL].map { FileIdentity(try fileStatus($0.path, followLinks: true)) })
        var needed: Set<FileIdentity> = []
        try followLinks(from: otherRepos(than: repoURL), linkTargets: []) { path, file in
            if file.st_nlink == 1 || mayLead(path, into: removed) { needed.insert(FileIdentity(file)) }
        }
        return needed
    }

    /// Whether the name of a file that `path` leads to is anywhere in `folders`. Looks at the disk, because a path can be
    /// spelled in many ways. True if that can't be established.
    private static func mayLead(_ path: String, into folders: Set<FileIdentity>) -> Bool {
        guard var parent = folderOfFile(at: path) else { return true }
        var last: FileIdentity?
        while let info = try? fileStatus(parent, followLinks: true) {
            let folder = FileIdentity(info)
            if folders.contains(folder) { return true }
            if folder == last { return false } // "/.." is "/".
            last = folder
            parent += "/.."
        }
        return true
    }

    /// The folder with the name of a file that `path` leads to, after following links. Nil if that can't be established.
    private static func folderOfFile(at path: String) -> String? {
        var path = path
        for _ in 0...MAXSYMLINKS {
            guard let item = try? fileStatus(path, followLinks: false) else { return nil }
            let folder = (path as NSString).deletingLastPathComponent
            guard item.st_mode & S_IFMT == S_IFLNK else { return folder }
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
            path = target.hasPrefix("/") ? target : folder + "/" + target
        }
        return nil
    }

    /// Calls `found` for each file that `filesLinked` returns, with the path that led to it. A file can come up several times.
    private static func followLinks(
        from folders: [String], linkTargets: [String], found: (_ path: String, _ file: stat) -> Void
    ) throws {
        let fm = FileManager.default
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
                found(path, target)
            }
        }

        for path in folders { try visit(path, viaLink: false) }
        for path in linkTargets { try visit(path, viaLink: true) }
        while let folder = foldersToRead.popLast() {
            for name in try fm.contentsOfDirectory(atPath: folder.path) {
                try visit(folder.path + "/" + name, viaLink: folder.viaLink)
            }
        }
    }

    /// Finds what keeps the files in a hub folder's shared store on disk. `.refs` may leave out a repo, so this checks every
    /// link of every repo in the hub, as cleanup does. That's done once, when this is created.
    struct StoreHolders {
        /// A repo folder in the hub, or anything else there except the store.
        private struct HubEntry: Hashable {
            let item: FileIdentity
            /// Where `item` leads if it is a link, otherwise the same.
            let folder: FileIdentity
        }

        private let hubURL: URL
        /// What in the hub links to each file. Has files outside the store too. Nil if part of the hub can't be read.
        private let entriesByFile: [FileIdentity: Set<HubEntry>]?

        init(hubURL: URL) {
            self.hubURL = hubURL
            let hasStore = FileManager.default.fileExists(atPath: hubURL.appendingPathComponent("blobs").path)
            entriesByFile = hasStore ? try? Self.entriesByFile(inHub: hubURL) : [:]
        }

        /// How many repos and extra hard links keep this file's data on disk. A repo counts once, however many links it has.
        /// `Int.max` when that can't be established, because such a file is never deleted.
        func count(of blobURL: URL) -> Int {
            guard let users = users(of: blobURL), let file = try? fileStatus(blobURL.path, followLinks: false) else { return .max }
            return users.count + Int(file.st_nlink) - 1
        }

        /// Whether another repo, or a hard link that isn't in this repo's folder, keeps this file's data on disk. True when
        /// that can't be established.
        func isHeld(_ blobURL: URL, outsideRepoAt repoURL: URL) -> Bool {
            // Read from the folder again, because the walk can list a file that is renamed meanwhile under both names. Read
            // before the file's link count, so that a link made in between can only make the file look shared.
            let namesInRepo = PathHelpers.hardLinkID(ofFileAt: blobURL) == nil ? [:] : PathHelpers.hardLinkNames(in: repoURL)
            guard let users = users(of: blobURL), let file = try? fileStatus(blobURL.path, followLinks: false),
                  let repo = try? fileStatus(repoURL.path, followLinks: false),
                  Int(file.st_nlink) - 1 <= namesInRepo[FileIdentity(file)]?.count ?? 0 else { return true }
            return users.contains { $0 != FileIdentity(repo) }
        }

        /// Whether `count` includes this repo. False if that can't be established.
        func isUsed(_ blobURL: URL, byRepoAt repoURL: URL) -> Bool {
            guard let users = users(of: blobURL), let repo = try? fileStatus(repoURL.path, followLinks: false) else { return false }
            return users.contains(FileIdentity(repo))
        }

        /// The items in the hub that link to this file. A link in `.refs` that is outside the hub stands for itself. Nil when
        /// that can't be established.
        private func users(of blobURL: URL) -> Set<FileIdentity>? {
            guard let entriesByFile, let references = liveReferences(to: blobURL),
                  let file = try? fileStatus(blobURL.path, followLinks: false),
                  let hub = try? fileStatus(hubURL.path, followLinks: true) else { return nil }
            let entries = entriesByFile[FileIdentity(file)] ?? []
            let folders = Set(entries.map(\.folder))
            var users = Set(entries.map(\.item))
            for reference in references {
                // Not compared by path, because `.refs` may spell it differently.
                let path = hubURL.appendingPathComponent(reference).path
                guard let link = try? fileStatus(path, followLinks: false) else { return nil }
                if let user = Self.user(ofLinkAt: path, FileIdentity(link), hub: FileIdentity(hub), knownFolders: folders) {
                    users.insert(user)
                }
            }
            return users
        }

        /// The item in the hub that a link is in, or the link itself if it is outside the hub. Nil if it is in `knownFolders`.
        private static func user(
            ofLinkAt path: String, _ link: FileIdentity, hub: FileIdentity, knownFolders: Set<FileIdentity>
        ) -> FileIdentity? {
            var item = link
            var parent = (path as NSString).deletingLastPathComponent
            while let info = try? fileStatus(parent, followLinks: true), FileIdentity(info) != item { // "/.." is "/".
                if knownFolders.contains(FileIdentity(info)) { return nil }
                if FileIdentity(info) == hub { return item }
                item = FileIdentity(info)
                parent += "/.."
            }
            return link
        }

        private static func entriesByFile(inHub hubURL: URL) throws -> [FileIdentity: Set<HubEntry>] {
            let hub = FileIdentity(try fileStatus(hubURL.path, followLinks: true))
            var entriesByFile: [FileIdentity: Set<HubEntry>] = [:]
            var linksToHardLinks: [(file: FileIdentity, from: HubEntry, to: FileIdentity)] = []
            for name in try FileManager.default.contentsOfDirectory(atPath: hubURL.path) where name != "blobs" {
                let path = hubURL.appendingPathComponent(name).path
                guard let item = try reachableFileStatus(path, followLinks: false),
                      let folder = try reachableFileStatus(path) else { continue }
                let entry = HubEntry(item: FileIdentity(item), folder: FileIdentity(folder))
                try followLinks(from: [path], linkTargets: []) { path, file in
                    let url = URL(fileURLWithPath: path)
                    if file.st_nlink == 1 || storeBlob(linkedFrom: url, hubURL: hubURL) != nil {
                        entriesByFile[FileIdentity(file), default: []].insert(entry)
                    } else if let target = user(
                        ofLinkAt: url.resolvingSymlinksInPath().path, FileIdentity(file), hub: hub, knownFolders: [entry.folder]
                    ) {
                        linksToHardLinks.append((FileIdentity(file), entry, target))
                    }
                }
            }
            // A link to another name of a stored file, such as a hard link in a repo, needs only that name. Those are counted
            // by themselves. But if that name is in another repo that uses the stored file, cleanup of that repo keeps the
            // stored file because of the link.
            let usersByFile = entriesByFile.mapValues { Set($0.map(\.folder)) }
            for link in linksToHardLinks where usersByFile[link.file]?.contains(link.to) == true {
                entriesByFile[link.file, default: []].insert(link.from)
            }
            return entriesByFile
        }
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
            // A path that is gone, or leads to another file, is a stale entry. So is a link that can't lead to any
            // file, because it loops or goes through a regular file. A link whose target is missing means we can't
            // tell: it may have gone through a repo that was just removed.
            let path = hubURL.appendingPathComponent(entry).path
            let target: stat
            do {
                guard let link = try reachableFileStatus(path, followLinks: false),
                      link.st_mode & S_IFMT == S_IFLNK else { continue }
                target = try fileStatus(path, followLinks: true)
            } catch let error as POSIXError where error.code == .ELOOP || error.code == .ENOTDIR {
                continue
            } catch {
                return nil
            }
            if target.st_dev == blob.st_dev, target.st_ino == blob.st_ino {
                live.insert(entry)
            }
        }
        return live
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
}
