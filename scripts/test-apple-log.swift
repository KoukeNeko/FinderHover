import Foundation
import AVFoundation
import CoreMedia

@main
struct AppleLogTests {
    static func main() async throws {
        func description(_ extensions: [CFString: String]) -> CMFormatDescription {
            var result: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
                width: 16, height: 16, extensions: extensions as CFDictionary, formatDescriptionOut: &result)
            precondition(status == noErr)
            return result!
        }
        func model(_ id: String) -> VideoColorMetadata? {
            let origin = VideoColorMetadata.Origin.coreMedia(track: 0, description: 0)
            return VideoColorMetadata(observations: [.init(origin: origin, field: .gamma, raw: id),
                .init(origin: origin, field: .matrix, raw: "ITU_R_2020")], summaryOrigins: [origin])
        }
        precondition(model("com.apple.rec2020.apple-log")?.gamma?.classification == .appleLog)
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.gamma?.classification == .appleLog2)
        for unknown in ["unknown-log", "COM.APPLE.REC2020.APPLE-LOG", "com.apple.rec2020.apple-log ", "ITU_R_709_2", "ITU_R_2100_HLG", "SMPTE_ST_2084_PQ"] {
            precondition(model(unknown)?.gamma?.classification == nil)
            precondition(model(unknown)?.gamma?.originalValues == [unknown])
        }
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.gamut == nil)
        precondition(CoreMediaLogMetadata.extract(tracks: [[description([:])]]) == nil)
        let transferKey = kCMFormatDescriptionExtension_TransferFunction
        let primariesKey = kCMFormatDescriptionExtension_ColorPrimaries
        for (raw, label) in [("ITU_R_709_2", "SDR"), ("ITU_R_2100_HLG", "HLG"), ("SMPTE_ST_2084_PQ", "PQ")] {
            let color = CoreMediaLogMetadata.extract(tracks: [[description([transferKey: raw])]])
            precondition(color?.state(.transfer) == .recognized(label))
            precondition(color?.gamma == nil)
        }
        let primary = description([primariesKey: "ITU_R_709_2", transferKey: "SDR"])
        let other = description([kCMFormatDescriptionExtension_YCbCrMatrix: "ITU_R_2020"])
        let secondary = description([primariesKey: "P3_D65"])
        let trackSet = CoreMediaLogMetadata.extract(tracks: [[primary, other], [secondary]])
        precondition(trackSet?.state(.transfer) == .unrecognized)
        precondition(trackSet?.state(.primaries) == .recognized("BT.709"))
        precondition(trackSet?.state(.matrix) == .absent)
        precondition(trackSet?.state(.matrix, origin: .coreMedia(track: 0, description: 1)) == .recognized("ITU_R_2020"))
        precondition(trackSet?.state(.primaries, origin: .coreMedia(track: 1, description: 0)) == .recognized("P3_D65"))
        if #available(macOS 14.2, *) {
            let log = description([kCMFormatDescriptionExtension_LogTransferFunction: "com.apple.apple-wide-gamut.apple-log"])
            let partial = VideoColorMetadata(sonyGammaValues: [], sonyGamutValues: ["s-gamut3-cine"], codingEquations: [])
            let combined = CoreMediaLogMetadata.extract(tracks: [[log]], sony: partial)
            precondition(combined?.gamma?.classification == .appleLog2 && combined?.gamut?.classification == .sonySGamut3Cine)
            let ambiguous = CoreMediaLogMetadata.extract(tracks: [[log, other]], sony: partial)
            precondition(ambiguous?.gamut == nil && ambiguous?.values(.captureGamut, origin: .sonyNRTM).count == 1)
            let conflicting = VideoColorMetadata(sonyGammaValues: ["s-log3", "s-log3"], sonyGamutValues: [], codingEquations: [])
            let conflict = CoreMediaLogMetadata.extract(tracks: [[log]], sony: conflicting)
            precondition(conflict?.state(.gamma) == .conflict && conflict?.gamma?.classification == nil)
            precondition(conflict?.values(.gamma).count == 2)
        }
        precondition(model("com.apple.rec2020.apple-log")?.gammaDisplayName == "Apple Log")
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.gammaDisplayName == "Apple Log 2")
        precondition(model("unknown")?.gammaDisplayName == nil)
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.gamutDisplayName == nil)
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.codingEquations.isEmpty == true)
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.yCbCrMatrices == ["ITU_R_2020"])
        let sony = VideoColorMetadata(sonyGammaValues: ["s-log3-cine"], sonyGamutValues: ["s-gamut3-cine"], codingEquations: ["rec709"])
        precondition(sony?.gammaDisplayName == "S-Log3")
        precondition(sony?.gamutDisplayName == "S-Gamut3.Cine")
        precondition(sony?.yCbCrMatrices.isEmpty == true)
        precondition(sony?.codingEquations == ["rec709"])
        precondition(VideoColorMetadata.displayValues(["", "  "]) == nil)
        precondition(sony?.presentationValue(.gamma) == "S-Log3")
        precondition(sony?.presentationValue(.captureGamut) == "S-Gamut3.Cine")
        precondition(model("unknown")?.presentationValue(.gamma) == "unknown")
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.presentationValue(.gamma) == "Apple Log 2")
        precondition(model("com.apple.apple-wide-gamut.apple-log")?.presentationValue(.primaries) == nil)
        let standard = CoreMediaLogMetadata.extract(tracks: [[description([transferKey: "ITU_R_709_2", primariesKey: "ITU_R_709_2"])]])
        precondition(standard?.presentationValue(.transfer) == "BT.709")
        precondition(standard?.presentationValue(.primaries) == "BT.709")
        let signalOnly = CoreMediaLogMetadata.extract(tracks: [[description([transferKey: "ITU_R_2100_HLG"])]])
        precondition(signalOnly?.gammaPresentation?.labelKey == "hover.video.signalTransfer")
        precondition(signalOnly?.gammaPresentation?.value == "HLG" && signalOnly?.gamutPresentation == nil)
        let primariesOnly = CoreMediaLogMetadata.extract(tracks: [[description([primariesKey: "ITU_R_709_2"])]])
        precondition(primariesOnly?.gamutPresentation?.labelKey == "hover.video.signalPrimaries")
        precondition(primariesOnly?.gamutPresentation?.value == "BT.709" && primariesOnly?.gammaPresentation == nil)
        let captureAndSignal = CoreMediaLogMetadata.extract(tracks: [[primary]], sony: sony)
        precondition(captureAndSignal?.gammaPresentation?.value == "S-Log3")
        precondition(captureAndSignal?.gamutPresentation?.value == "S-Gamut3.Cine")
        let origin = VideoColorMetadata.Origin.coreMedia(track: 0, description: 0)
        let conflictSignal = VideoColorMetadata(observations: [
            .init(origin: origin, field: .transfer, raw: "ITU_R_709_2"),
            .init(origin: origin, field: .transfer, raw: "ITU_R_2100_HLG")
        ], summaryOrigins: [origin])
        precondition(conflictSignal?.state(.transfer) == .conflict)
        precondition(conflictSignal?.gammaPresentation?.labelKey == "hover.video.signalTransfer")
        precondition(conflictSignal?.gammaPresentation?.value == "BT.709, HLG")
        precondition(CoreMediaLogMetadata.extract(tracks: [[description([:])]]) == nil)
        let disputed = VideoColorMetadata(sonyGammaValues: ["s-log2", "s-log3"], sonyGamutValues: [], codingEquations: [])
        precondition(disputed?.presentationValue(.gamma) == "s-log2, s-log3")
        func format(_ attributes: [CFString: Any], codec: FourCharCode = kCMVideoCodecType_HEVC) -> CMFormatDescription {
            var result: CMFormatDescription?
            precondition(CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: 16, height: 16,
                extensions: attributes as CFDictionary, formatDescriptionOut: &result) == noErr)
            return result!
        }
        func hdr(_ tracks: [[CMFormatDescription]]) -> String? {
            CoreMediaLogMetadata.hdrFormat(tracks: tracks, color: CoreMediaLogMetadata.extract(tracks: tracks))
        }
        let pq = format([transferKey: "SMPTE_ST_2084_PQ"])
        let hlg = format([transferKey: "ITU_R_2100_HLG"])
        let dv = format([:], codec: kCMVideoCodecType_DolbyVisionHEVC)
        let mastering = Data([0x33,0xc2,0x86,0xc4,0x1d,0x4c,0x0b,0xb8,0x84,0xd0,0x3e,0x80,0x3d,0x13,0x40,0x42,0,0x98,0x96,0x80,0,0,0,1])
        let staticFields: [CFString: Any] = [primariesKey: "ITU_R_2020", kCMFormatDescriptionExtension_YCbCrMatrix: "ITU_R_2020",
                                             kCMFormatDescriptionExtension_BitsPerComponent: 10,
                                             kCMFormatDescriptionExtension_MasteringDisplayColorVolume: mastering]
        let dvRecord = Data([1, 0, 16, 7]) + Data(repeating: 0, count: 20)
        let atomsKey = kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        precondition(hdr([[format([atomsKey: ["dvvC": dvRecord]])]]) == "Dolby Vision")
        precondition(hdr([[format([atomsKey: ["dvvC": Data(dvRecord.prefix(3))]])]]) == nil)
        precondition(hdr([[format([transferKey: "ITU_R_709_2"]), pq]]) == nil)
        let hdr10 = format(staticFields.merging([transferKey: "SMPTE_ST_2084_PQ"]) { _, value in value })
        precondition(hdr([[format([transferKey: "ITU_R_709_2"])]]) == "SDR")
        precondition(hdr([[hlg]]) == "HLG" && hdr([[pq]]) == nil)
        precondition(hdr([[hdr10]]) == "HDR10" && hdr([[format([:])]]) == nil)
        precondition(hdr([[pq, dv]]) == "Dolby Vision" && hdr([[pq], [dv]]) == "Dolby Vision")
        precondition(hdr([[pq], [format(staticFields)]]) == nil)
        precondition(hdr([[hlg], [hdr10]]) == "HLG / HDR10")
        print("Synthetic Apple checks: PASS")
        for path in CommandLine.arguments.dropFirst() {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            let tracks = try await asset.loadTracks(withMediaType: .video)
            var descriptions: [[CMFormatDescription]] = []
            for track in tracks { descriptions.append(try await track.load(.formatDescriptions)) }
            let color = CoreMediaLogMetadata.extract(tracks: descriptions)
            precondition(color?.gamma?.classification == .appleLog2)
            precondition(color?.gamut == nil)
            print("Real video model: appleLog2; gamma=\(color!.gamma!.originalValues); primaries absent; matrix=\(color!.yCbCrMatrices)")
        }
    }
}
