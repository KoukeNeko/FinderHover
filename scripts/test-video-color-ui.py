#!/usr/bin/env python3
"""Check color field wiring across settings, defaults, reset, UI and localization."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parent.parent / "FinderHover"

class ColorUIWiring(unittest.TestCase):
    def test_fields_are_persisted_loaded_reset_and_gated(self):
        settings = (ROOT / "Settings/AppSettings.swift").read_text()
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        toggles = (ROOT / "UI/Settings/DisplaySettingsView.swift").read_text()
        defaults = (ROOT / "Utilities/Constants.swift").read_text()
        for obsolete in ["showVideoCodingEquations", "showVideoYCbCrMatrix", "showVideoHDR"]:
            self.assertNotIn(obsolete, view + settings + toggles + defaults)
        for field in ["Gamma", "Gamut"]:
            name = "showVideo" + field
            with self.subTest(field=field):
                self.assertIn(f'UserDefaults.standard.set({name}, forKey: "{name}")', settings)
                self.assertIn(f'self.{name} = UserDefaults.standard.object(forKey: "{name}") as? Bool ?? Constants.Defaults.{name}', settings)
                self.assertIn(f'        {name} = Constants.Defaults.{name}', settings)
                self.assertIn(f'static let {name}: Bool = true', defaults)
                self.assertIn(f'when: settings.{name}', view)
                self.assertIn(f'\\.{name}, gatedBy: \\.showVideo', toggles)

    def test_raw_viewing_fields_use_existing_toggles_and_embedded_labels(self):
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        for field in ["Gamma", "Gamut"]:
            key = "hover.video.rawViewing" + field
            self.assertIn(f'fields.add("{key}", raw.display(raw.{field.lower()}), when: settings.showVideo{field})', view)
            for file in (ROOT / "Resources").glob("*.lproj/Localizable.strings"):
                self.assertEqual(file.read_text().count(f'"{key}"'), 1)

    def test_canon_crm_custom_picture_fields_use_existing_toggles_and_provenance_labels(self):
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        model = (ROOT / "Core/Models/MediaMetadata.swift").read_text()
        self.assertIn("canonCRMCustomPicture", model)
        self.assertIn("fields.add(\"hover.video.crmCustomPictureGamma\", value, when: settings.showVideoGamma)", view)
        self.assertIn("fields.add(\"hover.video.crmCustomPictureColorSpace\", value, when: settings.showVideoGamut)", view)
        self.assertNotIn("cp.display(", view)
        self.assertIn("cp?.presentation(", view)
        for key in ["hover.video.crmCustomPictureGamma", "hover.video.crmCustomPictureColorSpace"]:
            for file in (ROOT / "Resources").glob("*.lproj/Localizable.strings"):
                self.assertEqual(file.read_text().count(f'"{key}"'), 1)

    def test_all_localizations_have_exactly_one_nonempty_label(self):
        for file in (ROOT / "Resources").glob("*.lproj/Localizable.strings"):
            for field in ["Gamma", "Gamut"]:
                with self.subTest(language=file.parent.name, field=field):
                    values = re.findall(r'"hover\.video\.' + re.escape(field) + r'"\s*=\s*"([^"]*)"', file.read_text())
                    self.assertEqual(len(values), 1)
                    self.assertTrue(values[0].strip())

    def test_look_provenance_labels_are_wired_and_localized(self):
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        self.assertIn("color?.gammaPresentation", view)
        self.assertIn("color?.gamutPresentation", view)
        self.assertIn("when: settings.showVideoGamma", view)
        self.assertIn("when: settings.showVideoGamut", view)
        for key in ["hover.video.gammaLook", "hover.video.primariesLook",
                    "hover.video.gammaCaptureLook", "hover.video.gamutCaptureLook"]:
            for file in (ROOT / "Resources").glob("*.lproj/Localizable.strings"):
                self.assertEqual(file.read_text().count(f'"{key}"'), 1)

    def test_video_hdr_uses_existing_hero_and_gamma_preference(self):
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        section = view.split("private var videoSection:", 1)[1].split("private var audioSection:", 1)[0]
        self.assertIn("settings.showVideoGamma ? video.hdrFormat", section)
        self.assertIn("HeroRow(value: duration, trailing: hdr", section)
        self.assertIn("if duration != nil || hdr != nil", section)

    def test_signal_fallback_labels(self):
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        for prop, key in [("gamma", "hover.video.signalTransfer"), ("gamut", "hover.video.signalPrimaries")]:
            self.assertIn(f'{prop}?.labelKey ?? "{key}"', view)
            for language in ["en", "ja", "zh-Hant"]:
                resource = ROOT / "Resources" / (language + ".lproj") / "Localizable.strings"
                self.assertRegex(resource.read_text(), rf'"{re.escape(key)}"\s*=\s*"[^"]+"')

    def test_gopro_gamma_and_color_modes_have_explicit_labels(self):
        model = (ROOT / "Core/Models/MediaMetadata.swift").read_text()
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        self.assertIn('"hover.video.goProGamma"', model)
        self.assertIn('"hover.video.colorMode"', model)
        self.assertIn('case "GOPRO", "VIBRANT": return ("hover.video.colorMode", "GoPro Color")', model)
        self.assertIn("goProTimed(track:", model)
        self.assertIn("goProGPMF", model)
        self.assertNotIn("PTCL", view)
        for key in ["hover.video.goProGamma", "hover.video.colorMode"]:
            for file in (ROOT / "Resources").glob("*.lproj/Localizable.strings"):
                self.assertEqual(file.read_text().count(f'"{key}"'), 1)

    def test_insta360_modes_use_a_distinct_provenance_label(self):
        model = (ROOT / "Core/Models/MediaMetadata.swift").read_text()
        self.assertIn('case "Standard": return ("hover.video.insta360ColorMode", "Standard")', model)
        self.assertIn('case "Dolby": return ("hover.video.insta360ColorMode", "Dolby")', model)
        for language in ["en", "ja", "zh-Hant"]:
            resource = ROOT / "Resources" / (language + ".lproj") / "Localizable.strings"
            contents = resource.read_text()
            self.assertEqual(contents.count('"hover.video.insta360ColorMode"'), 1)
            self.assertRegex(contents, r'"hover\.video\.insta360ColorMode"\s*=\s*"[^"]*Insta360"')
            self.assertRegex(contents, r'"hover\.video\.colorMode"\s*=\s*"[^"]*GoPro"')

    def test_insta360_metadata_only_insv_flows_to_hover(self):
        extractor = (ROOT / "Core/Extractors/MediaExtractor.swift").read_text()
        model = (ROOT / "Core/Models/MediaMetadata.swift").read_text()
        file_info = (ROOT / "Core/FileInfo.swift").read_text()
        view = (ROOT / "UI/Windows/HoverContentView.swift").read_text()
        insv = extractor.split('if ext == "insv"', 1)[1].split("// Check if file is a video by extension", 1)[0]
        self.assertIn("Insta360ColorMetadata.read", insv)
        self.assertIn("metadataOnlyVideoMetadata", insv)
        self.assertNotIn("inspectionAsset", insv)
        self.assertIn("insta360: Insta360ColorMetadata.Result?", model)
        self.assertIn("MediaExtractor.extractVideoMetadata(from: url)", file_info)
        self.assertIn("color?.gammaPresentation", view)
        self.assertIn("color?.gamutPresentation", view)

    def test_insta360_profile_does_not_infer_gamut_or_hdr(self):
        model = (ROOT / "Core/Models/MediaMetadata.swift").read_text()
        extractor = (ROOT / "Core/Extractors/MediaExtractor.swift").read_text()
        self.assertIn("case .videoColorSpace: return nil", model)
        self.assertIn("if let primaries = captureColorMetadata?.values(.primaries).first", extractor)
        self.assertIn("if let transfer = captureColorMetadata?.values(.transfer).first", extractor)
        self.assertIn("insta360: insta360Result", extractor)

    def test_hover_cancellation_reaches_canon_reader(self):
        manager = (ROOT / "App/HoverManager.swift").read_text()
        extractor = (ROOT / "Core/Extractors/MediaExtractor.swift").read_text()
        parser = (ROOT / "Core/Extractors/CanonAcquisitionMetadata.swift").read_text()
        self.assertIn("metadataExtractionTask?.cancel()", manager)
        self.assertNotIn("Task.detached", extractor)
        self.assertIn("CanonAcquisitionMetadata.read(url, shouldCancel: { Task.isCancelled })", extractor)
        self.assertIn("if shouldCancel() { throw CancellationError() }", parser)
        crm = (ROOT / "Core/Extractors/CanonCRMCustomPicture.swift").read_text()
        self.assertIn("CanonCRMCustomPicture.read(url,shouldCancel:{Task.isCancelled})", extractor)
        self.assertIn("func read(_ url: URL, shouldCancel:", crm)

if __name__ == "__main__":
    unittest.main()
