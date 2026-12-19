# ModelVault common development and operational recipes

set shell := ["bash", "-euo", "pipefail", "-c"]

# List available recipes
default:
    @just --list

# Run the full unit, roundtrip, and fault-injection test suite
test:
    swift test

# Build release ModelVault.app bundle in dist/ModelVault.app
build:
    ./scripts/build-app.sh release

# Build debug ModelVault.app bundle in dist/ModelVault.app
build-debug:
    ./scripts/build-app.sh debug

# Build release ModelVault.app and launch it
run: build
    open dist/ModelVault.app

# Alias for launching the already-built app bundle without rebuilding
open:
    open dist/ModelVault.app

# Run the SwiftUI app directly via SwiftPM (debug)
dev:
    swift run ModelVault

# Build release ModelVault.app and install it into /Applications
install: build
    rm -rf /Applications/ModelVault.app
    cp -R dist/ModelVault.app /Applications/ModelVault.app
    @echo "Installed /Applications/ModelVault.app"

# Run a read-only CLI scan of local models
scan *args:
    swift run modelvault-cli scan {{args}}

# Scan a folder (default: ~/Downloads) for stray unclaimed model files
scan-stray dir="~/Downloads":
    swift run modelvault-cli scan --stray "{{dir}}"

# Show vault status (uses configured vault path unless overridden)
vault-status *args:
    swift run modelvault-cli vault-status {{args}}

# Scrub & verify SHA-256 checksums of all archived models on the share
verify *args:
    swift run modelvault-cli verify {{args}}

# Clean build artifacts and dist/
clean:
    rm -rf .build dist
