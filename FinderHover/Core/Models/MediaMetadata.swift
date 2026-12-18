//
//  MediaMetadata.swift
//  FinderHover
//
//  Media-related metadata structures (Image, Video, Audio)
//

import Foundation

// MARK: - EXIF Data Structure
nonisolated struct EXIFData {
    let camera: String?
    let lens: String?
    let focalLength: String?
    let aperture: String?
    let shutterSpeed: String?
    let iso: String?
    let dateTaken: String?
    let imageSize: String?
    let colorSpace: String?
    let gpsLocation: String?
    // HDR/Color fields
    let colorProfile: String?         // Display P3, sRGB, Adobe RGB, Rec.2020
    let bitDepth: Int?                // 8, 10, 12, 16 bit
    let hasHDRGainMap: Bool?          // Has HDR gain map (for HEIC/AVIF)
    let hdrFormat: String?            // HDR10, HLG, Dolby Vision

    var hasData: Bool {
        return camera != nil || lens != nil || focalLength != nil ||
               aperture != nil || shutterSpeed != nil || iso != nil ||
               dateTaken != nil || imageSize != nil || colorSpace != nil ||
               gpsLocation != nil || colorProfile != nil || bitDepth != nil ||
               hasHDRGainMap != nil || hdrFormat != nil
    }
}

// MARK: - Video Metadata Structure
nonisolated enum VideoLogProfile: String, Sendable {
    case canon709, canonWideDR, canonLog2, canonLog3
    case arriLogC
    case arriLogC4
    case appleLog
    case appleLog2
    case nikonNLog, vLog, fLog, fLog2
    case sonySLog2
    case sonySLog3
    case goProLog
    case goProLog2
    case insta360ILog
    case djiDLog, djiDLogM, djiDLog2
}

nonisolated enum VideoColorGamut: String, Sendable {
    case bt709, bt2020, canonCinemaGamut
    case arriWideGamut4
    case vGamut
    case sonySGamut3
    case sonySGamut3Cine
}

/// Keeps all literal values found in a file. A normalized value is provided only
/// when the source has one unambiguous, explicitly recognized value.
nonisolated struct VideoColorSignal<Classification: RawRepresentable & Sendable>: Sendable
where Classification.RawValue == String {
    let originalValues: [String]
    let classification: Classification?
}

