#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
compiler=(xcrun swiftc -D FINDERHOVER_TEST_READS -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$scratch/cache")
core=(FinderHover/Core/Models/MediaMetadata.swift FinderHover/Core/Extractors/{RegularMetadataFile,ARRIMXFColorEncoding,CanonMXFSignalMetadata,CoreMediaLogMetadata,DJIColorMetadata,GoProGPMFColorMetadata,Insta360ColorMetadata}.swift)
media=(FinderHover/Utilities/DateFormatters.swift FinderHover/Core/Extractors/{MediaExtractor,CanonAcquisitionMetadata,CanonCRMCustomPicture,ARRIRecordedGamma,CameraColorItems,NikonPictureControl,SonyNRTMParser}.swift)
samples_root="${VIDEO_COLOR_SAMPLES_DIR:-}"
SAMPLES=()
collect_samples() {
    local subdir=$1
    shift
    SAMPLES=()
    [[ -n "$samples_root" && -d "$samples_root/$subdir" ]] || return 0
    local ext_args=()
    for ext in "$@"; do
        if ((${#ext_args[@]})); then ext_args+=(-o); fi
        ext_args+=(-iname "*.$ext")
    done
    while IFS= read -r -d '' file; do
        SAMPLES+=("$file")
    done < <(find "$samples_root/$subdir" -maxdepth 2 -type f \( "${ext_args[@]}" \) -print0)
}
run() {
    local suite=$1
    shift
    local compiling=1
    local sources=()
    local arguments=()
    for argument in "$@"; do
        if [[ "$argument" == "--" ]]; then compiling=0; continue; fi
        if (( compiling )); then sources+=("$argument"); else arguments+=("$argument"); fi
    done
    "${compiler[@]}" "scripts/test-$suite.swift" "${sources[@]}" -o "$scratch/test"
    if ((${#arguments[@]})); then
        "$scratch/test" "${arguments[@]}"
    else
        "$scratch/test"
    fi
    echo "PASS $suite"
}
unset BRAW_SAMPLES
run video-color-preferences FinderHover/Settings/VideoColorPreferences.swift
run insta360-color "${core[@]}"
bash scripts/test-dji-color.sh
echo "PASS dji-color"
collect_samples DJI mp4 mov
run dji-integration "${core[@]}" "${media[@]}" -- ${SAMPLES[@]+"${SAMPLES[@]}"}
collect_samples Insta360 mp4 insv
run insta360-integration "${core[@]}" "${media[@]}" -- ${SAMPLES[@]+"${SAMPLES[@]}"}
run apple-log "${core[@]}"
run nikon-picture-control "${core[@]}" FinderHover/Core/Extractors/NikonPictureControl.swift
python3 scripts/test-sony-nrtm.py
echo "PASS sony-nrtm"
python3 scripts/test-video-color-ui.py
echo "PASS video-color-ui"
for suite in arri-gamma camera-color-items canon-acquisition; do
    run "$suite" "${core[@]}" "${media[@]}"
done
collect_samples ARRI mxf
run arri-mxf "${core[@]}" "${media[@]}" -- ${SAMPLES[@]+"${SAMPLES[@]}"}
collect_samples Canon crm
run canon-crm "${core[@]}" "${media[@]}" -- ${SAMPLES[@]+"${SAMPLES[@]}"}
collect_samples Canon mxf
run canon-mxf-signal "${core[@]}" "${media[@]}" -- ${SAMPLES[@]+"${SAMPLES[@]}"}
collect_samples GoPro mp4
run gopro-gpmf "${core[@]}" "${media[@]}" -- ${SAMPLES[@]+"${SAMPLES[@]}"}
