import Foundation
import CryptoKit
import Darwin

/// Injectable fault hook used exclusively by fault-injection tests to simulate SMB errors or silent corruption.
public protocol TransferFaultHook: Sendable {
    /// Called when archiving and when restoring, before a file is copied to `destinationURL`.
    func beforeCopyFile(relativePath: String, destinationURL: URL) async throws
    /// Called when archiving and when restoring, before the copy at `destinationURL` is read back.
    func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws
    /// Called when deleting an archive, before its folder is moved into `.staging/`, or the link in its place is hidden, and
    /// before either is moved back. If the folder is on another disk, it's hidden where it is, but `destination` is still
    /// `.staging/`.
    func beforeMoveArchiveFolder(from source: URL, to destination: URL) async throws
    /// Called when deleting an archive, before the hidden link that was in place of its folder is deleted.
    func beforeDeleteLink(at url: URL) async throws
    /// Called before a local copy is removed, once its files were compared with the archive, if it's a folder.
    func afterComparingLocalFiles(in folder: URL) async throws
}

extension TransferFaultHook {
    public func beforeMoveArchiveFolder(from source: URL, to destination: URL) async throws {}
    public func beforeDeleteLink(at url: URL) async throws {}
    public func afterComparingLocalFiles(in folder: URL) async throws {}
}

public struct NoOpFaultHook: TransferFaultHook {
    public init() {}
    public func beforeCopyFile(relativePath: String, destinationURL: URL) async throws {}
    public func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws {}
}

public struct FileCopyResult: Sendable {
    public let sizeBytes: Int64
    public let sha256: String
    public let uncachedWriteUsed: Bool
}

public struct FileVerifyResult: Sendable {
    public let sizeBytes: Int64
    public let sha256: String
    public let uncachedReadUsed: Bool
}

/// High-throughput chunked file copier and CryptoKit SHA-256 verifier with F_NOCACHE read-back support.
public enum FileHasher {
    public static let defaultChunkSize = 4 * 1024 * 1024 // 4 MB optimal for SMB + APFS

    /// Streams `sourceURL` -> `destinationURL` while computing SHA-256 of the source bytes on the fly.
    /// When `bypassDestinationCache` is true, sets `F_NOCACHE` on the destination fd so written pages
    /// do not populate macOS's unified buffer cache (ensuring a subsequent read-back reads from target storage).
    /// Replaces a file or link at `destinationURL` instead of writing to it, because it may be a link to the source.
    public static func copyAndHash(
        from sourceURL: URL,
        to destinationURL: URL,
        chunkSize: Int = defaultChunkSize,
        bypassDestinationCache: Bool = false,
        bandwidthLimitMBps: Int? = nil,
        onChunk: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> FileCopyResult {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let srcFD = open(sourceURL.path, O_RDONLY)
        guard srcFD >= 0 else {
            throw TransferError.ioFailure(path: sourceURL.path, underlying: String(cString: strerror(errno)))
        }
        defer { close(srcFD) }

        // Advise sequential read on source
        _ = fcntl(srcFD, F_RDAHEAD, 1)

        guard unlink(destinationURL.path) == 0 || errno == ENOENT else {
            throw TransferError.ioFailure(path: destinationURL.path, underlying: String(cString: strerror(errno)))
        }
        let dstFD = open(destinationURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard dstFD >= 0 else {
            throw TransferError.ioFailure(path: destinationURL.path, underlying: String(cString: strerror(errno)))
        }
        var dstClosed = false
        defer {
            if !dstClosed { close(dstFD) }
        }

        var uncachedWriteUsed = false
        if bypassDestinationCache {
            if fcntl(dstFD, F_NOCACHE, 1) == 0 {
                uncachedWriteUsed = true
            }
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var totalBytes: Int64 = 0
        let maxBytesPerSec: Double? = bandwidthLimitMBps.map { Double(max(1, $0)) * 1_048_576.0 }
        let startTime = Date()

        while true {
            try Task.checkCancellation()

            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(srcFD, base, chunkSize)
            }

            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw TransferError.ioFailure(path: sourceURL.path, underlying: String(cString: strerror(errno)))
            }
            if bytesRead == 0 {
                break
            }

            // Hash source slice
            buffer.withUnsafeBytes { rawBuf in
                let slice = UnsafeRawBufferPointer(start: rawBuf.baseAddress, count: bytesRead)
                hasher.update(bufferPointer: slice)
            }

            // Write full slice to destination (handling short writes)
            var offset = 0
            while offset < bytesRead {
                try Task.checkCancellation()
                let written = buffer.withUnsafeBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return Darwin.write(dstFD, base.advanced(by: offset), bytesRead - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw TransferError.ioFailure(path: destinationURL.path, underlying: String(cString: strerror(errno)))
                }
                offset += written
            }

            totalBytes += Int64(bytesRead)

            // Optional bandwidth throttling. Before `onChunk`, so that the progress doesn't say that the last chunk is done while this waits.
            if let limit = maxBytesPerSec {
                let elapsed = Date().timeIntervalSince(startTime)
                let expectedElapsed = Double(totalBytes) / limit
                if expectedElapsed > elapsed {
                    let sleepNs = UInt64((expectedElapsed - elapsed) * 1_000_000_000)
                    try await Task.sleep(nanoseconds: min(sleepNs, 2_000_000_000))
                }
            }
            onChunk?(Int64(bytesRead))
        }

        // Flush written bytes toward target storage before closing
        _ = fsync(dstFD)
        close(dstFD)
        dstClosed = true

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return FileCopyResult(sizeBytes: totalBytes, sha256: digest, uncachedWriteUsed: uncachedWriteUsed)
    }

    /// Independently reads back a file (attempting `F_NOCACHE` to bypass macOS buffer cache) and computes SHA-256.
    public static func hashFile(
        at url: URL,
        bypassCache: Bool = true,
        chunkSize: Int = defaultChunkSize,
        onChunk: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> FileVerifyResult {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw TransferError.ioFailure(path: url.path, underlying: String(cString: strerror(errno)))
        }
        defer { close(fd) }

        var uncachedUsed = false
        if bypassCache {
            if fcntl(fd, F_NOCACHE, 1) == 0 {
                uncachedUsed = true
            }
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var totalBytes: Int64 = 0

        while true {
            try Task.checkCancellation()
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base, chunkSize)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw TransferError.ioFailure(path: url.path, underlying: String(cString: strerror(errno)))
            }
            if bytesRead == 0 {
                break
            }

            buffer.withUnsafeBytes { rawBuf in
                let slice = UnsafeRawBufferPointer(start: rawBuf.baseAddress, count: bytesRead)
                hasher.update(bufferPointer: slice)
            }
            totalBytes += Int64(bytesRead)
            onChunk?(Int64(bytesRead))
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return FileVerifyResult(sizeBytes: totalBytes, sha256: digest, uncachedReadUsed: uncachedUsed)
    }
}
