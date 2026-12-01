#!/usr/bin/env python3
"""Build the Swift parser for macOS 14 and test it with temporary synthetic MP4 fixtures.

Run: python3 scripts/test-sony-nrtm.py
Only Python's standard library and the installed Apple Swift toolchain are used.
No original media, ExifTool, ffprobe, or persistent fixture files are required.
"""

from __future__ import annotations

import os
import platform
import re
import shutil
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
PARSER = ROOT / "FinderHover" / "Core" / "Extractors" / "SonyNRTMParser.swift"
MODEL = ROOT / "FinderHover" / "Core" / "Models" / "MediaMetadata.swift"
ARRI_MXF = ROOT / "FinderHover" / "Core" / "Extractors" / "ARRIMXFColorEncoding.swift"
CANON_MXF = ROOT / "FinderHover" / "Core" / "Extractors" / "CanonMXFSignalMetadata.swift"
GOPRO_GPMF = ROOT / "FinderHover" / "Core" / "Extractors" / "GoProGPMFColorMetadata.swift"
INSTA360 = ROOT / "FinderHover" / "Core" / "Extractors" / "Insta360ColorMetadata.swift"
DJI_COLOR = ROOT / "FinderHover" / "Core" / "Extractors" / "DJIColorMetadata.swift"
CLI = ROOT / "scripts" / "parse-sony-nrtm.swift"
TARGET = f"{platform.machine()}-apple-macosx14.0"


def box(kind: bytes, payload: bytes) -> bytes:
    assert len(kind) == 4
    return (len(payload) + 8).to_bytes(4, "big") + kind + payload


def extended_box(kind: bytes, payload: bytes) -> bytes:
    assert len(kind) == 4
    return (1).to_bytes(4, "big") + kind + (len(payload) + 16).to_bytes(8, "big") + payload


def ftyp() -> bytes:
    return box(b"ftyp", b"isom" + (0).to_bytes(4, "big") + b"isom")


def moov() -> bytes:
    matrix = struct.pack(">9I", 0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000)
    mvhd = (
        b"\0\0\0\0"              # version / flags
        + struct.pack(">4I", 0, 0, 1000, 0)  # creation, modification, timescale, duration
        + struct.pack(">I", 0x00010000)       # rate
        + struct.pack(">H", 0x0100)            # volume
        + b"\0" * 10                          # reserved
        + matrix
        + b"\0" * 24                          # predefined
        + struct.pack(">I", 1)                 # next_track_ID
    )
    return box(b"moov", box(b"mvhd", mvhd))


def handler(handler_type: bytes) -> bytes:
    assert len(handler_type) == 4
    # FullBox(version/flags), pre_defined, handler_type, reserved[3], name.
    return box(b"hdlr", b"\0\0\0\0" + b"\0\0\0\0" + handler_type + b"\0" * 12 + b"Sony NRT\0")


def sony_item(name: str, value: str) -> str:
    return f'<Item name="{name}" value="{value}"/>'


def xml_document(items: list[str], *, root_prefix: str = "") -> bytes:
    if root_prefix:
        root_open = f'<{root_prefix}:NonRealTimeMeta xmlns:{root_prefix}="urn:sony">'
        root_close = f'</{root_prefix}:NonRealTimeMeta>'
        acquisition_open = f'<{root_prefix}:AcquisitionRecord>'
        group_open = f'<{root_prefix}:Group>'
        item_xml = [item.replace("<Item ", f"<{root_prefix}:Item ").replace("/>" , "/>" ) for item in items]
        group_close = f'</{root_prefix}:Group>'
        acquisition_close = f'</{root_prefix}:AcquisitionRecord>'
    else:
        root_open = '<NonRealTimeMeta xmlns="urn:sony">'
        root_close = '</NonRealTimeMeta>'
        acquisition_open = '<AcquisitionRecord>'
        group_open = '<Group>'
        item_xml = items
        group_close = '</Group>'
        acquisition_close = '</AcquisitionRecord>'
    text = root_open + acquisition_open + group_open + "".join(item_xml) + group_close + acquisition_close + root_close
    return text.encode("utf-8")


def nrtm_meta(xml: bytes | None, *, handler_type: bytes = b"nrtm", extra_children: bytes = b"") -> bytes:
    payload = b"\0\0\0\0" + handler(handler_type) + extra_children
    if xml is not None:
        # The Sony file uses a FullBox XML payload and trailing NUL alignment bytes.
        payload += box(b"xml ", b"\0\0\0\0" + xml + b"\0\0")
    return box(b"meta", payload)


