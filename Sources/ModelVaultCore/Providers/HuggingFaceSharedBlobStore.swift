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
    /// Pass `targetURL` when the caller has already resolved a linked repo entry and must walk that exact folder.
    /// Folders of the repo or the shared store that can't be opened are added to `unopenedFolders`.
    static func walkRepo(
        at repoURL: URL, targetURL explicitTargetURL: URL? = nil, holders: StoreHolders? = nil,
        unopenedFolders: UnopenedFolders? = nil, onUnrecordedLink: ((String) -> Void)? = nil
    ) throws -> ModelFolderWalk {
        let targetURL = explicitTargetURL ?? PathHelpers.scannableFolder(repoURL)
        var walk = try PathHelpers.walkModelFolder(
            rootURL: targetURL, onUnopened: unopenedFolders?.add, onUnrecordedLink: onUnrecordedLink
        )
        let hubURL = repoURL.deletingLastPathComponent()
        var remainingLinks: [SymlinkRecord] = []
        var linksByBlob: [URL: [SymlinkRecord]] = [:]

        for link in walk.symlinks {
            let linkURL = targetURL.appendingPathComponent(link.linkPath)
            if link.linkPath.hasPrefix("blobs/"), let blobURL = storeBlob(linkedFrom: linkURL, hubURL: hubURL) {
                linksByBlob[blobURL, default: []].append(link)
                continue
            }
            if link.linkPath.hasPrefix("blobs/"), !PathHelpers.itemExists(at: linkURL.path) {
                walk.hasIncomplete = true // The stored file is gone, so this repo is missing one of its blobs.
                unopenedFolders?.addFolderClosed(onTheWayTo: linkURL)
            }
            remainingLinks.append(link)
        }

        lazy var holdersInHub = holders ?? StoreHolders(hubURL: hubURL)
        let filesInFolder = walk.files.indices
        // Two names in the store can be hard links to one file, whose disk space counts once.
        let blobs = linksByBlob.map { blobURL, links in
            let (attrs, hardLinkID) = attributesAndHardLinkID(ofFileAt: blobURL)
            return (url: blobURL, links: links, attrs: attrs, hardLinkID: hardLinkID)
        }
        for names in Dictionary(grouping: blobs, by: { $0.hardLinkID ?? $0.url.path }).values {
            let (attrs, hardLinkID) = (names[0].attrs, names[0].hardLinkID)
            // The repo folder can also hold hard links to the stored file, such as when `replaceStoreLinks` could replace
            // only some of the links. They are names of the same file, so its disk space is counted for the links below.
            let hardLinks = hardLinkID == nil ? [] : filesInFolder.filter { walk.files[$0].hardLinkID == hardLinkID }
            let isShared = holdersInHub.isHeld(names.map(\.url), outsideRepoAt: repoURL)
            for index in hardLinks {
                walk.allocatedBytes -= walk.files[index].allocatedBytes
                walk.files[index] = walk.files[index].hardLink(hardLinkID, allocatedBytes: 0, isShared: isShared)
            }
            let links = names.flatMap { name in name.links.map { (name.url, $0) } }
            for (index, (blobURL, link)) in links.enumerated() {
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

    /// `PathHelpers.fileAttributes` and `PathHelpers.hardLinkID` of the same file, even if another one takes its name meanwhile.
    private static func attributesAndHardLinkID(
        ofFileAt url: URL
    ) -> (attrs: (size: Int64, allocated: Int64, modified: Date?, accessed: Date?), hardLinkID: String?) {
        func hardLinkID(_ file: stat) -> String? { file.st_nlink > 1 ? FileIdentity(file).text : nil }
        var before = try? fileStatus(url.path, followLinks: false)
        var attemptsLeft = 3
        while true {
            // A new URL each time, because a URL can keep the attributes it has read.
            let attrs = PathHelpers.fileAttributes(at: PathHelpers.url(ofItemAt: url.path))
            // If the file is gone or can't be read by now, reading again could lose what was just read.
            guard let after = try? fileStatus(url.path, followLinks: false) else {
                // Without a date, nothing was read, so the size isn't that of the file seen before.
                return (attrs, attrs.modified == nil ? nil : before.flatMap(hardLinkID))
            }
            attemptsLeft -= 1
            if before.map(FileIdentity.init) == FileIdentity(after) || attemptsLeft == 0 {
                return (attrs, hardLinkID(after))
            }
            before = after
        }
    }

    /// The files of a walked repo that live in the shared store rather than in the repo folder.
    static func storeBlobs(in files: [ModelFileRecord], ofRepoAt repoURL: URL) -> Set<URL> {
        let store = repoURL.deletingLastPathComponent().appendingPathComponent("blobs").pathComponents
        return Set(files.compactMap(\.absolutePath).map { PathHelpers.url(ofItemAt: $0) }.filter {
            storeEntry($0.pathComponents, in: store) != nil
        })
    }

    /// The files of a Hugging Face model that live in the shared store rather than in its repo folder.
    static func storeBlobs(of model: LocalModel) -> Set<URL> {
        guard model.providerId == .huggingFace else { return [] }
        return storeBlobs(in: model.files, ofRepoAt: model.huggingFaceRepoEntryURL)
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
        // Reading the archives can take a while, so look at the repos after that. They may have new links by then.
        let blobs = storeBlobs(in: files, ofRepoAt: repoURL)
        let unarchived = blobs.subtracting(storeBlobs(blobs, neededBy: archives, whenRemovingRepoAt: repoURL))
        return unarchived.subtracting(storeBlobs(unarchived, neededByReposOtherThan: repoURL))
    }

    /// Those of `blobs`, from `storeBlobsUsedOnly`, that nothing has a new link to. Call it right before removing them. The
    /// repo may be gone by then.
    static func storeBlobsStillUnused(
        _ blobs: Set<URL>, withoutRepoAt repoURL: URL, archives: () throws -> [ArchiveManifest]
    ) -> Set<URL> {
        // The archives last. `huggingface_hub` lists a repo's new link in `.refs`, which `removeIfUnreferenced` checks, but
        // nothing else tells about an archive that another computer saves.
        let unlinked = blobs.subtracting(storeBlobs(blobs, neededByReposOtherThan: repoURL))
        return unlinked.subtracting(storeBlobs(unlinked, neededBy: archives, whenRemovingRepoAt: repoURL))
    }

    /// Those of a repo's shared files `blobs` that other repos in the cache link to. If that can't be established, all of
    /// them.
    private static func storeBlobs(_ blobs: Set<URL>, neededByReposOtherThan repoURL: URL) -> Set<URL> {
        guard !blobs.isEmpty else { return [] }
        guard let needed = try? filesNeeded(byReposOtherThan: repoURL) else { return blobs }
        return storeBlobs(blobs, among: needed)
    }

    /// Those of a repo's shared files `blobs` that `archives` link to but don't hold. If that can't be established, all of
    /// them.
    private static func storeBlobs(
        _ blobs: Set<URL>, neededBy archives: () throws -> [ArchiveManifest], whenRemovingRepoAt repoURL: URL
    ) -> Set<URL> {
        guard !blobs.isEmpty else { return [] }
        guard let needed = try? filesNeeded(by: archives(), whenRemovingRepoAt: repoURL) else { return blobs }
        return storeBlobs(blobs, among: needed)
    }

    /// Those of `blobs` that are in `files`, or that can't be read.
    private static func storeBlobs(_ blobs: Set<URL>, among files: Set<FileIdentity>) -> Set<URL> {
        blobs.filter { blob in
            guard let file = try? fileStatus(blob.path, followLinks: false) else { return true }
            return files.contains(FileIdentity(file))
        }
    }

    /// The shared files of a walked repo that cleanup of the repo keeps because `archive` links to them but doesn't hold them.
    static func storeBlobs(in files: [ModelFileRecord], ofRepoAt repoURL: URL, neededBy archive: ArchiveManifest) -> Set<URL> {
        storeBlobs(storeBlobs(in: files, ofRepoAt: repoURL), neededBy: { [archive] }, whenRemovingRepoAt: repoURL)
    }

    /// The other folders (models, datasets, spaces) of the hub folder that holds `repoURL`.
    private static func otherRepos(than repoURL: URL) throws -> [String] {
        let hubURL = repoURL.deletingLastPathComponent()
        let ownEntry = try reachableFileStatus(repoURL.path, followLinks: false).map(FileIdentity.init)
        return try PathHelpers.namesInFolder(at: hubURL.path).filter { $0 != "blobs" }.compactMap { name in
            let path = hubURL.appendingPathComponent(name).path
            guard let entry = try reachableFileStatus(path, followLinks: false) else { return nil }
            return FileIdentity(entry) == ownEntry ? nil : path
        }
    }

    /// The files that links in the other repos of the hub lead to, except those that they lead to only by names that remain
    /// without the repo and the shared store, such as hard links in another repo. Those names keep the data on disk, so the
    /// links don't need the stored file. Throws if anything can't be read.
    private static func filesNeeded(byReposOtherThan repoURL: URL) throws -> Set<FileIdentity> {
        let removed = try storeAndRepo(repoURL)
        var needed: Set<FileIdentity> = []
        try followLinks(from: otherRepos(than: repoURL), linkTargets: []) { path, file in
            if file.st_nlink == 1 || mayLead(path, into: removed) { needed.insert(FileIdentity(file)) }
        }
        return needed
    }

    /// The files that the archives' links to files they don't hold lead to in the hub folder that holds `repoURL`, with the
    /// same exception as for repos. That may not be the hub an archive came from, but a stored file is named after its
    /// contents, so this one has the same data. Throws if anything can't be read.
    private static func filesNeeded(by archives: [ArchiveManifest], whenRemovingRepoAt repoURL: URL) throws -> Set<FileIdentity> {
        let hubPath = repoURL.deletingLastPathComponent().path
        let removed = try storeAndRepo(repoURL)
        var needed: Set<FileIdentity> = []
        for archive in archives {
            for entry in archive.cleanupTargetPaths(inRoot: hubPath) {
                // If the restored link may lead to another name of the file, the file counts as needed by whatever name.
                try followLinks(from: [], linkTargets: entry.paths) { path, file in
                    if !entry.isCertain || file.st_nlink == 1 || mayLead(path, into: removed) {
                        needed.insert(FileIdentity(file))
                    }
                }
            }
        }
        return needed
    }

    /// The hub's shared store and the repo folder, without those that don't exist.
    private static func storeAndRepo(_ repoURL: URL) throws -> Set<FileIdentity> {
        let storeURL = repoURL.deletingLastPathComponent().appendingPathComponent("blobs")
        return Set(try [storeURL, repoURL].compactMap { try reachableFileStatus($0.path) }.map(FileIdentity.init))
    }

    /// Whether the name of a file that `path` leads to is anywhere in `folders`. Looks at the disk, because a path can be
    /// spelled in many ways. True if that can't be established.
    private static func mayLead(_ path: String, into folders: Set<FileIdentity>) -> Bool {
        guard let foldersOfFile = foldersOfFile(at: path) else { return true }
        return !foldersOfFile.isDisjoint(with: folders)
    }

    /// The folder with the name of a file that `path` leads to, after following links, and every folder above it. Nil if
    /// that can't be established. Goes from one folder to the next, because a path with all the steps could be too long.
    private static func foldersOfFile(at path: String) -> Set<FileIdentity>? {
        var folder = AT_FDCWD
        defer { if folder >= 0 { close(folder) } }
        func enter(_ path: String) -> Bool {
            let next = openat(folder, path.isEmpty ? "." : path, O_EXEC | O_DIRECTORY | O_CLOEXEC)
            if folder >= 0 { close(folder) }
            folder = next
            return next >= 0
        }

        var path = path
        var linksFollowed = 0
        while true {
            let name = (path as NSString).lastPathComponent
            var item = stat()
            guard enter((path as NSString).deletingLastPathComponent),
                  fstatat(folder, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            guard item.st_mode & S_IFMT == S_IFLNK else { break }
            linksFollowed += 1
            var target = [UInt8](repeating: 0, count: Int(PATH_MAX))
            let length = target.withUnsafeMutableBytes { readlinkat(folder, name, $0.baseAddress, $0.count) }
            guard linksFollowed <= MAXSYMLINKS, length > 0 else { return nil }
            path = String(decoding: target.prefix(length), as: UTF8.self)
        }

        var folders: Set<FileIdentity> = []
        while true {
            var info = stat()
            guard fstat(folder, &info) == 0 else { return nil }
            guard folders.insert(FileIdentity(info)).inserted else { return folders } // "/.." is "/".
            guard enter("..") else { return nil }
        }
    }

    /// Calls `found` for every file that a link anywhere in `folders` leads to, and every file at or under `linkTargets`, with
    /// the path that led to it. Links to folders are followed too. A file can come up several times. Throws if anything
    /// can't be read.
    private static func followLinks(
        from folders: [String], linkTargets: [String], found: (_ path: String, _ file: stat) -> Void
    ) throws {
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
            for name in try PathHelpers.namesInFolder(at: folder.path) {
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
        /// By file and folder in the hub, what else in the hub links to another name of the file in that folder.
        private let linksToOtherNames: [FileIdentity: [FileIdentity: Set<FileIdentity>]]

        init(hubURL: URL) {
            self.hubURL = hubURL
            let hasStore = PathHelpers.itemExists(at: hubURL.appendingPathComponent("blobs").path)
            let links = hasStore ? try? Self.links(inHub: hubURL) : (entriesByFile: [:], toOtherNames: [:])
            entriesByFile = links?.entriesByFile
            linksToOtherNames = links?.toOtherNames ?? [:]
        }

        /// How many repos and extra hard links keep this file's data on disk. A repo counts once, however many links it has.
        /// `Int.max` when that can't be established, because such a file is never deleted.
        func count(of blobURL: URL) -> Int {
            guard let users = users(of: blobURL), let file = try? fileStatus(blobURL.path, followLinks: false) else { return .max }
            return users.count + Int(file.st_nlink) - 1
        }

        /// Whether another repo, or a hard link that isn't in this repo's folder or `blobURLs`, keeps this file's data on disk.
        /// True when that can't be established. `blobURLs` are the names in the store by which this repo uses the file.
        func isHeld(_ blobURLs: [URL], outsideRepoAt repoURL: URL) -> Bool {
            // Read from the folder again, because the walk can list a file that is renamed meanwhile under both names. Read
            // before the file's link count, so that a link made in between can only make the file look shared.
            let hasHardLinks = blobURLs.contains { PathHelpers.hardLinkID(ofFileAt: $0) != nil }
            let namesInRepo = hasHardLinks ? PathHelpers.hardLinkNames(in: repoURL) : [:]
            guard let repo = try? fileStatus(repoURL.path, followLinks: false) else { return true }
            var files: Set<FileIdentity> = []
            for blobURL in blobURLs {
                // Each name has its own `.refs`, which may list other repos.
                guard let users = users(of: blobURL), let file = try? fileStatus(blobURL.path, followLinks: false),
                      Int(file.st_nlink) - blobURLs.count <= namesInRepo[FileIdentity(file)]?.count ?? 0,
                      users.allSatisfy({ $0 == FileIdentity(repo) }),
                      items(linkingTo: blobURL, throughRepoAt: repoURL).isEmpty else { return true }
                files.insert(FileIdentity(file))
            }
            return files.count != 1 // A name may have been replaced since the scan read it.
        }

        /// The other items in the hub that link to a hard link to this file in this repo. While there are any, cleanup of the
        /// repo keeps the stored file, unless the repo doesn't use that itself. Cleanup of other repos doesn't. `count` leaves
        /// this out.
        func items(linkingTo blobURL: URL, throughRepoAt repoURL: URL) -> Set<FileIdentity> {
            guard let file = try? fileStatus(blobURL.path, followLinks: false),
                  let repo = try? fileStatus(repoURL.path, followLinks: true) else { return [] }
            return linksToOtherNames[FileIdentity(file)]?[FileIdentity(repo)] ?? []
        }

        /// Whether `count` includes this repo. False if that can't be established.
        func isUsed(_ blobURL: URL, byRepoAt repoURL: URL) -> Bool {
            guard let users = users(of: blobURL), let repo = try? fileStatus(repoURL.path, followLinks: false) else { return false }
            return users.contains(FileIdentity(repo))
        }

        /// The items in the hub that link to this file. A link in `.refs` that is outside the hub stands for itself. Nil when
        /// that can't be established.
        private func users(of blobURL: URL) -> Set<FileIdentity>? {
            guard let entriesByFile, let file = try? fileStatus(blobURL.path, followLinks: false),
                  let hub = try? fileStatus(hubURL.path, followLinks: true) else { return nil }
            let entries = entriesByFile[FileIdentity(file)] ?? []
            let folders = Set(entries.map(\.folder))
            // Cleanup of a repo that uses the file also keeps it for links to a hard link in that repo.
            guard let references = liveReferences(to: blobURL, orToHardLinksIn: folders) else { return nil }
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

        private static func links(
            inHub hubURL: URL
        ) throws -> (entriesByFile: [FileIdentity: Set<HubEntry>], toOtherNames: [FileIdentity: [FileIdentity: Set<FileIdentity>]]) {
            let hub = FileIdentity(try fileStatus(hubURL.path, followLinks: true))
            var entriesByFile: [FileIdentity: Set<HubEntry>] = [:]
            var toOtherNames: [FileIdentity: [FileIdentity: Set<FileIdentity>]] = [:]
            for name in try PathHelpers.namesInFolder(at: hubURL.path) where name != "blobs" {
                let path = hubURL.appendingPathComponent(name).path
                guard let item = try reachableFileStatus(path, followLinks: false),
                      let folder = try reachableFileStatus(path) else { continue }
                let entry = HubEntry(item: FileIdentity(item), folder: FileIdentity(folder))
                try followLinks(from: [path], linkTargets: []) { path, file in
                    // A link to another name of a stored file, such as a hard link in a repo, needs only that name. Those are
                    // counted by themselves.
                    let url = PathHelpers.url(ofItemAt: path)
                    if file.st_nlink == 1 || storeBlob(linkedFrom: url, hubURL: hubURL) != nil {
                        entriesByFile[FileIdentity(file), default: []].insert(entry)
                    } else if let folder = user(
                        ofLinkAt: (PathHelpers.followingLinks(url) ?? url).path, FileIdentity(file), hub: hub, knownFolders: [entry.folder]
                    ) {
                        toOtherNames[FileIdentity(file), default: [:]][folder, default: []].insert(entry.item)
                    }
                }
            }
            return (entriesByFile, toOtherNames)
        }
    }

    /// The `<hub>/blobs/<xx>/<xet-hash>` file that `linkURL` resolves to, or nil if it leads anywhere else.
    private static func storeBlob(linkedFrom linkURL: URL, hubURL: URL) -> URL? {
        let storeURL = hubURL.appendingPathComponent("blobs", isDirectory: true)
        guard let target = PathHelpers.followingLinks(linkURL), let store = PathHelpers.followingLinks(storeURL),
              let entry = storeEntry(target.pathComponents, in: store.pathComponents) else { return nil }
        let blobURL = storeURL.appendingPathComponent(entry)
        guard let file = try? fileStatus(blobURL.path, followLinks: false), isRegularFile(file),
              // The link may lead to a hub whose path only encodes an accent in another way.
              PathHelpers.place(ofItemAt: target.path) == PathHelpers.place(ofItemAt: blobURL.path) else { return nil }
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
    static func replaceStoreLinks(inRepoAt repoURL: URL, targetURL explicitTargetURL: URL? = nil, files: [ModelFileRecord]) -> Set<URL> {
        let targetURL = explicitTargetURL ?? PathHelpers.scannableFolder(repoURL)
        var replaced = storeBlobs(in: files, ofRepoAt: repoURL)
        for file in files {
            guard let blobURL = file.absolutePath.map({ PathHelpers.url(ofItemAt: $0) }), replaced.contains(blobURL) else { continue }
            if !replaceLink(at: targetURL.appendingPathComponent(file.relativePath), withHardLinkTo: blobURL) {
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
    /// Entries are hints: each one is checked on disk. A link to another name of the file, such as a hard link in a repo that
    /// was put back from the Trash, counts only if that name is in the store or in one of `folders`.
    private static func liveReferences(to blobURL: URL, orToHardLinksIn folders: Set<FileIdentity> = []) -> [String]? {
        let storeURL = blobURL.deletingLastPathComponent().deletingLastPathComponent()
        let hubURL = storeURL.deletingLastPathComponent()
        let markerURL = storeURL.appendingPathComponent(".huggingface-shared-blobs")
        guard (try? String(contentsOf: PathHelpers.openableURL(markerURL), encoding: .utf8)) == "1\n",
              let manifest = try? String(contentsOf: PathHelpers.openableURL(manifestURL(for: blobURL)), encoding: .utf8),
              let store = try? fileStatus(storeURL.path, followLinks: true),
              let blob = try? fileStatus(blobURL.path, followLinks: false) else {
            return nil
        }
        let entriesByAnyLineBreak = manifest.split(whereSeparator: \.isNewline).map(String.init)
        guard !entriesByAnyLineBreak.isEmpty else { return nil }
        // A path can have characters that count as line breaks, such as U+2028, so whole lines count too. Reading an entry
        // both ways does no harm, because each is checked on disk.
        let lines = manifest.utf8.split(separator: UInt8(ascii: "\n")).flatMap { line in
            (line.last == UInt8(ascii: "\r") ? [line, line.dropLast()] : [line]).map { String(Substring($0)) }
        }.filter { !$0.isEmpty }
        // Compared in UTF-8, because some volumes can hold two names that are equal as strings but not as bytes.
        var seen: Set<Data> = []
        let entries = (entriesByAnyLineBreak + lines).filter { seen.insert(Data($0.utf8)).inserted }

        var live: [String] = []
        for entry in entries {
            // A listed path counts if it is a symlink that leads to this very file, however the link is spelled, by a name
            // that counts.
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
            if FileIdentity(target) == FileIdentity(blob),
               target.st_nlink == 1 || mayLead(path, into: folders.union([FileIdentity(store)])) {
                live.append(entry)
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
