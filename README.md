# ModelVault

Native macOS (Swift 6 + SwiftUI) desktop application and CLI for discovering local AI models across Hugging Face, Ollama, oMLX, ComfyUI Desktop, MTPLX, LM Studio, llama.cpp, and custom folders, and safely cold-archiving them to a mounted network share (`/Volumes/...`) with `F_NOCACHE` SHA-256 read-back verification.

See [docs/DESIGN.md](docs/DESIGN.md) for the full architecture and safety protocol.

## Requirements

- macOS 15+
- Xcode / Swift 6 toolchain (zero external package dependencies)

## Build & Run

### Run Tests (including Fault-Injection & Safety Tests)
```bash
swift test
```

### Build & Launch the Desktop App (`ModelVault.app`)
```bash
chmod +x scripts/build-app.sh
./scripts/build-app.sh release
open dist/ModelVault.app
```

Or run directly during development:
```bash
swift run ModelVault
```

### Run the Read-Only Discovery CLI
```bash
swift run modelvault-cli scan
swift run modelvault-cli scan --stray ~/Downloads
swift run modelvault-cli scan --json   # a JSON list of the models; the scan's warnings are on stderr
swift run modelvault-cli vault-status --vault /Volumes/YourShare/ModelVault
swift run modelvault-cli verify --vault /Volumes/YourShare/ModelVault
```