nonisolated struct VideoColorMetadata: Sendable {
    enum Origin: Hashable, Sendable {
        case arriQuickTime, arriMXF(localSetOffset: UInt64), canonMXFSignal(descriptorOffset: UInt64), nikonPictureControl, panasonicXML, fujiMVTG
        case goProGlobal, goProTimed(track: Int, complete: Bool)
        case insta360Trailer(version: UInt32, indexed: Bool)
        case djiQuickTime
        case djiMetadata(schema: String, track: Int, complete: Bool)
        case canonAcquisition(track: Int, complete: Bool)
        case canonLook(track: Int, complete: Bool)
        case sonyNRTM // acquisition record, scoped to the file
        case coreMedia(track: Int, description: Int) // zero-based AVFoundation indices
    }
    enum Field: Sendable {
        case recordingMode, pictureControlName, pictureControlBase, colorMode
        case gamma, captureGamut, lookGamma, lookPrimaries, primaries, transfer, codingEquations, matrix, videoColorSpace
    }
    struct Observation: Sendable, Hashable {
        let origin: Origin
        let field: Field
        let raw: String

        var normalized: String? {
            switch field {
            case .recordingMode, .pictureControlName, .pictureControlBase: return nil
            case .colorMode:
                if isInsta360 {
                    switch raw {
                    case "1": return "Standard"
                    case "2": return VideoLogProfile.insta360ILog.rawValue
                    case "3": return "Dolby"
                    default: return nil
                    }
                }
                if case .djiMetadata = origin {
                    return raw == "1" ? "D-Cinelike" : nil
                }
                switch origin { case .goProGlobal, .goProTimed(_, _): break; default: return nil }
                switch raw {
                case "GOPRO", "VIBRANT": return "GoPro Color"
                case "FLAT": return "Flat"
                case "NATURAL": return "Natural"
                case "HDR": return "HDR"
                case "CINEMATIC": return "Cinematic"
                default: return nil
                }
            case .gamma:
                if isInsta360 {
                    return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\0")) == "I_Log"
                        ? VideoLogProfile.insta360ILog.rawValue : nil
                }
                switch origin {
                case .goProGlobal, .goProTimed(_, _):
                    switch raw {
                    case "LOG": return VideoLogProfile.goProLog.rawValue
                    case "GPLOG2": return VideoLogProfile.goProLog2.rawValue
                    default: return nil
                    }
                default: break
                }
                if case .canonAcquisition = origin {
                    switch raw {
                    case "060e2b340401010d0e15000102000000": return VideoLogProfile.canonLog2.rawValue
                    case "060e2b340401010d0e15000107000000": return VideoLogProfile.canonLog3.rawValue
                    default: return nil
                    }
                }
                if case .arriMXF = origin { return ARRIMXFColorEncoding.normalizedGamma(raw) }
                if origin == .arriQuickTime {
                    switch raw {
                    case "LOG-C": return VideoLogProfile.arriLogC.rawValue
                    case "REC-709": return "Rec.709"
                    default: return nil
                    }
                }
                if origin == .djiQuickTime {
                    switch raw {
                    case "D-Log": return VideoLogProfile.djiDLog.rawValue
                    case "D-Log2": return VideoLogProfile.djiDLog2.rawValue
                    case "Rec.709": return "Rec.709"
                    case "Rec.2100 HLG": return "HLG"
                    default: return nil
                    }
                }
                if case .djiMetadata = origin {
                    switch raw {
                    case "2": return VideoLogProfile.djiDLog.rawValue
                    case "4": return "Rec.709"
                    case "9": return "HLG"
                    case "19": return VideoLogProfile.djiDLogM.rawValue
                    case "22": return VideoLogProfile.djiDLog2.rawValue
                    default: return nil
                    }
                }
                if origin == .panasonicXML { return raw == "V-Log" ? VideoLogProfile.vLog.rawValue : nil }
                if origin == .fujiMVTG { return ["16": VideoLogProfile.fLog, "48": .fLog2][raw]?.rawValue }
                if origin == .nikonPictureControl { return raw == "N-LOG" ? VideoLogProfile.nikonNLog.rawValue : nil }
                if origin == .sonyNRTM { return normalizeSonyGamma(raw)?.rawValue }
                return appleProfile(for: raw)?.rawValue
            case .captureGamut:
                if case .canonAcquisition = origin {
                    return raw == "060e2b340401010d0e15000202000000" ? VideoColorGamut.canonCinemaGamut.rawValue : nil
                }
                if case .arriMXF = origin { return ARRIMXFColorEncoding.normalizedGamut(raw) }
                if origin == .panasonicXML { return raw == "V-Gamut" ? VideoColorGamut.vGamut.rawValue : nil }
                return origin == .sonyNRTM ? normalizeSonyGamut(raw)?.rawValue : nil
            case .lookGamma:
                guard case .canonLook = origin else { return nil }
                return VideoColorMetadata.normalizeCanonLookGamma(raw)?.rawValue
            case .lookPrimaries:
                guard case .canonLook = origin else { return nil }
                switch raw.lowercased() {
                case "00": return VideoColorGamut.bt709.rawValue
                case "01": return VideoColorGamut.bt2020.rawValue
                case "02": return VideoColorGamut.canonCinemaGamut.rawValue
                default: return nil
                }
            case .transfer:
                if case .canonMXFSignal = origin { return CanonMXFSignalMetadata.normalize(.transfer, raw) }
                switch raw {
                case "ITU_R_709_2", "ITU_R_601_4": return "SDR"
                case "ITU_R_2100_HLG", "ARIB_STD_B67": return "HLG"
                case "SMPTE_ST_2084_PQ": return "PQ"
                default: return nil
                }
            case .primaries:
                if case .canonMXFSignal = origin { return CanonMXFSignalMetadata.normalize(.primaries, raw) }
                switch raw {
                case "ITU_R_709_2": return "BT.709"
                case "ITU_R_2020": return "BT.2020"
                case "P3_D65", "P3_DCI": return raw
                default: return nil
                }
            case .codingEquations: return raw == "rec709" ? "BT.709" : nil
            case .matrix:
                if case .canonMXFSignal = origin { return CanonMXFSignalMetadata.normalize(.matrix, raw) }
                switch raw {
                case "ITU_R_709_2", "ITU_R_601_4", "ITU_R_2020": return raw
                default: return nil
                }
            case .videoColorSpace: return nil
            }
        }

        private var isInsta360: Bool {
            if case .insta360Trailer = origin { return true }
            return false
        }
    }
    enum State: Equatable { case absent, recognized(String), unrecognized, conflict }

    let observations: [Observation]
    private let summaryOrigins: Set<Origin>

    // The UI summarizes track 0, description 0. File-wide acquisition metadata
    // participates only for a single representation (or a standalone Sony probe).
    // Other contexts remain queryable. Signalled primaries and capture gamut
    // refer to different stages. Compare only observations of the same field.
    private let disputedSignalFields: Set<Field>
    private let goProTimedComplete: Bool
    private let insta360CaptureMode: String?

    init?(observations: [Observation], summaryOrigins: Set<Origin>, disputedSignalFields: Set<Field> = [],
          goProTimedComplete: Bool = true, insta360CaptureMode: String? = nil) {
        guard !observations.isEmpty else { return nil }
        var seen = Set<Observation>()
        self.observations = observations.filter { seen.insert($0).inserted }
        self.summaryOrigins = summaryOrigins
        self.disputedSignalFields = disputedSignalFields
        self.goProTimedComplete = goProTimedComplete
        self.insta360CaptureMode = insta360CaptureMode
    }

    func adding(_ additional: [Observation], summaryOrigins additionalOrigins: Set<Origin>,
                goProTimedComplete: Bool = true, insta360CaptureMode: String? = nil) -> VideoColorMetadata? {
        VideoColorMetadata(observations: observations + additional,
                           summaryOrigins: summaryOrigins.union(additionalOrigins),
                           disputedSignalFields: disputedSignalFields, goProTimedComplete: goProTimedComplete,
                           insta360CaptureMode: insta360CaptureMode ?? self.insta360CaptureMode)
    }

    func values(_ field: Field, origin: Origin? = nil) -> [Observation] {
        if origin == nil && disputedSignalFields.contains(field) { return [] }
        return observations.filter { observation in
            observation.field == field && (origin.map { $0 == observation.origin } ?? summaryOrigins.contains(observation.origin))
        }
    }

    // No source wins a disagreement. Recognized aliases agree; unknowns
    // agree only when their exact originals match.
    func state(_ field: Field, origin: Origin? = nil) -> State {
        if origin == nil && disputedSignalFields.contains(field) { return .conflict }
        let samples = values(field, origin: origin)
        guard let first = samples.first else { return .absent }
        guard samples.allSatisfy({ sample in
            if let normalized = first.normalized { return sample.normalized == normalized }
            return sample.normalized == nil && sample.raw == first.raw
        }) else { return .conflict }
        return first.normalized.map(State.recognized) ?? .unrecognized
    }

    private func signal<C>(_ field: Field, as: C.Type) -> VideoColorSignal<C>?
        where C: RawRepresentable & Sendable, C.RawValue == String {
        let raw = values(field).map(\.raw)
        guard !raw.isEmpty else { return nil }
        var classification: C?
        if case let .recognized(value) = state(field) { classification = C(rawValue: value) }
        return VideoColorSignal(originalValues: raw, classification: classification)
    }

    var gamma: VideoColorSignal<VideoLogProfile>? { signal(.gamma, as: VideoLogProfile.self) }
    var lookGamma: VideoColorSignal<VideoLogProfile>? { signal(.lookGamma, as: VideoLogProfile.self) }
    var lookPrimaries: VideoColorSignal<VideoColorGamut>? { signal(.lookPrimaries, as: VideoColorGamut.self) }
    var gamut: VideoColorSignal<VideoColorGamut>? {
        signal(.captureGamut, as: VideoColorGamut.self) ?? signalPrimariesGamut
    }
    private var captureGamutSignal: VideoColorSignal<VideoColorGamut>? {
        signal(.captureGamut, as: VideoColorGamut.self)
    }
    private var signalPrimariesGamut: VideoColorSignal<VideoColorGamut>? {
        let raw = values(.primaries).map(\.raw)
        guard !raw.isEmpty else { return nil }
        var classification: VideoColorGamut?
        if case let .recognized(value) = state(.primaries) {
            switch value {
            case "BT.709": classification = .bt709
            case "BT.2020": classification = .bt2020
            default: break
            }
        }
        return VideoColorSignal(originalValues: raw, classification: classification)
    }
    var codingEquations: [String] { values(.codingEquations).map(\.raw) }
    var yCbCrMatrices: [String] { values(.matrix).map(\.raw) }

    init?(sonyGammaValues: [String], sonyGamutValues: [String], codingEquations: [String]) {
        let groups: [(Field, [String])] = [(.gamma, sonyGammaValues), (.captureGamut, sonyGamutValues), (.codingEquations, codingEquations)]
        self.init(observations: groups.flatMap { field, values in
            values.map { Observation(origin: .sonyNRTM, field: field, raw: $0) }
        }, summaryOrigins: [.sonyNRTM])
    }

    /// Exact identifiers documented by Apple; no runtime dependency on macOS 26 constants.
    static func appleProfile(for identifier: String) -> VideoLogProfile? {
        switch identifier {
        case "com.apple.rec2020.apple-log": return .appleLog
        case "com.apple.apple-wide-gamut.apple-log": return .appleLog2
        default: return nil
        }
    }

    var gammaDisplayName: String? {
        switch gamma?.classification {
        case .canon709: return "Canon 709"
        case .canonWideDR: return "Wide DR"
        case .canonLog2: return "Canon Log 2"
        case .canonLog3: return "Canon Log 3"
        case .arriLogC: return "Log C"
        case .arriLogC4: return "Log C4"
        case .fLog: return "F-Log"
        case .fLog2: return "F-Log2"
        case .vLog: return "V-Log"
        case .nikonNLog: return "N-Log"
        case .appleLog: return "Apple Log"
        case .appleLog2: return "Apple Log 2"
        case .sonySLog2: return "S-Log2"
        case .sonySLog3: return "S-Log3"
        case .goProLog: return "GP-Log"
        case .goProLog2: return "GP-Log2"
        case .insta360ILog: return "I-Log"
        case .djiDLog: return "D-Log"
        case .djiDLogM: return "D-Log M"
        case .djiDLog2: return "D-Log 2"
        case nil: return nil
        }
    }

    var lookGammaDisplayName: String? {
        switch lookGamma?.classification {
        case .canon709: return "Canon 709"
        case .canonWideDR: return "Wide DR"
        case .canonLog2: return "Canon Log 2"
        case .canonLog3: return "Canon Log 3"
        case nil: return nil
        default: return nil
        }
    }

    var lookPrimariesDisplayName: String? {
        switch lookPrimaries?.classification {
        case .bt709: return "BT.709"
        case .bt2020: return "BT.2020"
        case .canonCinemaGamut: return "Cinema Gamut"
        case nil: return nil
        default: return nil
        }
    }

    /// Capture metadata wins when it has one recognized value. Otherwise a
    /// recognized Canon Look may fill the display slot; its provenance stays
    /// explicit in the label and observations remain separate.
    var gammaPresentation: (labelKey: String, value: String)? {
        let hasInsta360Source = observations.contains(where: { if case .insta360Trailer = $0.origin { true } else { false } })
        if hasInsta360Source {
            switch insta360CaptureMode {
            case "I-Log": return ("hover.video.Gamma", "I-Log")
            case "Standard": return ("hover.video.insta360ColorMode", "Standard")
            case "Dolby": return ("hover.video.insta360ColorMode", "Dolby")
            default:
                if let value = presentationValue(.transfer) { return ("hover.video.signalTransfer", value) }
                return nil
            }
        }
        let hasGoProSource = observations.contains(where: {
            switch $0.origin { case .goProGlobal, .goProTimed(_, _): return true; default: return false }
        })
        if hasGoProSource {
            if let goProPresentation { return goProPresentation }
            // A conflicted or unknown PTCL must not fall through and be
            // reclassified as a camera gamma. An independent signal transfer
            // can still be shown with its own provenance.
            if let value = presentationValue(.transfer) { return ("hover.video.signalTransfer", value) }
            return nil
        }
        if case .recognized = state(.gamma), let gammaDisplayName {
            if let lookGammaDisplayName, lookGammaDisplayName != gammaDisplayName {
                return ("hover.video.gammaCaptureLook", "\(gammaDisplayName) / \(lookGammaDisplayName)")
            }
            return ("hover.video.Gamma", gammaDisplayName)
        }
        if case .conflict = state(.gamma) {
            let capture = presentationValue(.gamma) ?? ""
            if let lookGammaDisplayName {
                return ("hover.video.gammaCaptureLook", "\(capture) / \(lookGammaDisplayName)")
            }
            return ("hover.video.Gamma", capture)
        }
        if let lookGammaDisplayName { return ("hover.video.gammaLook", lookGammaDisplayName) }
        if case let .recognized(mode) = state(.colorMode),
           values(.colorMode).contains(where: { if case .djiMetadata = $0.origin { true } else { false } }) {
            return ("hover.video.djiColorMode", mode)
        }
        if values(.transfer).contains(where: { if case .canonMXFSignal = $0.origin { true } else { false } }),
           let transfer = presentationValue(.transfer) { return ("hover.video.signalTransfer", transfer) }
        if let value = presentationValue(.gamma) { return ("hover.video.Gamma", value) }
        if let value = presentationValue(.transfer) { return ("hover.video.signalTransfer", value) }
        return nil
    }

    /// Resolve PTCL only across complete, relevant sources. A global setting
    /// remains independently displayable when timed GPMF is incomplete; a
    /// complete timed declaration must agree with it or the hover omits the
    /// ambiguous mode. The raw observations remain available either way.
    private static func normalizedGoProMode(_ raw: String) -> String {
        switch raw {
        case "LOG": return "GP-Log"
        case "GPLOG2": return "GP-Log2"
        case "GOPRO", "VIBRANT": return "GoPro Color"
        case "FLAT": return "Flat"
        case "NATURAL": return "Natural"
        case "HDR": return "HDR"
        case "CINEMATIC": return "Cinematic"
        default: return "raw:\(raw)"
        }
    }

    private var goProPresentation: (labelKey: String, value: String)? {
        let global = observations.compactMap { observation -> String? in
            guard observation.field == .gamma || observation.field == .colorMode else { return nil }
            if case .goProGlobal = observation.origin { return observation.raw }
            return nil
        }
        let timed = observations.compactMap { observation -> (String, Bool)? in
            guard observation.field == .gamma || observation.field == .colorMode,
                  case let .goProTimed(_, complete) = observation.origin else { return nil }
            return (observation.raw, complete)
        }
        // Any observed disagreement is meaningful even if the timed scan could
        // not be completed. A global setting can stand on its own only when
        // observed timed values do not contradict it.
        let allObserved = Set(global.map(Self.normalizedGoProMode) + timed.map { Self.normalizedGoProMode($0.0) })
        guard allObserved.count == 1 else { return nil }
        let value: String
        if let globalValue = global.first {
            guard Set(global.map(Self.normalizedGoProMode)).count == 1 else { return nil }
            value = globalValue
        } else {
            guard goProTimedComplete, timed.allSatisfy({ $0.1 }) else { return nil }
            let completeTimed = timed.filter { $0.1 }.map { $0.0 }
            guard !completeTimed.isEmpty, Set(completeTimed.map(Self.normalizedGoProMode)).count == 1,
                  let completeValue = completeTimed.first else { return nil }
            value = completeValue
        }
        switch value {
        case "LOG": return ("hover.video.goProGamma", "GP-Log")
        case "GPLOG2": return ("hover.video.goProGamma", "GP-Log2")
        case "GOPRO", "VIBRANT": return ("hover.video.colorMode", "GoPro Color")
        case "FLAT": return ("hover.video.colorMode", "Flat")
        case "NATURAL": return ("hover.video.colorMode", "Natural")
        case "HDR": return ("hover.video.colorMode", "HDR")
        case "CINEMATIC": return ("hover.video.colorMode", "Cinematic")
        default: return nil
        }
    }

    var gamutPresentation: (labelKey: String, value: String)? {
        if case .recognized = state(.captureGamut), let captureDisplay = Self.gamutName(for: captureGamutSignal?.classification) {
            if let lookPrimariesDisplayName, lookPrimariesDisplayName != captureDisplay {
                return ("hover.video.gamutCaptureLook", "\(captureDisplay) / \(lookPrimariesDisplayName)")
            }
            return ("hover.video.Gamut", captureDisplay)
        }
        if case .conflict = state(.captureGamut) {
            let capture = presentationValue(.captureGamut) ?? ""
            if let lookPrimariesDisplayName {
                return ("hover.video.gamutCaptureLook", "\(capture) / \(lookPrimariesDisplayName)")
            }
            return ("hover.video.Gamut", capture)
        }
        if let lookPrimariesDisplayName { return ("hover.video.primariesLook", lookPrimariesDisplayName) }
        if let value = presentationValue(.captureGamut) { return ("hover.video.Gamut", value) }
        if let value = presentationValue(.primaries) { return ("hover.video.signalPrimaries", value) }
        return nil
    }

    private static func gamutName(for classification: VideoColorGamut?) -> String? {
        switch classification {
        case .bt709: return "BT.709"
        case .bt2020: return "BT.2020"
        case .canonCinemaGamut: return "Cinema Gamut"
        case .arriWideGamut4: return "ARRI Wide Gamut 4"
        case .vGamut: return "V-Gamut"
        case .sonySGamut3: return "S-Gamut3"
        case .sonySGamut3Cine: return "S-Gamut3.Cine"
        case nil: return nil
        }
    }

    var gamutDisplayName: String? {
        Self.gamutName(for: gamut?.classification)
    }

    /// Project only observations in the summary scope. Distinct competing
    /// declarations stay visible together. Transfer names describe the curve.
    func presentationValue(_ field: Field) -> String? {
        if field == .gamma, let name = gammaDisplayName { return name }
        if field == .captureGamut, let name = Self.gamutName(for: captureGamutSignal?.classification) { return name }
        let names = values(field).map { item in
            if item.origin == .arriQuickTime && field == .gamma && item.raw == "REC-709" { return "Rec.709" }
            if item.origin == .panasonicXML && field == .gamma && item.raw == "CINELIKE_D2" { return "Cinelike D2" }
            if item.origin == .djiQuickTime && field == .gamma {
                switch item.raw {
                case "D-Log": return "D-Log"
                case "D-Log2": return "D-Log 2"
                case "Rec.709": return "Rec.709"
                case "Rec.2100 HLG": return "HLG"
                default: break
                }
            }
            if case .djiMetadata = item.origin, field == .gamma {
                switch item.raw {
                case "0": return "Default"
                case "1": return "D-Cinelike"
                case "2": return "D-Log"
                case "4": return "Rec.709"
                case "9": return "HLG"
                case "19": return "D-Log M"
                case "22": return "D-Log 2"
                default: break
                }
            }
            if case .canonMXFSignal = item.origin {
                switch (field, item.raw.uppercased()) {
                case (.transfer, "060E2B34040101010401010101020000"): return "BT.709"
                case (.matrix, "060E2B34040101010401010102020000"): return "BT.709"
                case (.matrix, "060E2B340401010D0401010102060000"): return "BT.2020 NCL"
                default: break
                }
            }
            switch (field, item.raw) {
            case (.transfer, "ITU_R_709_2"): return "BT.709"
            case (.transfer, "ITU_R_601_4"): return "BT.601"
            case (.primaries, "P3_D65"): return "P3-D65"
            case (.primaries, "P3_DCI"): return "DCI-P3"
            case (.transfer, _), (.primaries, _):
                if let name = item.normalized { return name }
            default: break
            }
            return item.raw.components(separatedBy: .controlCharacters)
                .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Self.displayValues(names)
    }

    static func displayValues(_ values: [String]) -> String? {
        let nonempty = values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return nonempty.isEmpty ? nil : Array(NSOrderedSet(array: nonempty)).compactMap { $0 as? String }.joined(separator: ", ")
    }

    private static func normalizeSonyGamma(_ value: String) -> VideoLogProfile? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "s-log2": return .sonySLog2
        case "s-log3", "s-log3-cine": return .sonySLog3
        default: return nil
        }
    }

    private static func normalizeCanonLookGamma(_ value: String) -> VideoLogProfile? {
        switch value.lowercased() {
        case "03": return .canon709
        case "04": return .canonWideDR
        case "05": return .canonLog2
        case "06": return .canonLog3
        default: return nil // Includes the documented 0xff no-information code.
        }
    }

    private static func normalizeSonyGamut(_ value: String) -> VideoColorGamut? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "s-gamut3": return .sonySGamut3
        case "s-gamut3-cine": return .sonySGamut3Cine
        default: return nil
        }
    }
}

