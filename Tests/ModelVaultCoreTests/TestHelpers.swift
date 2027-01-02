import Foundation
import CryptoKit
import Testing
@testable import ModelVaultCore

struct SyntheticSandbox {
    let baseURL: URL
    let homeURL: URL
    let vaultURL: URL
    let dbURL: URL
    let binURL: URL
    let appsURL: URL

    init(in parent: URL = FileManager.default.temporaryDirectory) throws {
        let root = parent
            .appendingPathComponent("ModelVaultTests-\(UUID().uuidString)", isDirectory: true)
        self.baseURL = root
        self.homeURL = root.appendingPathComponent("home", isDirectory: true)
        self.vaultURL = root.appendingPathComponent("nas/ModelVault", isDirectory: true)
        self.dbURL = root.appendingPathComponent("support/catalog.sqlite")
        self.binURL = root.appendingPathComponent("bin", isDirectory: true)
        self.appsURL = root.appendingPathComponent("Applications", isDirectory: true)

        for dir in [homeURL, vaultURL.deletingLastPathComponent(), dbURL.deletingLastPathComponent(), binURL, appsURL] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: baseURL)
    }

    func environment(extraEnv: [String: String] = [:]) -> ProviderEnvironment {
        ProviderEnvironment(
            homeDirectory: homeURL.path,
            envVars: extraEnv,
            searchPaths: [binURL.path],
            applicationDirectories: [appsURL.path],
            hostName: "TestMac.local"
        )
    }

    func installFakeBinary(_ name: String) throws {
        let url = binURL.appendingPathComponent(name)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func installFakeApp(_ bundleName: String) throws {
        let url = appsURL.appendingPathComponent(bundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    @discardableResult
    func writeFile(_ relativeToHome: String, data: Data) throws -> URL {
        let url = homeURL.appendingPathComponent(relativeToHome)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    /// Moves a folder to `elsewhere/<same path>`, as if to another drive, and leaves a link to it in its place. Returns where
    /// the folder is now.
    @discardableResult
    func moveAndLink(_ relativeToHome: String) throws -> URL {
        let link = homeURL.appendingPathComponent(relativeToHome)
        let folder = homeURL.appendingPathComponent("elsewhere/" + relativeToHome)
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: link, to: folder)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        return folder
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Creates a realistic Hugging Face hub cache entry with blobs, refs, relative symlinks, and .DS_Store noise.
    @discardableResult
    func createHuggingFaceModel(org: String = "meta-llama", repo: String = "Llama-3.3-8B-Instruct") throws -> URL {
        let modelDir = homeURL.appendingPathComponent(".cache/huggingface/hub/models--\(org)--\(repo)", isDirectory: true)
        let blobsDir = modelDir.appendingPathComponent("blobs", isDirectory: true)
        let refsDir = modelDir.appendingPathComponent("refs", isDirectory: true)
        let snapDir = modelDir.appendingPathComponent("snapshots/abc123def", isDirectory: true)
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: refsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)

        let weightData = Data(repeating: 0x42, count: 64 * 1024)
        let configData = Data("{\"model_type\": \"llama\", \"quantization\": {\"bits\": 4}}".utf8)
        let weightHash = Self.sha256Hex(weightData)
        let configHash = Self.sha256Hex(configData)

        try weightData.write(to: blobsDir.appendingPathComponent(weightHash))
        try configData.write(to: blobsDir.appendingPathComponent(configHash))
        try Data("abc123def\n".utf8).write(to: refsDir.appendingPathComponent("main"))
        // Add .DS_Store noise to ensure it's ignored
        try Data("junk".utf8).write(to: modelDir.appendingPathComponent(".DS_Store"))

        // Relative symlinks just like real huggingface_hub
        try FileManager.default.createSymbolicLink(
            atPath: snapDir.appendingPathComponent("model.safetensors").path,
            withDestinationPath: "../../blobs/\(weightHash)"
        )
        try FileManager.default.createSymbolicLink(
            atPath: snapDir.appendingPathComponent("config.json").path,
            withDestinationPath: "../../blobs/\(configHash)"
        )
        return modelDir
    }

    /// Creates two Ollama models that share a large weights blob and have distinct config blobs.
    func createOllamaSharedBlobFixtures() throws -> (sharedBlobName: String, uniqueBlob1: String, uniqueBlob2: String) {
        let root = homeURL.appendingPathComponent(".ollama/models", isDirectory: true)
        let blobsDir = root.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)

        let sharedWeights = Data((0..<(128 * 1024)).map { UInt8($0 % 251) })
        let config1 = Data("{\"model\": \"llama3\", \"system\": \"base\"}".utf8)
        let config2 = Data("{\"model\": \"llama3-coder\", \"system\": \"coding\"}".utf8)

        let sharedDigest = "sha256:\(Self.sha256Hex(sharedWeights))"
        let cfg1Digest = "sha256:\(Self.sha256Hex(config1))"
        let cfg2Digest = "sha256:\(Self.sha256Hex(config2))"

        let sharedBlobName = OllamaProvider.blobFileName(fromDigest: sharedDigest)
        let cfg1BlobName = OllamaProvider.blobFileName(fromDigest: cfg1Digest)
        let cfg2BlobName = OllamaProvider.blobFileName(fromDigest: cfg2Digest)

        try sharedWeights.write(to: blobsDir.appendingPathComponent(sharedBlobName))
        try config1.write(to: blobsDir.appendingPathComponent(cfg1BlobName))
        try config2.write(to: blobsDir.appendingPathComponent(cfg2BlobName))

        func writeManifest(model: String, tag: String, cfgDigest: String, cfgSize: Int) throws {
            let mURL = root.appendingPathComponent("manifests/registry.ollama.ai/library/\(model)/\(tag)")
            try FileManager.default.createDirectory(at: mURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let json = """
            {
              "schemaVersion": 2,
              "config": { "mediaType": "application/vnd.docker.container.image.v1+json", "digest": "\(cfgDigest)", "size": \(cfgSize) },
              "layers": [
                { "mediaType": "application/vnd.ollama.image.model", "digest": "\(sharedDigest)", "size": \(sharedWeights.count) }
              ]
            }
            """
            try Data(json.utf8).write(to: mURL)
        }

        try writeManifest(model: "llama3", tag: "8b", cfgDigest: cfg1Digest, cfgSize: config1.count)
        try writeManifest(model: "llama3-coder", tag: "8b", cfgDigest: cfg2Digest, cfgSize: config2.count)

        return (sharedBlobName, cfg1BlobName, cfg2BlobName)
    }

    func createComfyUIFixtures() throws {
        let checkpointData = Data(repeating: 0x7A, count: 48 * 1024)
        let loraData = Data(repeating: 0x33, count: 16 * 1024)
        try writeFile("Documents/ComfyUI/models/checkpoints/flux1-dev-fp8.safetensors", data: checkpointData)
        try writeFile("Documents/ComfyUI/models/loras/cinematic_style.safetensors", data: loraData)
    }

    func createOMLXAndMTPLXFixtures() throws {
        let omlxWeight = Data(repeating: 0x55, count: 40 * 1024)
        try writeFile(".omlx/models/Qwen3-32B-4bit/model-00001-of-00002.safetensors", data: omlxWeight)
        try writeFile(".omlx/models/Qwen3-32B-4bit/model-00002-of-00002.safetensors", data: omlxWeight)
        try writeFile(".omlx/models/Qwen3-32B-4bit/config.json", data: Data("{\"model_type\": \"qwen3\"}".utf8))

        let mtplxWeight = Data(repeating: 0x66, count: 32 * 1024)
        try writeFile(".mtplx/models/deepseek-r1-distill-7b/weights.safetensors", data: mtplxWeight)
    }
}

/// Collects what `TransferEngine.archive` warns about.
actor Warnings {
    private(set) var messages: [String] = []

    func append(_ message: String) { messages.append(message) }
}

/// Stands in for the macOS Trash: a folder in the sandbox that remembers where each item came from.
final class FakeTrash: @unchecked Sendable {
    private let lock = NSLock()
    private let folder: URL
    private var originals: [String: URL] = [:]
    private var refusesItems = false

    init(folder: URL) {
        self.folder = folder
    }

    /// The names of the items in it, as Finder would list them.
    var items: [String] { lock.withLock { originals.keys.sorted() } }

    func refuseItems() { lock.withLock { refusesItems = true } }

    /// Like macOS, gives the item another name if the Trash already has one with its name.
    func moveIn(_ url: URL) throws -> URL {
        try lock.withLock {
            if refusesItems { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var name = url.lastPathComponent
            while originals[name] != nil { name += " 2" }
            let itemURL = folder.appendingPathComponent(name)
            try FileManager.default.moveItem(at: url, to: itemURL)
            originals[name] = url
            return itemURL
        }
    }

    /// Finder's "Put Back".
    func putBack(_ name: String) throws {
        try lock.withLock {
            guard let original = originals[name] else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.moveItem(at: folder.appendingPathComponent(name), to: original)
            originals[name] = nil
        }
    }
}

/// A small volume that, unlike the Mac's own, tells names apart that differ only in case.
struct CaseSensitiveVolume {
    let url: URL
    private let folder: URL

    /// An image of an empty volume. Creating one takes longer than everything else here, so this is done only once.
    private static let emptyImage = Result {
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("ModelVaultTests-\(UUID().uuidString).dmg")
        defer { try? FileManager.default.removeItem(at: image) }
        try hdiutil(["create", "-size", "20m", "-fs", "Case-sensitive HFS+", "-layout", "NONE", "-volname", "ModelVaultTests", image.path])
        return try Data(contentsOf: image)
    }

    /// `mountPoint` is an empty folder, or nil to create one.
    init(at mountPoint: URL? = nil) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelVaultTests-\(UUID().uuidString)")
        url = mountPoint ?? folder.appendingPathComponent("volume")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("volume.dmg")
        do {
            try Self.emptyImage.get().write(to: image)
            try Self.hdiutil(["attach", image.path, "-nobrowse", "-noautoopen", "-mountpoint", url.path])
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Leaves the image where it is if the volume can't be ejected, so that nothing on a mounted volume is deleted.
    func cleanup() {
        guard (try? Self.hdiutil(["detach", url.path, "-force"])) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments + ["-quiet"]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "hdiutil \(arguments[0]) failed")
    }
}

/// Changes one field of a manifest or other JSON file, like someone who edits it by hand.
func setJSONField(_ name: String, to value: Any, in file: URL) throws {
    var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    json[name] = value
    try JSONSerialization.data(withJSONObject: json).write(to: file)
}

extension ArchiveManifest {
    func replacingFiles(_ files: [ModelFileRecord]) -> ArchiveManifest {
        ArchiveManifest(
            archiveId: archiveId, providerId: providerId, displayName: displayName, metadata: metadata, originalRoot: originalRoot,
            originalRelativePath: originalRelativePath, archiveFolderRelativePath: archiveFolderRelativePath, archivedAt: archivedAt,
            totalBytes: totalBytes, files: files, symlinks: symlinks, ollamaBlobDigests: ollamaBlobDigests, isSingleFile: isSingleFile
        )
    }
}
