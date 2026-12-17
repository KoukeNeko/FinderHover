#!/bin/bash
# Exercise the CI runner with macOS system Bash and verify every suite finished.
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/home"
unset FH_DJI_ACTION6_INITIAL_ENVELOPE
env HOME="$scratch/home" VIDEO_COLOR_SAMPLES_DIR="" /bin/bash scripts/test-video-color.sh > "$scratch/output" || {
    status=$?
    cat "$scratch/output"
    exit "$status"
}
cat "$scratch/output"
for suite in video-color-preferences insta360-color dji-color dji-integration insta360-integration apple-log nikon-picture-control sony-nrtm video-color-ui arri-gamma arri-mxf camera-color-items canon-acquisition canon-crm canon-mxf-signal gopro-gpmf; do
    grep -Fxq "PASS $suite" "$scratch/output"
done
