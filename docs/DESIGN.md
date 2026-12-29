# ModelVault — Native macOS Local AI Model Manager & Cold Archive

- **Working Name:** ModelVault
- **Platform:** Native macOS 15+ (Swift 6 + SwiftUI + AppKit)
- **Archive Mode:** Cold archive (offload to free local SSD space; restore locally on demand)
- **Storage Target:** Mounted macOS network volumes (SMB / NFS under `/Volumes/...`)
- **Distribution:** Direct-signed (non-App-Store sandboxed) macOS app

---

## 1. Problem & Design Goals

Local AI models quickly consume hundreds of gigabytes across fragmented locations — Hugging Face caches, Ollama's content-addressed blob store, oMLX directories, ComfyUI Desktop model folders, and orphaned directories left behind by uninstalled tools like `mtplx`. Moving them manually in Finder is slow, error-prone, and dangerous:

- **Shared blobs break naive moves:** Deleting an Ollama model's blobs without reference-counting corrupts other local Ollama models sharing the same weights.
- **Symlinks break on SMB:** Hugging Face caches rely on relative symlinks (`snapshots/* -> ../../blobs/*`), which many SMB servers mangle or reject.
- **Partial transfers risk data loss:** Multi-gigabyte copies over Wi-Fi/SMB can drop mid-flight, stall on macOS sleep, or silently pass OS buffer caches before failing on the NAS.
- **Uninstalled apps leave hidden bloat:** Tools like `mtplx` leave tens of gigabytes in `~/.mtplx/models` even after the app is gone.

### Core Design Principles

1. **Zero Data Loss (Verify Before Delete):** Never delete local files until every archived file has been copied to staging, independently read back from the NAS (bypassing macOS cache via `F_NOCACHE`), verified by SHA-256, and atomically committed.
2. **Provider-Aware Semantics:** Each model ecosystem has an explicit adapter that understands its directory structure, configuration files, symlinks, and blob sharing.
3. **Self-Describing, Offline-Browsable Vault:** The network share holds human-readable manifests so archives survive Mac wipes; a local SQLite mirror, with a separate list for each vault (by its path, and by the ID in its `vault.json` in case another share is mounted there), lets you browse archived models even when the NAS is disconnected.
4. **Native macOS Ergonomics:** Lightweight SwiftUI UI, instant Finder integration, automatic `/Volumes` mount/unmount tracking, and sleep prevention during active transfers.

---

## 2. System Architecture

The application is split into a pure, UI-independent Swift library (`ModelVaultCore`), a native SwiftUI macOS desktop app (`ModelVaultApp`), and a CLI (`ModelVaultCLI`) sharing the same core for scanning, diagnostics, and automation.

```text
ModelVault/
├── Package.swift
├── Sources/
│   ├── ModelVaultCore/        # Pure Swift 6 domain, providers, transfer engine, vault store, catalog, guards
│   ├── ModelVaultCLI/         # CLI utility (`modelvault scan`, `archive`, `restore`, `verify`)
│   └── ModelVaultApp/         # Native macOS SwiftUI desktop app
└── Tests/
    ├── ModelVaultCLITests/    # CLI output tests
    └── ModelVaultCoreTests/   # Provider unit tests, refcounting, symlink roundtrips, fault-injection tests
```

---

## 3. Provider Adapter Architecture

Supported built-in providers:

