#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/finderhover-insta360.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$TEMP_DIR/cache" \
 "$ROOT/FinderHover/Core/Extractors/RegularMetadataFile.swift" \
 "$ROOT/FinderHover/Core/Extractors/Insta360ColorMetadata.swift" \
 "$ROOT/scripts/test-insta360-color.swift" -o "$TEMP_DIR/test"
"$TEMP_DIR/test" "$@"
