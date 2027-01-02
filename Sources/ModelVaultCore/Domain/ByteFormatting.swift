import Foundation

public enum ByteFormatting {
    public static func format(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        return formatter.string(fromByteCount: bytes)
    }

    public static func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "—" }
        return "\(format(Int64(bytesPerSecond)))/s"
    }

    public static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "—" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%dh %dm", h, m) }
        if m > 0 { return String(format: "%dm %ds", m, s) }
        return "\(s)s"
    }
}

public enum PathHelpers {
    public static var homeDirectory: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    public static func expandTilde(_ path: String, home: String = homeDirectory) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home + String(path.dropFirst(1))
        }
        return path
    }

    public static func abbreviateHome(_ path: String, home: String = homeDirectory) -> String {
        abbreviateHome(path, home: home, place: place(ofItemAt:))
    }

    /// `place` is a parameter so that tests don't need a network share.
    static func abbreviateHome(_ path: String, home: String, place: (String) -> PlaceIdentity?) -> String {
        let normalizedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard path == normalizedHome || path.hasPrefix(normalizedHome + "/") else { return path }
        // On some network shares, this can be another folder whose path only encodes an accent in another way. On a Mac's own
        // disks it is the home folder, and has to be shortened: the IDs of models and archives have the `~`. If the disk can't
        // tell, such as when the share was just disconnected, the full path is right for both.
        let start = String(path.prefix(normalizedHome.count))
        if !start.utf8.elementsEqual(normalizedHome.utf8) {
            guard let folder = place(start), folder == place(normalizedHome) else { return path }
        }
        return "~" + String(path.dropFirst(normalizedHome.count))
    }

    /// Produces an SMB/Windows/APFS-safe directory slug bounded by UTF-8 byte length (never exceeding filesystem limits).
    public static func sanitizeSlug(_ input: String, maxUTF8Bytes: Int = 80) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        var result = ""
        var lastWasDash = false
        for scalar in input.unicodeScalars {
            if forbidden.contains(scalar) || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasDash {
                    result.append("-")
                    lastWasDash = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            }
        }
        let fallback = String("model".prefix(max(0, maxUTF8Bytes)))
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        let safe = trimmed.isEmpty ? fallback : trimmed
        if safe.utf8.count <= maxUTF8Bytes {
            return safe
        }
        var truncated = ""
        var byteCount = 0
        for char in safe {
            let charBytes = char.utf8.count
            if byteCount + charBytes > maxUTF8Bytes { break }
            truncated.append(char)
            byteCount += charBytes
        }
        let finalTrimmed = truncated.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return finalTrimmed.isEmpty ? fallback : finalTrimmed
    }

    /// Returns true for macOS Finder / AppleDouble junk files that should never be archived or hashed.
    public static func isIgnoredSystemFile(name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == ".Spotlight-V100" || name == ".Trashes"
    }

    public static func isIncompleteFile(name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".incomplete")
            || lower.hasSuffix(".part")
            || lower.hasSuffix(".tmp")
            || lower.hasSuffix(".download")
    }

    public static func fileAttributes(at url: URL) -> (size: Int64, allocated: Int64, modified: Date?, accessed: Date?) {
        let keys: Set<URLResourceKey> = [
            .fileSizeKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey,
            .contentModificationDateKey,
            .contentAccessDateKey
        ]
        guard let values = try? openableURL(url).resourceValues(forKeys: keys) else {
            return (0, 0, nil, nil)
        }
        let logical = Int64(values.fileSize ?? 0)
        let allocated = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? Int(logical))
        return (logical, allocated, values.contentModificationDate, values.contentAccessDate)
    }

    public static func isSymlink(at url: URL) -> Bool {
        guard let values = try? openableURL(url).resourceValues(forKeys: [.isSymbolicLinkKey]) else {
            return false
        }
        return values.isSymbolicLink == true
    }

    /// Whether there is a folder at `url`, or a link to one. Doesn't pass the path to `FileManager`, which can look at another
    /// item whose path only encodes an accent in another way.
    public static func isDirectory(at url: URL) -> Bool { isDirectory(atPath: url.path) }

    static func isDirectory(atPath path: String) -> Bool {
        guard let info = try? fileStatus(path, followLinks: true) else { return false }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    public static func availableCapacityBytes(at path: String) -> Int64? {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let standard = values.volumeAvailableCapacity {
                return Int64(standard)
            }
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }

    public static func totalCapacityBytes(at path: String) -> Int64? {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey]),
           let total = values.volumeTotalCapacity {
            return Int64(total)
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let total = attrs[.systemSize] as? NSNumber {
            return total.int64Value
        }
        return nil
    }

    /// The parts of `path` between its slashes, leaving out empty ones. A name can start with a combining accent, which is one
    /// `Character` with the slash before it, so splitting the string itself would miss that slash.
    static func components(_ path: String) -> [Substring] {
        path.unicodeScalars.split(separator: "/").map(Substring.init)
    }

    /// Whether `path` starts with a slash. `hasPrefix` would miss that slash if the first name starts with a combining accent.
    static func isAbsolute(_ path: String) -> Bool {
        path.unicodeScalars.first == "/"
    }

    /// The components of the absolute path `path` without `.`, `..` and repeated slashes. Doesn't look at the disk, so if a
    /// link comes before a `..`, this isn't where the path leads. `standardizedFileURL` follows such a link if it can.
    static func componentsResolvedByName(_ path: String) -> [Substring] {
        components(path).reduce(into: []) { parts, part in
            if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
        }
    }

    /// The folder at `url` with every link in its path followed, spelled as `FileManager` spells the folders of the files it
    /// lists. Files that are found by listing a folder and files that aren't then have comparable paths. Returns `url` if
    /// there is nothing there.
    static func canonicalFolder(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    /// The folders, other than those that `path` ends up in, that must stay for it to lead where it does: the folder of each
    /// link that is followed, including links that other links lead to, and each folder that a `..` leaves. A relative path
    /// starts at the working directory.
    static func foldersNeeded(toFollow path: String) -> [String] {
        var folders: [String] = []
        var linksFollowed = 0
        var folder = URL(fileURLWithPath: "/")
        let absolutePath = isAbsolute(path) ? path : FileManager.default.currentDirectoryPath + "/" + path
        var remaining = Array(components(absolutePath).reversed())
        while let part = remaining.popLast() {
            if part == "." { continue }
            if part == ".." {
                folders.append(folder.path)
                folder.deleteLastPathComponent()
                continue
            }
            let next = folder.appendingPathComponent(String(part))
            // The system gives up after 32 links too, so a loop of links leads nowhere.
            guard linksFollowed < 32,
                  let target = linkTarget(at: next.path) else {
                folder = next
                continue
            }
            linksFollowed += 1
            folders.append(folder.path)
            remaining += components(target).reversed()
            if isAbsolute(target) { folder = URL(fileURLWithPath: "/") }
        }
        return folders
    }

    /// The folder to pass to `FileManager` to list the one at `url`: the folder that a link leads to, or else `url` itself.
    /// `FileManager` can't list the URL of a link, only of a folder below one.
    static func listableFolder(_ url: URL) -> URL {
        isSymlink(at: url) ? canonicalFolder(url) : url
    }

    /// The regular file at `url`, following any links if `url` itself is a symlink so its size and hard links are read from
    /// the target rather than the link. Returns nil if nothing is there or if it leads to something other than a regular file.
    static func regularFile(_ url: URL, place: (String) -> PlaceIdentity? = place(ofItemAt:)) -> URL? {
        guard let info = try? fileStatus(url.path, followLinks: true),
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        return isSymlink(at: url) ? followingLinks(url, place: place) : url
    }

    /// Safely computes the relative path of `itemURL` inside `rootURL` without resolving leaf symlinks
    /// and while normalizing macOS `/private/var` vs `/var` path prefixes.
    /// Compares the paths by component, because a name in them can start with a combining accent.
    public static func relativePath(of itemURL: URL, under rootURL: URL) -> String {
        func parts(_ url: URL, keepingPrivate: Bool = false) -> ArraySlice<Substring> {
            let parts = components(url.standardizedFileURL.path)
            if keepingPrivate { return parts[...] }
            return parts.count > 1 && parts[0] == "private" ? parts.dropFirst() : parts[...]
        }
        func path(of item: ArraySlice<Substring>, under root: ArraySlice<Substring>) -> String? {
            guard item.count > root.count, item.starts(with: root) else { return nil }
            return item.dropFirst(root.count).joined(separator: "/")
        }
        // As they are first, because in `/` the `private` folder is a part of the relative path.
        if let path = path(of: parts(itemURL, keepingPrivate: true), under: parts(rootURL, keepingPrivate: true)) { return path }
        let item = parts(itemURL)
        if let path = path(of: item, under: parts(rootURL)) { return path }

        let resolvedRoot = parts(rootURL.resolvingSymlinksInPath())
        if let path = path(of: item, under: resolvedRoot) { return path }

        let resolvedParent = parts(itemURL.deletingLastPathComponent().resolvingSymlinksInPath())
        return path(of: resolvedParent + [Substring(itemURL.lastPathComponent)], under: resolvedRoot) ?? itemURL.lastPathComponent
    }

    /// Recursively collects regular files and symlinks inside a directory without following symlinks. Archives hold only what
    /// this lists, and cleanup then removes the whole folder, so don't skip the contents of folders that macOS treats as
    /// packages, such as `.mlpackage` and `.mlmodelc`.
    ///
    /// Leaves out the contents of folders that can't be opened, and calls `onUnopened` for each. Also leaves out links
    /// that can't be recorded (see `linkTarget`), and calls `onUnrecordedLink` with the path of each in the folder.
    ///
    /// Folders such as `.Trashes` are ignored. With `opensIgnoredFolders`, what is in them is still left out, but `onUnopened` is
    /// called for those that can't be opened too.
    public static func walkDirectory(
        rootURL: URL,
        opensIgnoredFolders: Bool = false,
        onUnopened: ((URL, any Error) -> Void)? = nil,
        onUnrecordedLink: ((String) -> Void)? = nil
    ) throws -> (files: [ModelFileRecord], symlinks: [SymlinkRecord], totalBytes: Int64, allocatedBytes: Int64, latestModified: Date?, latestAccessed: Date?, hasIncomplete: Bool) {
        try walkDirectory(
            rootURL: rootURL, opensIgnoredFolders: opensIgnoredFolders, onUnopened: onUnopened, onUnrecordedLink: onUnrecordedLink,
            place: place(ofItemAt:)
        )
    }

    /// `place` is a parameter so that tests don't need a network share.
    static func walkDirectory(
        rootURL: URL,
        opensIgnoredFolders: Bool = false,
        onUnopened: ((URL, any Error) -> Void)?,
        onUnrecordedLink: ((String) -> Void)? = nil,
        place: (String) -> PlaceIdentity?
    ) throws -> (files: [ModelFileRecord], symlinks: [SymlinkRecord], totalBytes: Int64, allocatedBytes: Int64, latestModified: Date?, latestAccessed: Date?, hasIncomplete: Bool) {
        let rootURL = scannableFolder(rootURL, place: place)
        let fm = FileManager.default
        var files: [ModelFileRecord] = []
        var symlinks: [SymlinkRecord] = []
        var totalBytes: Int64 = 0
        var allocatedBytes: Int64 = 0
        var latestModified: Date?
        var latestAccessed: Date?
        var hasIncomplete = false
        // A folder is opened right after it is listed. The URL that comes with an error always has each accent after its letter, so
        // it can be that of another folder.
        var lastListedURL = rootURL

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [
                .isSymbolicLinkKey,
                .isRegularFileKey,
                .isDirectoryKey,
                .fileSizeKey,
                .fileAllocatedSizeKey,
                .totalFileAllocatedSizeKey,
                .contentModificationDateKey,
                .contentAccessDateKey
            ],
            errorHandler: { url, error in
                onUnopened?(url.path == lastListedURL.path ? lastListedURL : url, error)
                return true
            }
        ) else {
            return ([], [], 0, 0, nil, nil, false)
        }

        var ignoredFolderLevel: Int?
        for case let itemURL as URL in enumerator {
            lastListedURL = itemURL
            if let level = ignoredFolderLevel, enumerator.level > level { continue }
            ignoredFolderLevel = nil
            let name = itemURL.lastPathComponent
            // What macOS saves as `.DS_Store` or `._<name>` is always a file, so a folder or link with such a name is the user's.
            let isUsersItem = (name == ".DS_Store" || name.hasPrefix("._")) && (isSymlink(at: itemURL) || isDirectory(at: itemURL))
            if isIgnoredSystemFile(name: name), !isUsersItem {
                if opensIgnoredFolders {
                    ignoredFolderLevel = enumerator.level
                } else if isDirectory(at: itemURL) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if isIncompleteFile(name: name) { hasIncomplete = true }

            let rel = relativePath(ofListed: itemURL, under: rootURL, place: place)
            let values = try? itemURL.resourceValues(forKeys: [
                .isSymbolicLinkKey,
                .isRegularFileKey,
                .isDirectoryKey,
                .fileSizeKey,
                .fileAllocatedSizeKey,
                .totalFileAllocatedSizeKey,
                .contentModificationDateKey,
                .contentAccessDateKey
            ])

            if values?.isSymbolicLink == true {
                if let target = linkTarget(at: itemURL.path) {
                    symlinks.append(SymlinkRecord(linkPath: rel, target: target))
                } else if (try? fileStatus(itemURL.path, followLinks: false)) != nil { // Not if it was removed since.
                    onUnrecordedLink?(rel)
                }
                continue
            }

            if values?.isDirectory == true { continue }

            if values?.isRegularFile == true {
                let logical = Int64(values?.fileSize ?? 0)
                let alloc = Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? Int(logical))
                let mod = values?.contentModificationDate
                let acc = values?.contentAccessDate
                files.append(ModelFileRecord(
                    relativePath: rel,
                    absolutePath: itemURL.path,
                    sizeBytes: logical,
                    allocatedBytes: alloc,
                    sha256: nil,
                    modifiedAt: mod,
                    accessedAt: acc
                ))
                totalBytes += logical
                allocatedBytes += alloc
                if let mod, (latestModified == nil || mod > latestModified!) { latestModified = mod }
                if let acc, (latestAccessed == nil || acc > latestAccessed!) { latestAccessed = acc }
            }
        }

        files.sort { $0.relativePath < $1.relativePath }
        symlinks.sort { $0.linkPath < $1.linkPath }
        return (files, symlinks, totalBytes, allocatedBytes, latestModified, latestAccessed, hasIncomplete)
    }
}