1. **Hugging Face Hub** (`$HF_HOME/hub`, `$HUGGINGFACE_HUB_CACHE`, `~/.cache/huggingface/hub`): groups `models--<org>--<repo>/`, preserves relative symlinks in `archive-manifest.json` instead of writing symlinks to SMB, flags `.incomplete` downloads.
   - **Shared blob store** (`huggingface_hub` 1.32+): Xet downloads live once at `hub/blobs/<xx>/<xet-hash>`, and a repo's `blobs/<etag>` is a symlink to that file. These blobs are scanned, archived and verified as files of the repo, and restored as regular repo-local blobs. A blob used by another repo, or hard-linked from elsewhere, is not counted as reclaimable. Like cleanup, scans check every link of every repo in the cache for this, because `.refs` may leave out a repo; if part of the cache can't be read, no shared blob counts as reclaimable.
   - **Incomplete archives:** versions before shared-store support archived such a repo as symlinks only. An archive with a symlink that leads out of the repo folder is reported as incomplete in the app, `vault-status`, and pre-flight; it fails verification and can't be used to free the local copy. If its links are the ones Hugging Face creates, from `blobs/` to the shared store, restoring it while the linked files are still on the Mac and then archiving again fixes it. Shared blobs that such an archive needs are not counted as reclaimable in pre-flight, in the app's totals for a selection, or in the subtotals of `modelvault-cli scan`, unless archiving the selection would replace the archive in time. The app archives a selection in an order that lets cleanup free all of its shared blobs, if there is one. (It may miss one if a selected repo has a link to a hard link in another.) For the sizes, `scan` reads the configured vault if a listed repo uses the shared store, and says so if the vault can't be reached. The app then uses the archives it last saw, or after a restart those that the vault's index listed when it was last read. While the app is reading the vault, no shared blob counts as reclaimable in a selection.
2. **Ollama** (`$OLLAMA_MODELS`, `~/.ollama/models`): content-addressed manifest + blob graph with global reference counting across all local models. Older Ollama versions keep manifests as files in `manifests/`; current ones use `manifests-v2/`, where each is a link to a manifest in `blobs/` (or to a list of manifests, of which only some may be downloaded), and write some models, such as pulled ones, to both. The manifests of one name in Ollama are one model here, which uses every blob that any of them names, including the linked manifest itself. The model's ID is its path in `manifests/` even if it is only in `manifests-v2/`, so that its archive still matches when Ollama moves it. `ollama.com` and `registry.ollama.ai` are the same registry to Ollama, so the ID always has `manifests/registry.ollama.ai/`, even if the manifest is in `manifests/ollama.com/`. If both models folders have the same `blobs/`, because it is a link in one of them, the models of both count as users of a file there. Computes both Total Size and Reclaimable Size. Scans count the users of a blob like cleanup does (step 6 of archiving), so if any manifest can't be read, every blob in that models folder counts as shared, and the app and `modelvault-cli scan` say why. Deduplicates archived blobs in NAS `ollama-blobs/`. Verifying an archive also reads its manifests and fails if they name a blob that the archive doesn't list, even if another archive has that blob, because restoring wouldn't bring it back. Such an archive comes from a model that already lacked the blob, or from an older version if `ollama pull` had updated the model after the scan. It can still be used to free a local copy that lacks the same blobs, because nothing is lost. An archive that lists no manifest at all, or one that can't be read, also fails and can't be used for that. Checks `127.0.0.1:11434/api/ps` when Ollama is running.
3. **oMLX** (`~/.omlx/settings.json` custom dirs + `~/.omlx/models`): deduplicates overlapping roots with Hugging Face.
4. **ComfyUI Desktop** (`~/Library/Application Support/ComfyUI/extra_models_config.yaml`, `~/ComfyUI-Shared/models`, `~/ComfyUI-Installs/*/models`, `~/Documents/ComfyUI/models`): preserves category tags (`checkpoints`, `loras`, `vae`, `controlnet`, etc.) and exact relative subpaths.
5. **MTPLX** (`$MTPLX_MODEL_DIR`, `~/.mtplx/models`): checks installation status and marks leftover directories from uninstalled apps as **Orphaned / App Not Installed**.
6. **Additional Built-Ins** (shown only when present): LM Studio (`~/.lmstudio/models`, `~/.cache/lm-studio/models`), `llama.cpp` (`~/Library/Caches/llama.cpp`), Whisper (`~/.cache/whisper`), PyTorch (`~/.cache/torch/hub/checkpoints`), Jan, GPT4All, Draw Things, DiffusionBee.
7. **Custom Folders & Stray Model Finder**: user-added directories and optional heuristic scan grouping sharded `.safetensors` / `.gguf` / `.ckpt` / `.onnx` / `.mlmodelc` files.

**Hard links:** scans of every provider record the device and inode number of files that have several names. Total disk usage counts such a file once, as does each provider's disk usage in the app, and a selection's reclaimable size includes it only if every name of the file, and every model that uses it, is in the selection. If a selected model's folder holds Ollama's `blobs/` or Hugging Face's shared store, the names there go with that folder, whichever models use them, but a name elsewhere still keeps the file. The check before archiving looks for hard links on disk again, so that its preview also knows about those made or removed since the scan.