/// Literal embedded Blackmagic RAW viewing defaults. A sidecar may override them.
nonisolated struct BlackmagicRAWViewing {
    let gamma: [String]
    let gamut: [String]
    let sidecarPresent: Bool

    func display(_ values: [String]) -> String? {
        values.isEmpty ? nil : values.joined(separator: " / ")
    }
}

nonisolated struct CanonCRMCustomPictureMetadata: Sendable {
    let gamma: [String]
    let colorSpace: [String]
    let menuVersion: String?
    let gammaComplete: Bool
    let colorSpaceComplete: Bool
    /// One-based moov/trak positions containing CTMD (not tkhd track IDs).
    let trackIndices: [Int]
    let provenance = "Canon CRM / CTMD / MenuSettingPack / RAW Custom Picture"

    init(gamma: [String], colorSpace: [String], menuVersion: String? = nil,
         gammaComplete: Bool = true, colorSpaceComplete: Bool = true, trackIndices: [Int] = []) {
        self.gamma = gamma
        self.colorSpace = colorSpace
        self.menuVersion = menuVersion
        self.trackIndices = trackIndices
        self.gammaComplete = gammaComplete
        self.colorSpaceComplete = colorSpaceComplete
    }

    /// Main hover exposes only validated CRM versions. Raw codes remain diagnostic data.
    func presentation(_ values: [String], colorSpace: Bool = false) -> String? {
        guard menuVersion == "0103" else { return nil }
        return display(values, colorSpace: colorSpace)
    }

    /// Diagnostic rendering; unvalidated codes are hexadecimal, never classified.
    func display(_ values:[String], colorSpace:Bool=false)->String? {
        guard !values.isEmpty, colorSpace ? colorSpaceComplete : gammaComplete else{return nil}
        return values.map { raw in
            let code=UInt8(raw,radix:16)
            if colorSpace {
                guard menuVersion == "0103" else { return "0x\(raw)" }
                switch code { case 0:return "BT.709 Gamut"; case 1:return "BT.2020 Gamut"; case 2:return "DCI-P3 Gamut"; case 3:return "Cinema Gamut"; default:return "0x\(raw)" }
            }
            // The v1.6 field position is verified, but its numeric gamma code has
            // not been independently correlated with a Canon-declared original.
            guard menuVersion == "0103" else { return "0x\(raw)" }
            switch code { case 0:return "Canon Log 2"; case 1:return "Canon Log"; case 2:return "Wide DR"; case 3:return "Wide DR (Flat)"; case 4:return "EOS Standard"; case 5:return "Normal 1"; case 6:return "Normal 2"; case 7:return "Normal 3"; case 8:return "Normal 4"; case 9:return "Canon Log 3"; case 10:return "PQ"; case 11:return "HLG"; case 12:return "Canon 709"; default:return "0x\(raw)" }
        }.joined(separator:", ")
    }
}

