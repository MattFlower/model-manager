import Foundation
import Synchronization

/// Collects the folders inside scan locations that can't be opened, so that the scan can say that something may be missing.
final class UnopenedFolders: Sendable {
    private struct State {
        /// By path in UTF-8, because some volumes can hold two folders whose names are equal as strings but not as bytes.
        var seen: Set<Data> = []
        var new: [(key: Data, path: String, message: String)] = []
        var settingsWarnings: [SafetyWarning] = []
    }

    private static let maxListed = 5
    private let state = Mutex(State())

    /// Ignores a folder that is gone, because files and folders can come and go during a scan, such as in a download.
    func add(_ url: URL, _ error: any Error) {
        guard !Self.isMissing(error) else { return }
        let key = Self.key(url)
        state.withLock {
            guard $0.seen.insert(key).inserted else { return }
            $0.new.append((key, url.path, MessageText.message(of: error)))
        }
    }

    /// For an app's settings file that lists model folders, if it can't be read. Ignores a file that doesn't exist.
    func addSettingsFile(_ url: URL, of app: String, _ error: any Error) {
        guard !Self.isMissing(error) else { return }
        let warning = SafetyWarning(
            severity: .warning,
            title: "Could not read the settings of \(app)",
            detail: "\(MessageText.singleLine(url.path)): \(MessageText.message(of: error)) Models in folders that are listed only there may be missing from the list."
        )
        state.withLock { $0.settingsWarnings.append(warning) }
    }

    private static func isMissing(_ error: any Error) -> Bool {
        let code = (error as? CocoaError)?.code
        return code == .fileReadNoSuchFile || code == .fileNoSuchFile || (error as? POSIXError)?.code == .ENOENT
    }

    /// The warnings about settings files added since the last call.
    func takeSettingsWarnings() -> [SafetyWarning] {
        state.withLock { state in
            defer { state.settingsWarnings = [] }
            return state.settingsWarnings
        }
    }

    /// For a folder that has a warning of its own, so that there isn't a second one about it.
    func markReported(_ url: URL) {
        let key = Self.key(url)
        state.withLock { state in
            state.seen.insert(key)
            state.new.removeAll { $0.key == key }
        }
    }

    /// Locations can overlap, and can lead to one folder through different links.
    private static func key(_ url: URL) -> Data {
        Data((PathHelpers.followingLinks(url) ?? url).path.utf8)
    }

    /// Adds the folder that can't be opened on the way to what the link at `url` leads to, if there is one. Many links can lead
    /// through one folder.
    func addFolderClosed(onTheWayTo url: URL) {
        do {
            _ = try fileStatus(url.path, followLinks: true)
        } catch let error as POSIXError where [.EACCES, .EPERM].contains(error.code) {
            // On failure, `realpath` leaves the path that it got to, which is the closed folder.
            var failed = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard realpath(url.path, &failed) == nil else { return }
            let path = failed.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            add(path.isEmpty ? url : PathHelpers.url(ofItemAt: path), error)
        } catch {}
    }

    /// Adds `url` if it is a link that leads into a folder that can't be opened. It then looks like neither a file nor a
    /// folder. Links that lead nowhere don't count.
    func addIfUnreachable(_ url: URL, codes: Set<POSIXErrorCode> = [.EACCES, .EPERM]) {
        do {
            _ = try fileStatus(url.path, followLinks: true)
        } catch let error as POSIXError where codes.contains(error.code) {
            add(url, error)
        } catch {}
    }

    /// Adds the folder at `url` if it can't be opened. Doesn't read what is in it, which can be a lot.
    func addIfClosed(_ url: URL) {
        let folder = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        // A folder can also allow reading the names in it, but nothing else.
        let isClosed = folder < 0 || access(url.path, X_OK) != 0
        let code = errno
        if folder >= 0 { close(folder) }
        if isClosed { add(url, POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)) }
    }

    /// A warning about the folders added since the last call, or nil if there are none.
    func takeWarning() -> SafetyWarning? {
        let folders = state.withLock { state in
            defer { state.new = [] }
            return state.new
        }
        guard !folders.isEmpty else { return nil }
        let listed = folders.sorted { $0.path < $1.path }.prefix(Self.maxListed)
            .map { "\(MessageText.singleLine($0.path)): \($0.message)" }.joined(separator: " ")
        let more = folders.count > Self.maxListed ? " There are \(folders.count - Self.maxListed) more." : ""
        return SafetyWarning(
            severity: .warning,
            title: folders.count == 1 ? "Could not open a folder" : "Could not open \(folders.count) folders",
            detail: "\(listed)\(more) Models there may be missing from the list, or larger than shown."
        )
    }
}

/// Why a custom folder or the location of a stray scan can't be scanned.
enum ScanLocationError: LocalizedError {
    case notFound
    case notAFolder
    case notReachable(any Error)

    /// For a location that `FileManager` doesn't find, or not as a folder.
    init(at path: String) {
        do {
            let info = try fileStatus(path, followLinks: true)
            // A folder can have appeared since, such as on a disk that was just connected.
            self = info.st_mode & S_IFMT == S_IFDIR ? .notFound : .notAFolder
        } catch let error as POSIXError where error.code != .ENOENT && error.code != .ENOTDIR {
            self = .notReachable(error)
        } catch {
            self = .notFound
        }
    }

    var errorDescription: String? {
        switch self {
        case .notFound: "Nothing was found there. It may have been moved or renamed, or its disk may not be connected."
        case .notAFolder: "It isn't a folder."
        case .notReachable(let error): error.localizedDescription
        }
    }
}