**Overlapping scan locations:** locations with the same path are scanned once. If one location is inside another, both are scanned, because each can find models that the other doesn't. Two models may then list the same file; totals compare files by path and count it once. A stray scan leaves out the locations of providers and custom folders, but not those of other stray scans. If a provider location or custom folder, or a link that leads to one, is inside a folder that would otherwise be one stray model, that folder's files are listed one by one instead, because removing the whole folder would remove the location's models or the link to them.

**Linked scan locations:** if a location is a symlink, such as after moving `~/.omlx/models` to another drive, the folder it leads to is scanned. The models keep the location's own path in their IDs, so they still match archives made before the move. They are archived, removed and restored in the folder the link leads to. The exception is a stray scan of a link to a folder that is itself one model: that model is identified by the folder's real path.

**Model IDs:** a model is identified by `<provider>:<location>:<path in the location>`. Archiving a model again replaces the archives with the same ID, so two models must never share one. The ID is therefore always worked out from where the model is, or for an archive from the `originalRoot` and `originalRelativePath` in its manifest, and can't be set to anything else. `%` and `:` in the location are written as `%25` and `%3A`; otherwise `B:C.gguf` in `A` and `C.gguf` in `A:B` would have the same ID. The `modelKey` in a manifest is only there for older versions of the app, which don't escape anything: they delete the archives whose `modelKey` is the ID of a model that they archive. If they could give the ID to another model, `modelKey` starts with `v2:`, which no ID does. They then list the archive separately from its model instead. An Ollama archive's `modelKey` keeps `manifests/ollama.com/` if its manifest was there, because to older versions that is another model than the one in `manifests/registry.ollama.ai/`.

---

## 4. Network Share Vault Layout

```text
/Volumes/<Share>/ModelVault/
├── vault.json
├── .staging/<transfer-uuid>/              # also <uuid>-deleting-<archive-uuid>/, then <uuid>-deleted/, while an archive is deleted
├── index/<archive-uuid>.json
├── ollama-blobs/sha256-<digest>
└── archives/<provider-id>/<slug>--<short-uuid>/
    ├── archive-manifest.json
    └── payload/
```

---

## 5. Safe Transactional Transfer Protocol