nonisolated struct VideoMetadata {
    var rawViewing: BlackmagicRAWViewing?
    var canonCRMCustomPicture: CanonCRMCustomPictureMetadata?
    let goProGPMF: GoProGPMFColorMetadata.Result?
    let insta360: Insta360ColorMetadata.Result?
    let djiColor: DJIColorMetadata.Result?
    let duration: String?
    let resolution: String?
    let codec: String?
    let frameRate: String?
    let bitrate: String?
    let videoTracks: Int?
    let audioTracks: Int?
    let hdrFormat: String?        // Dolby Vision, HDR10, HDR10+, HLG, SDR
    let colorPrimaries: String?   // BT.709, BT.2020, P3
    let transferFunction: String? // SDR, PQ, HLG
    let colorMetadata: VideoColorMetadata?
    // MKV/WebM specific fields
    let chapterCount: Int?        // Number of chapters
    let subtitleTracks: Int?      // Number of subtitle tracks
    let attachmentCount: Int?     // Number of attachments (fonts, cover art)
    let containerFormat: String?  // MKV, WebM, MP4, MOV, etc.

    init(duration: String?, resolution: String?, codec: String?, frameRate: String?,
         bitrate: String?, videoTracks: Int?, audioTracks: Int?, hdrFormat: String?,
         colorPrimaries: String?, transferFunction: String?, colorMetadata: VideoColorMetadata? = nil,
         canonCRMCustomPicture: CanonCRMCustomPictureMetadata? = nil,
         goProGPMF: GoProGPMFColorMetadata.Result? = nil,
         insta360: Insta360ColorMetadata.Result? = nil,
         djiColor: DJIColorMetadata.Result? = nil,
         chapterCount: Int?, subtitleTracks: Int?, attachmentCount: Int?, containerFormat: String?) {
        self.duration = duration
        self.resolution = resolution
        self.codec = codec
        self.frameRate = frameRate
        self.bitrate = bitrate
        self.videoTracks = videoTracks
        self.audioTracks = audioTracks
        self.hdrFormat = hdrFormat
        self.colorPrimaries = colorPrimaries
        self.transferFunction = transferFunction
        self.colorMetadata = colorMetadata
        self.canonCRMCustomPicture = canonCRMCustomPicture
        self.goProGPMF = goProGPMF
        self.insta360 = insta360
        self.djiColor = djiColor
        self.chapterCount = chapterCount
        self.subtitleTracks = subtitleTracks
        self.attachmentCount = attachmentCount
        self.containerFormat = containerFormat
    }

    var hasData: Bool {
        return duration != nil || resolution != nil || codec != nil ||
               frameRate != nil || bitrate != nil || videoTracks != nil ||
               audioTracks != nil || hdrFormat != nil || colorPrimaries != nil ||
               transferFunction != nil || rawViewing != nil || canonCRMCustomPicture != nil || goProGPMF != nil || colorMetadata != nil || chapterCount != nil || subtitleTracks != nil ||
               insta360 != nil || djiColor != nil || attachmentCount != nil || containerFormat != nil
    }
}

// MARK: - Audio Metadata Structure
nonisolated struct AudioMetadata {
    let title: String?
    let artist: String?
    let album: String?
    let albumArtist: String?
    let genre: String?
    let year: String?
    let duration: String?
    let bitrate: String?
    let sampleRate: String?
    let channels: String?

    var hasData: Bool {
        return title != nil || artist != nil || album != nil ||
               albumArtist != nil || genre != nil || year != nil ||
               duration != nil || bitrate != nil || sampleRate != nil ||
               channels != nil
    }
}

// MARK: - Extended Image Metadata Structure (IPTC/XMP)
nonisolated struct ImageExtendedMetadata {
    let copyright: String?
    let creator: String?
    let keywords: String?          // Comma-separated keywords
    let rating: Int?               // 0-5 stars
    let creatorTool: String?       // Application used to create
    let description: String?
    let headline: String?

    var hasData: Bool {
        return copyright != nil || creator != nil || keywords != nil ||
               rating != nil || creatorTool != nil || description != nil || headline != nil
    }
}