def mp4(*parts: bytes) -> bytes:
    return ftyp() + moov() + b"".join(parts)


class ParserTests(unittest.TestCase):
    binary: Path
    temp: tempfile.TemporaryDirectory[str]
    serial = 0

    @classmethod
    def setUpClass(cls) -> None:
        cls.temp = tempfile.TemporaryDirectory(prefix="finderhover-nrtm-tests-")
        root = Path(cls.temp.name)
        cls.binary = root / "parse-sony-nrtm"
        module_cache = root / "module-cache"
        module_cache.mkdir()
        swiftc = shutil.which("swiftc")
        if not swiftc:
            xcrun = shutil.which("xcrun")
            if not xcrun:
                raise RuntimeError("Apple Swift compiler is unavailable (swiftc/xcrun not found)")
            swiftc = subprocess.check_output([xcrun, "--find", "swiftc"], text=True).strip()
        command = [
            swiftc,
            "-swift-version", "5", "-default-isolation", "MainActor",
            "-target", TARGET,
            "-module-cache-path", str(module_cache),
            str(PARSER.with_name("RegularMetadataFile.swift")), str(PARSER), str(CLI),
            "-o", str(cls.binary),
        ]
        result = subprocess.run(command, text=True, capture_output=True, timeout=120)
        if result.returncode:
            raise RuntimeError("Swift parser build failed:\n" + result.stdout + result.stderr)

        cls.integration_binary = root / "sony-model-integration"
        integration_source = root / "SonyModelIntegration.swift"
        integration_source.write_text(r'''import Foundation
@main
struct SonyModelIntegration {
    static func main() async {
        guard CommandLine.arguments.count == 2 else { exit(64) }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let values = await SonyNRTMParser.extract(from: url) else { print("PARSE_FAILED"); exit(1) }
        let secondRead = await SonyNRTMParser.extract(from: url)
        guard values == secondRead else { print("CACHE_MISMATCH"); exit(1) }
        guard values.nrtmMetadataFound else { print("NO_SONY_NRTM"); return }
        let color = VideoColorMetadata(sonyGammaValues: values.gamma,
                                       sonyGamutValues: values.gamut,
                                       codingEquations: values.codingEquations)
        let video = VideoMetadata(duration: nil, resolution: nil, codec: nil, frameRate: nil,
                                  bitrate: nil, videoTracks: nil, audioTracks: nil, hdrFormat: nil,
                                  colorPrimaries: nil, transferFunction: nil, colorMetadata: color,
                                  chapterCount: nil, subtitleTracks: nil, attachmentCount: nil,
                                  containerFormat: nil)
        print("HAS_DATA=\(video.hasData)")
        print("HDR=\(video.hdrFormat ?? "nil")")
        print("GAMMA_RAW=\(color?.gamma?.originalValues.joined(separator: "|") ?? "missing")")
        print("GAMMA_CLASS=\(color?.gamma?.classification?.rawValue ?? "unknown")")
        print("GAMUT_RAW=\(color?.gamut?.originalValues.joined(separator: "|") ?? "missing")")
        print("GAMUT_CLASS=\(color?.gamut?.classification?.rawValue ?? "unknown")")
        print("CODING=\(color?.codingEquations.joined(separator: "|") ?? "missing")")
    }
}''', encoding="utf-8")
        integration_command = [swiftc, "-swift-version", "5", "-default-isolation", "MainActor",
                               "-target", TARGET, "-module-cache-path", str(module_cache),
                               str(PARSER.with_name("RegularMetadataFile.swift")), str(PARSER), str(MODEL), str(ARRI_MXF), str(CANON_MXF), str(GOPRO_GPMF), str(INSTA360), str(DJI_COLOR), str(integration_source), "-o", str(cls.integration_binary)]
        integration_result = subprocess.run(integration_command, text=True, capture_output=True, timeout=120)
        if integration_result.returncode:
            raise RuntimeError("Swift model integration build failed:\n" + integration_result.stdout + integration_result.stderr)

    @classmethod
    def tearDownClass(cls) -> None:
        cls.temp.cleanup()

    def run_fixture(self, data: bytes, *, exit_code: int = 0) -> str:
        self.__class__.serial += 1
        path = Path(self.temp.name) / f"fixture-{self.serial}.mp4"
        path.write_bytes(data)
        return self.run_path(path, exit_code=exit_code)

    def run_path(self, path: Path, *, exit_code: int = 0) -> str:
        env = os.environ.copy()
        result = subprocess.run(
            [str(self.binary), str(path)],
            text=True,
            capture_output=True,
            timeout=10,
            env=env,
        )
        self.assertEqual(result.returncode, exit_code, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def run_model(self, data: bytes) -> str:
        self.__class__.serial += 1
        path = Path(self.temp.name) / f"model-fixture-{self.serial}.mp4"
        path.write_bytes(data)
        result = subprocess.run([str(self.integration_binary), str(path)], text=True,
                                capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def test_video_model_exposes_sony_values_and_normalizations(self) -> None:
        xml = xml_document([
            sony_item("CaptureGammaEquation", "s-log3-cine"),
            sony_item("CaptureColorPrimaries", "s-gamut3-cine"),
            sony_item("CodingEquations", "rec709"),
        ])
        output = self.run_model(mp4(nrtm_meta(xml)))
        self.assertIn("HAS_DATA=true", output)
        self.assertIn("GAMMA_RAW=s-log3-cine", output)
        self.assertIn("GAMMA_CLASS=sonySLog3", output)
        self.assertIn("GAMUT_RAW=s-gamut3-cine", output)
        self.assertIn("GAMUT_CLASS=sonySGamut3Cine", output)
        self.assertIn("CODING=rec709", output)
        self.assertIn("HDR=nil", output)

    def test_model_does_not_classify_unknown_values_or_rec709_as_sdr(self) -> None:
        xml = xml_document([
            sony_item("CaptureGammaEquation", "vendor-log-curve-unknown"),
            sony_item("CaptureColorPrimaries", "vendor-gamut-unknown"),
            sony_item("CodingEquations", "rec709"),
        ])
        output = self.run_model(mp4(nrtm_meta(xml)))
        self.assertIn("GAMMA_RAW=vendor-log-curve-unknown", output)
        self.assertIn("GAMMA_CLASS=unknown", output)
        self.assertIn("GAMUT_RAW=vendor-gamut-unknown", output)
        self.assertIn("GAMUT_CLASS=unknown", output)
        self.assertIn("HDR=nil", output)

    def test_video_without_sony_metadata_has_no_sony_classification(self) -> None:
        self.assertIn("NO_SONY_NRTM", self.run_model(mp4(box(b"mdat", b"data"))))

    def test_valid_sony_nrtm_preserves_independent_values(self) -> None:
        xml = xml_document([
            sony_item("CaptureGammaEquation", "s-log3-cine"),
            sony_item("CaptureColorPrimaries", "s-gamut3-cine"),
            sony_item("CodingEquations", "rec709"),
        ])
        output = self.run_fixture(mp4(box(b"mdat", b"not scanned"), nrtm_meta(xml)))
        self.assertIn("CaptureGammaEquation (gamma): s-log3-cine", output)
        self.assertIn("CaptureColorPrimaries (gamut/primaries): s-gamut3-cine", output)
        self.assertIn("CodingEquations: rec709", output)
        self.assertNotIn("SDR", output)
        read = re.search(r"read (\d+) bytes; mdat and unknown payloads were skipped", output)
        self.assertIsNotNone(read, output)
        self.assertLess(int(read.group(1)), len(mp4(box(b"mdat", b"not scanned"), nrtm_meta(xml))))

    def test_valid_mp4_without_nrt_metadata_reports_missing(self) -> None:
        output = self.run_fixture(mp4(box(b"mdat", b"pixels")))
        self.assertIn("no meta box with handler nrtm found", output)
        self.assertIn("CaptureGammaEquation (gamma): MISSING", output)
        self.assertIn("CaptureColorPrimaries (gamut/primaries): MISSING", output)
        self.assertIn("CodingEquations: MISSING", output)

    def test_unknown_boxes_are_skipped(self) -> None:
        unknown = box(b"zzzz", b"\x00\xffCaptureGammaEquation=s-log3-cine unknown payload")
        output = self.run_fixture(mp4(unknown))
        self.assertIn("zzzz", output)
        self.assertIn("CaptureGammaEquation (gamma): MISSING", output)
        self.assertIn("CaptureColorPrimaries (gamut/primaries): MISSING", output)

    def test_xml_in_non_nrtm_meta_is_not_misclassified_as_sony(self) -> None:
        xml = xml_document([sony_item("CaptureGammaEquation", "s-log3-cine")])
        output = self.run_fixture(mp4(nrtm_meta(xml, handler_type=b"mdta")))
        self.assertIn("no meta box with handler nrtm found", output)
        self.assertIn("CaptureGammaEquation (gamma): MISSING", output)

    def test_extended_and_zero_sized_boxes(self) -> None:
        output = self.run_fixture(extended_box(b"ftyp", b"isom\0\0\0\0isom") + box(b"free", b""))
        self.assertIn("Top-level boxes: ftyp, free", output)
        zero_sized_free = (0).to_bytes(4, "big") + b"free" + b"padding"
        output = self.run_fixture(ftyp() + zero_sized_free)
        self.assertIn("Top-level boxes: ftyp, free", output)

    def test_malformed_box_size_smaller_than_header(self) -> None:
        output = self.run_fixture(ftyp() + (7).to_bytes(4, "big") + b"free", exit_code=1)
        self.assertIn("smaller than header", output)

    def test_box_past_file_or_parent_bounds(self) -> None:
        oversized = (4096).to_bytes(4, "big") + b"free" + b"x"
        output = self.run_fixture(ftyp() + oversized, exit_code=1)
        self.assertIn("exceeds its parent/file bounds", output)

        malformed_child = (100).to_bytes(4, "big") + b"free" + b"x"
        output = self.run_fixture(ftyp() + box(b"meta", b"\0" * 4 + malformed_child), exit_code=1)
        self.assertIn("exceeds its parent/file bounds", output)

    def test_truncated_extended_header_and_file(self) -> None:
        output = self.run_fixture(ftyp() + (1).to_bytes(4, "big") + b"free\0\0", exit_code=1)
        self.assertIn("Truncated extended-size header", output)
        output = self.run_fixture(b"\0\0\0\x08", exit_code=1)
        self.assertIn("too small", output)

    def test_nrtm_without_xml_reports_missing(self) -> None:
        output = self.run_fixture(mp4(nrtm_meta(None)))
        self.assertIn("nrtm meta found, but no direct 'xml ' box", output)
        self.assertIn("CaptureGammaEquation (gamma): MISSING", output)

    def test_malformed_xml_fails_safely(self) -> None:
        output = self.run_fixture(mp4(nrtm_meta(b"<NonRealTimeMeta><Item")), exit_code=1)
        self.assertIn("XML parse failed", output)
        self.assertIn("CodingEquations: MISSING", output)

    def test_dtd_is_rejected_before_xml_expansion(self) -> None:
        xml = b'<!DOCTYPE x [<!ENTITY a "b">]><x>&a;</x>'
        output = self.run_fixture(mp4(nrtm_meta(xml)), exit_code=1)
        self.assertIn("DTD declarations are not accepted", output)

    def test_each_missing_color_attribute_is_explicit(self) -> None:
        all_items = [
            ("CaptureGammaEquation", "s-log3-cine"),
            ("CaptureColorPrimaries", "s-gamut3-cine"),
            ("CodingEquations", "rec709"),
        ]
        labels = [
            ("CaptureGammaEquation", "CaptureGammaEquation (gamma)"),
            ("CaptureColorPrimaries", "CaptureColorPrimaries (gamut/primaries)"),
            ("CodingEquations", "CodingEquations"),
        ]
        for absent, label in labels:
            with self.subTest(absent=absent):
                items = [sony_item(key, value) for key, value in all_items if key != absent]
                output = self.run_fixture(mp4(nrtm_meta(xml_document(items))))
                self.assertIn(f"{label}: MISSING", output)
                for key, value in all_items:
                    if key != absent:
                        self.assertIn(value, output)

    def test_unknown_values_are_preserved_without_classification(self) -> None:
        xml = xml_document([
            sony_item("CaptureGammaEquation", "future-log-curve-9"),
            sony_item("CaptureColorPrimaries", "vendor-gamut-q"),
            sony_item("CodingEquations", "rec709"),
        ])
        output = self.run_fixture(mp4(nrtm_meta(xml)))
        self.assertIn("CaptureGammaEquation (gamma): future-log-curve-9", output)
        self.assertIn("CaptureColorPrimaries (gamut/primaries): vendor-gamut-q", output)
        self.assertIn("CodingEquations: rec709", output)
        self.assertNotIn("SDR", output)
        self.assertNotIn("S-Log3", output)

    def test_conflicting_duplicate_fields_are_reported(self) -> None:
        xml = xml_document([
            sony_item("CaptureGammaEquation", "s-log3-cine"),
            sony_item("CaptureGammaEquation", "future-log-curve-9"),
        ])
        output = self.run_fixture(mp4(nrtm_meta(xml)))
        self.assertIn("CaptureGammaEquation (gamma) [1]: s-log3-cine", output)
        self.assertIn("CaptureGammaEquation (gamma) [2]: future-log-curve-9", output)
        self.assertIn("WARNING: conflicting CaptureGammaEquation", output)

    def test_namespaced_xml_and_ambiguous_attributes(self) -> None:
        xml = xml_document([sony_item("CaptureGammaEquation", "s-log3-cine")], root_prefix="s")
        output = self.run_fixture(mp4(nrtm_meta(xml)))
        self.assertIn("CaptureGammaEquation (gamma): s-log3-cine", output)

        ambiguous_xml = (
            b'<s:NonRealTimeMeta xmlns:s="urn:sony" xmlns:a="urn:a" xmlns:b="urn:b">'
            b'<s:AcquisitionRecord><s:Group><s:Item name="CaptureGammaEquation" '
            b'a:value="s-log3-cine" b:value="other"/></s:Group></s:AcquisitionRecord></s:NonRealTimeMeta>'
        )
        output = self.run_fixture(mp4(nrtm_meta(ambiguous_xml)), exit_code=1)
        self.assertIn("ambiguous duplicate attribute", output)

    def test_xml_payload_limit(self) -> None:
        too_large = b"<x>" + b"a" * (1024 * 1024) + b"</x>"
        output = self.run_fixture(mp4(nrtm_meta(too_large)), exit_code=1)
        self.assertIn("exceeds XML safety limit", output)

    def test_xml_nesting_limit(self) -> None:
        xml = ("<x>" * 66 + "</x>" * 66).encode("ascii")
        output = self.run_fixture(mp4(nrtm_meta(xml)), exit_code=1)
        self.assertIn("XML exceeds structural safety limits", output)

    def test_xml_box_count_limit(self) -> None:
        tiny_xml = box(b"xml ", b"\0\0\0\0<x/>")
        payload = b"\0\0\0\0" + handler(b"nrtm") + tiny_xml * 33
        output = self.run_fixture(mp4(box(b"meta", payload)), exit_code=1)
        self.assertIn("XML box count exceeds safety limit", output)

    def test_mp4_box_count_limit(self) -> None:
        # Each empty `free` box is only an eight-byte header; exceed the parser
        # cap without allocating a large fixture or touching media payloads.
        repeated_boxes = box(b"free", b"") * 50_001
        output = self.run_fixture(ftyp() + repeated_boxes, exit_code=1)
        self.assertIn("Box count exceeds safety limit (50000)", output)

    def test_total_xml_payload_limit(self) -> None:
        large_xml_box = box(b"xml ", b"\0\0\0\0<x>" + b" " * (900 * 1024) + b"</x>")
        payload = b"\0\0\0\0" + handler(b"nrtm") + large_xml_box * 5
        output = self.run_fixture(mp4(box(b"meta", payload)), exit_code=1)
        self.assertIn("Total XML payload exceeds safety limit", output)

    def test_large_mdat_is_skipped_without_loading_its_payload(self) -> None:
        self.__class__.serial += 1
        path = Path(self.temp.name) / f"sparse-large-mdat-{self.serial}.mp4"
        mdat_payload_size = 256 * 1024 * 1024
        with path.open("wb") as fixture:
            fixture.write(ftyp())
            fixture.write(moov())
            fixture.write((mdat_payload_size + 8).to_bytes(4, "big"))
            fixture.write(b"mdat")
            fixture.seek(mdat_payload_size - 1, os.SEEK_CUR)
            fixture.write(b"\0")
        output = self.run_path(path)
        self.assertIn("file size:", output.lower())
        read = re.search(r"read (\d+) bytes; mdat and unknown payloads were skipped", output)
        self.assertIsNotNone(read, output)
        self.assertLess(int(read.group(1)), 10_000)


if __name__ == "__main__":
    unittest.main(verbosity=2)
