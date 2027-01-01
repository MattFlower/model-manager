import Foundation
import ModelVaultCore

@main
struct ModelVaultCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            return
        }

        do {
            switch command {
            case "scan":
                try await runScan(args: Array(args.dropFirst()))
            case "vault-status":
                try await runVaultStatus(args: Array(args.dropFirst()))
            case "verify":
                try await runVerify(args: Array(args.dropFirst()))
            case "help", "-h", "--help":
                printUsage()
            default:
                fputs("Unknown command: \(command)\n", stderr)
                printUsage()
                exit(1)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func printUsage() {
        print("""
        modelvault-cli — Local AI Model Discovery & Safe Cold-Archive CLI

        Usage:
          modelvault-cli scan [--json] [--include-stubs] [--stray <dir>] [--custom <dir>]
          modelvault-cli vault-status --vault <path>
          modelvault-cli verify --vault <path>

        scan --json prints the models as a JSON list, and the scan's warnings on stderr.
        """)
    }

    static func runScan(args: [String]) async throws {
        var asJSON = false
        var includeStubs = false
        var strayDirs: [String] = []
        var customDirs: [String] = []
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--json":
                asJSON = true
            case "--include-stubs":
                includeStubs = true
            case "--stray" where i + 1 < args.count:
                i += 1
                strayDirs.append(args[i])
            case "--custom" where i + 1 < args.count:
                i += 1
                customDirs.append(args[i])
            default:
                break
            }
            i += 1
        }

        let config = AppConfig.load()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(
            customFolders: config.customFolders + customDirs, // The scan leaves out repeats.
            includeStrayScanIn: strayDirs
        )

        let stubModels = scan.models.filter(\.isMetadataStub)
        let visibleModels = includeStubs ? scan.models : scan.models.filter { !$0.isMetadataStub }

        if asJSON {
            // Not in the JSON, because scripts expect it to be a list of models.
            for warning in scan.warnings {
                fputs("\(warning.text)\n", stderr)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(visibleModels)
            print(String(data: data, encoding: .utf8) ?? "[]")
            return
        }

        print("Discovered \(visibleModels.count) local model(s) across \(scan.roots.count) root(s)")
        print("Total local disk usage: \(ByteFormatting.format(scan.totalLocalAllocatedBytes))")
        if !includeStubs && !stubModels.isEmpty {
            let stubBytes = stubModels.reduce(Int64(0)) { $0 + $1.allocatedBytes }
            print("Hidden \(stubModels.count) Hugging Face metadata stub(s) (\(ByteFormatting.format(stubBytes))); pass --include-stubs to show them.")
        }
        var archives = KnownArchives.none
        if let vaultPath = config.vaultPath, !vaultPath.isEmpty, visibleModels.contains(where: \.usesHuggingFaceSharedStore) {
            let vault = VaultStore(rootPath: vaultPath)
            archives = KnownArchives(in: vault, index: vault.loadManifestIndex)
        }
        let neededByArchives = SharedFilesNeededByArchives(of: visibleModels, by: archives)
        switch archives.error {
        case nil:
            break
        case VaultStoreError.vaultNotMounted?:
            print("The vault can't be reached. Reclaimable sizes may include shared Hugging Face files that its archives need.")
        case let error?:
            print("Not every archive in the vault can be read, so no shared Hugging Face file counts as reclaimable. (\(MessageText.message(of: error)))")
        }
        for warning in scan.warnings {
            print(warning.text)
        }
        print("")

        if visibleModels.isEmpty {
            print("No local models found in standard locations.")
            return
        }

        let grouped = Dictionary(grouping: visibleModels, by: \.providerId)
        for providerId in ProviderID.allCases {
            guard let items = grouped[providerId], !items.isEmpty else { continue }
            let status = scan.installStatuses[providerId] ?? .unknown
            let statusTag = status == .notInstalled ? " [APP NOT INSTALLED]" : ""
            // Counted for the whole group, because a file shared only by listed models is freed once all of them are removed.
            let subtotal = ProviderRegistry.computeBatchReclaimableBytes(
                selected: items,
                sharedBlobRefCounts: scan.sharedBlobRefCounts,
                keptBlobPaths: neededByArchives.paths(whenArchiving: items)
            ).reclaimableBytes
            print("== \(providerId.displayName)\(statusTag) (\(items.count) models, \(ByteFormatting.format(subtotal)) reclaimable) ==")
            for m in items {
                let sharedNote = m.sharedBytes > 0 ? " (+\(ByteFormatting.format(m.sharedBytes)) shared)" : ""
                let incompleteNote = m.hasIncompleteFiles ? " [INCOMPLETE]" : ""
                let quantNote = m.metadata.quantization.map { " [\($0)]" } ?? ""
                // On one line, because a line break in a file's name could look like the start of a warning or another model.
                print(String(
                    format: "  %-48s %10s%@%@%@",
                    (MessageText.singleLine(m.displayName) as NSString).utf8String!,
                    (ByteFormatting.format(m.allocatedBytes) as NSString).utf8String!,
                    sharedNote,
                    quantNote,
                    incompleteNote
                ))
            }
            print("")
        }
    }

    static func runVaultStatus(args: [String]) async throws {
        guard let vaultPath = flagValue("--vault", in: args) ?? AppConfig.load().vaultPath else {
            fputs("Specify --vault <path> or configure a vault in the app.\n", stderr)
            exit(1)
        }
        let vault = VaultStore(rootPath: vaultPath)
        guard vault.isInitialized else {
            fputs("Vault is NOT mounted or not initialized: \(vaultPath)\n", stderr)
            exit(1)
        }
        let index = try vault.loadManifestIndex()
        let totalArchived = index.manifests.reduce(Int64(0)) { $0 + $1.totalBytes }
        let stale = vault.listStaleStagingEntries()
        print("Vault: \(vaultPath)")
        print("Archived models: \(index.manifests.count) (\(ByteFormatting.format(totalArchived)))")
        if let free = PathHelpers.availableCapacityBytes(at: vaultPath) {
            print("Volume free space: \(ByteFormatting.format(free))")
        }
        if !stale.isEmpty {
            print("Stale staging directories: \(stale.count)")
        }
        let incomplete = index.manifests.filter(\.isIncomplete)
        if !incomplete.isEmpty {
            print("Incomplete archives: \(incomplete.count)")
            for manifest in incomplete {
                let advice = manifest.isFixedByArchivingAgain
                    ? " Restore it on a Mac that still has those files, then archive it again." : ""
                print("  [WARN] \(MessageText.singleLine(manifest.displayName)): holds only links to \(manifest.linksToUnarchivedFiles.count) of its files.\(advice)")
            }
        }
        if !index.corruptFiles.isEmpty {
            fputs("Corrupt/unreadable index files: \(index.corruptFiles.count)\n", stderr)
            for item in index.corruptFiles {
                fputs("  [FAIL] \(MessageText.singleLine(item.fileName)): \(MessageText.singleLine(item.errorDescription))\n", stderr)
            }
            exit(1)
        }
    }

    static func runVerify(args: [String]) async throws {
        guard let vaultPath = flagValue("--vault", in: args) ?? AppConfig.load().vaultPath else {
            fputs("Specify --vault <path> or configure a vault in the app.\n", stderr)
            exit(1)
        }
        let vault = VaultStore(rootPath: vaultPath)
        guard vault.isInitialized else {
            fputs("Vault is NOT mounted or not initialized: \(vaultPath)\n", stderr)
            exit(1)
        }
        let db = try CatalogDatabase()
        let engine = TransferEngine(vault: vault, database: db)
        let index = try vault.loadManifestIndex()
        print("Verifying \(index.manifests.count) archived model(s)...")
        var failures = 0
        for bad in index.corruptFiles {
            failures += 1
            print("  [FAIL] index/\(MessageText.singleLine(bad.fileName)): \(MessageText.singleLine(bad.errorDescription))")
        }
        for manifest in index.manifests {
            let report = try await engine.verifyArchive(manifest: manifest)
            if !report.isHealthy {
                failures += 1
            }
            print(resultLine(for: report))
        }
        if failures > 0 {
            exit(1)
        }
    }

    /// What `verify` prints about one archive. It's always one line, because a line break in a name or path from the share
    /// could look like the start of another archive's result.
    static func resultLine(for report: VerificationReport) -> String {
        let name = MessageText.singleLine(report.modelName)
        if report.isHealthy {
            return "  [OK]   \(name) (\(report.verifiedFileCount) files, \(ByteFormatting.format(report.totalBytesVerified)))"
        }
        return "  [FAIL] \(name): \(report.mismatches.map(MessageText.singleLine).joined(separator: "; "))"
    }

    static func flagValue(_ name: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
}
