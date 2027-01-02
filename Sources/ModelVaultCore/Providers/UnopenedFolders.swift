import Foundation
import Synchronization

/// Collects the folders inside scan locations that can't be opened, so that the scan can say that something may be missing.
final class UnopenedFolders: Sendable {
    private struct State {
        /// By path in UTF-8, because some volumes can hold two folders whose names are equal as strings but not as bytes.
        var seen: Set<Data> = []
        var new: [(path: String, message: String)] = []
    }

    private static let maxListed = 5
    private let state = Mutex(State())

    /// Ignores a folder that is gone, because files and folders can come and go during a scan, such as in a download.
    func add(_ url: URL, _ error: any Error) {
        let code = (error as? CocoaError)?.code
        guard code != .fileReadNoSuchFile, code != .fileNoSuchFile, (error as? POSIXError)?.code != .ENOENT else { return }
        // Locations can overlap, and can lead to one folder through different links.
        let key = Data((PathHelpers.followingLinks(url) ?? url).path.utf8)
        state.withLock {
            guard $0.seen.insert(key).inserted else { return }
            $0.new.append((url.path, MessageText.message(of: error)))
        }
    }

    /// Adds `url` if it is a link that leads into a folder that can't be opened. It then looks like neither a file nor a
    /// folder. Links that lead nowhere don't count.
    func addIfUnreachable(_ url: URL) {
        do {
            _ = try fileStatus(url.path, followLinks: true)
        } catch let error as POSIXError where [.EACCES, .EPERM].contains(error.code) {
            add(url, error)
        } catch {}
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
