#!/bin/bash
# Standalone suite; original clips are optional positional arguments.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/finderhover-dji.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$TEMP_DIR/module-cache" \
    "$ROOT/FinderHover/Core/Extractors/RegularMetadataFile.swift" \
    "$ROOT/FinderHover/Core/Extractors/DJIColorMetadata.swift" \
    "$ROOT/scripts/test-dji-color.swift" -o "$TEMP_DIR/test-dji-color"
"$TEMP_DIR/test-dji-color" "$@"