1. **Pre-Flight:** Volume mounted & writable, free-space buffer check (`max(5 GB, 5%)` NAS; `10 GB` local restore), running process & open-file check, duplicate check. For Ollama, also the check of the manifests in step 3: a model that fails it can't be archived, and pre-flight says why, but the rest of the selection can.
2. **Sleep Prevention:** `IOPMAssertionCreateWithName` (`kIOPMAssertionTypePreventUserIdleSystemSleep`).
3. **Staging:** Sequential chunked copy (4–8 MB chunks) with streaming `CryptoKit.SHA256`, ignoring `.DS_Store` / `._*`, persisting per-file resume checkpoints in SQLite. An Ollama model is archived only if its manifests still name the blobs that the scan found, it has no other manifest that is new or can't be read, and no blob that was missing then has been downloaded since, because `ollama pull` may have updated it. This is checked before copying, and in the copied manifest before the commit, so that an archive that lacks files never replaces an older one.
4. **Read-Back Verification:** Independent read-back from NAS with `F_NOCACHE` verifying exact byte size and SHA-256 against source. Any mismatch aborts immediately without touching local files.
5. **Atomic Commit:** Move staged files into final archive / `ollama-blobs/`, write `archive-manifest.json` and `index/<uuid>.json` via write-temp-and-rename.
6. **Local Cleanup:** Direct verified delete by default (optional Trash mode); for Ollama, check the blobs that the local manifest names once more as in step 3, then delete the model's local manifests in both folders first and only blobs that no other local model uses, including those in the other models folder if that has the same `blobs/` now, even if it wasn't there in the scan, such as on a disk that was connected later (if any manifest, or a folder in `manifests/` or `manifests-v2/`, can't be read, or the other models folder may have had the same `blobs/` in the scan and is gone, a model there might use any blob, so all of them are kept, pre-flight warns about it, and the audit log says so). The uses are counted again right before each blob is deleted, because `ollama pull` or `ollama create` may have added a model by then; Ollama has no lock on disk that would rule this out completely. If a manifest can't be read by then, the blobs that are left are kept. A blob that the archive lacks, because its download finished only after the last check, is kept too, and the audit log names it. For Hugging Face, delete the repo folder first and then only shared-store blobs that no other repo in the cache links to (every link of every repo is checked on disk before the repo folder is deleted, because `.refs` may be incomplete) and that no `.refs` entry still links to (checked under the blob's `.lock`), and that no incomplete archive in the vault links to (every archive folder's own `archive-manifest.json` is read too, because `index/` may leave out an archive or some of its links, or list a different one in its folder; if an archive's two manifests differ, the links of both count; an archive that a deletion moved to `.staging/` but must keep counts too); kept when in doubt, such as when an archive's manifest can't be read. The other repos and then the archives are checked once more right before the blobs are deleted, because there may be new links by then, such as in an archive that another computer saved.
   - **Trash mode, Hugging Face:** before the repo folder goes to the Trash, its links to shared-store blobs are replaced with hard links to the same files, so the folder is one Trash item and "Put Back" restores a working model. Blobs that would be deleted in direct mode then only lose their name in the store. A blob that other repos still use is hard-linked too, so its space is reclaimed only once those repos and the Trash no longer hold it. A repo that was put back holds its own weights, so it doesn't keep a blob in the store: cleanup ignores a link in another repo, in `.refs` or in an archive if it leads to a hard link that stays on disk, so not to one in the store or in the repo being removed. An archive's link with a `..` after its start keeps the blob in any case, because only restoring the archive could tell where it leads. A blob that can't be hard-linked (such as a store on another volume) goes to the Trash as a separate item, and the audit log lists what to put back together. That list is saved before the repo folder moves, and nothing goes to the Trash if it can't be saved; the entry for the finished cleanup then replaces it, with the names the items got in the Trash.
7. **Restore:** Stage to local APFS temp dir -> verify SHA-256 -> reconstruct symlinks / place Ollama blobs before the model's manifests and links to manifests -> atomic rename. For Ollama, then delete the manifests that a replaced local copy had in other places, because Ollama might use one of those instead. Keeps NAS archive copy by default (optional move-back). Blocked if it would replace a local copy with an incomplete archive whose linked files are missing; this is checked in pre-flight and again just before the local copy is removed.
8. **Archive Deletion:** Move the archive folder to a unique name in `.staging/` and check there that it still holds the archive to delete, because another computer can replace the folder until it is moved. If it holds a different archive, move it back. Then remove the index entry, rename the moved folder to show that it isn't needed any more, and delete it. If some of its files can't be deleted, the rest of the deletion still finishes, the app shows an error with the folder's place in `.staging/`, and the audit log gets a failed entry. The app lists that folder under Transfers, where it can be discarded, and tries to delete it again whenever it deletes an archive or archives a model; the archive isn't put back in the index, because it may lack files. An interruption before that rename can leave a different archive in `.staging/`, or one that `index/` still lists (in any `.json` file there that isn't hidden, whatever its name), so discarding temporary files refuses to delete a folder that may hold one, and the app doesn't try again by itself either. If the archive folder is a link to something that doesn't exist and its name ends with the archive's ID, only the link is deleted, because it would keep the app from reading every archive. It is first renamed to a hidden name in the same folder and checked there, for the same reason as a folder, and renamed back if the index entry can't be removed. If it was replaced or leads somewhere again by then, nothing is deleted. Its target may be on a disk that isn't connected, so the app and the audit log say where the archive's files may still be. If the hidden link can't be deleted, the rest of the deletion still finishes, and both say so and give the link's hidden name. After that, for Ollama, remove only the files in `ollama-blobs/` that no other archive uses (counted across `index/` and every archive folder's own `archive-manifest.json`, as in step 6; a file counts as used if a manifest names it in either `ollamaBlobDigests` or `files`, even with a path such as `./<name>`, or in another case if the share ignores case). If any archive can't be read, all of them are kept and the audit log says so. Also applies when archiving a model again replaces its older archive, and to move-back. If the older archive can't be deleted, archiving still succeeds; the app shows a warning with the folder that is left and the reason, and the audit log gets a failed entry.
