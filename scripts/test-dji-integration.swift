import Foundation

@main
struct DJIIntegrationTests {
    static func be(_ n: UInt64, _ width: Int = 4) -> Data {
        Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) })
    }
    static func box(_ name: String, _ payload: Data) -> Data {
        be(UInt64(payload.count + 8)) + Data(name.utf8) + payload
    }
    static func vi(_ n: UInt64) -> Data {
        var v = n, out = Data()
        repeat { let b = UInt8(v & 127); v >>= 7; out.append(b | (v == 0 ? 0 : 128)) } while v != 0
        return out
    }
    static func pb(_ tag: Int, _ value: Data) -> Data { vi(UInt64(tag * 8 + 2)) + vi(UInt64(value.count)) + value }
    static func scalar(_ tag: Int, _ value: UInt64) -> Data { vi(UInt64(tag * 8)) + vi(value) }

    static func quickTimeColorGamma(_ value: String) -> Data {
        let keys = box("keys", be(0) + be(1) + box("mdta", Data("com.dji.camera.ColorGammaSxS".utf8)))
        let item = be(UInt64(16 + value.utf8.count + 8)) + be(1) + box("data", be(1) + be(0) + Data(value.utf8))
        let meta = box("meta", box("hdlr", be(0) + be(0) + Data("mdta".utf8)) + keys + box("ilst", item))
        return box("moov", meta)
    }

    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            checks += 1
        }
        func write(_ name: String, _ data: Data) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }

        // Synthetic QuickTime ColorGammaSxS integration through MediaExtractor (unopenable by AVFoundation).
        let dlog2URL = try write("pocket4p-dlog2.mp4", quickTimeColorGamma("D-Log2"))
        let dlog2Meta = await MediaExtractor.extractVideoMetadata(from: dlog2URL)
        check(dlog2Meta?.djiColor?.colorConsensusMode == "D-Log 2", "DJI consensus reaches VideoMetadata")
        check(dlog2Meta?.colorMetadata?.gammaPresentation?.labelKey == "hover.video.Gamma"
              && dlog2Meta?.colorMetadata?.gammaPresentation?.value == "D-Log 2",
              "DJI D-Log 2 reaches gammaPresentation")
        check(dlog2Meta?.colorMetadata?.gamutPresentation == nil, "DJI D-Log 2 does not invent gamut")

        let dlogURL = try write("pocket4p-dlog.mov", quickTimeColorGamma("D-Log"))
        let dlogMeta = await MediaExtractor.extractVideoMetadata(from: dlogURL)
        check(dlogMeta?.colorMetadata?.gammaPresentation?.labelKey == "hover.video.Gamma"
              && dlogMeta?.colorMetadata?.gammaPresentation?.value == "D-Log",
              "DJI D-Log reaches gammaPresentation")
        check(dlogMeta?.colorMetadata?.gamutPresentation == nil, "DJI D-Log does not invent gamut")

        // Conflicting QuickTime + djmd sources must not pick a single profile.
        let conflict = VideoColorMetadata(observations: [
            .init(origin: .djiQuickTime, field: .gamma, raw: "D-Log"),
            .init(origin: .djiMetadata(schema: "dvtm_osmo_pocket_4.proto", track: 2, complete: true), field: .gamma, raw: "22")
        ], summaryOrigins: [.djiQuickTime, .djiMetadata(schema: "dvtm_osmo_pocket_4.proto", track: 2, complete: true)])
        check(conflict?.state(.gamma) == .conflict, "DJI conflict preserved")

        // Default (0) in Action 6 must not be presented as a Log profile or override BT.709 signal transfer.
        let defaultWithSignal = VideoColorMetadata(observations: [
            .init(origin: .djiMetadata(schema: "dvtm_ac206.proto", track: 2, complete: true), field: .colorMode, raw: "0"),
            .init(origin: .coreMedia(track: 0, description: 0), field: .transfer, raw: "ITU_R_709_2"),
            .init(origin: .coreMedia(track: 0, description: 0), field: .primaries, raw: "ITU_R_709_2")
        ], summaryOrigins: [.coreMedia(track: 0, description: 0)])
        check(defaultWithSignal?.gammaPresentation?.labelKey == "hover.video.signalTransfer"
              && defaultWithSignal?.gammaPresentation?.value == "BT.709",
              "DJI Default falls back to signalTransfer")
        check(defaultWithSignal?.gamutPresentation?.labelKey == "hover.video.signalPrimaries"
              && defaultWithSignal?.gamutPresentation?.value == "BT.709",
              "DJI Default keeps signalPrimaries")

        // Synthetic D-Log M via djmd + signal primaries: must not invent Rec.709 or D-Gamut as captureGamut.
        let dlogMWithSignal = VideoColorMetadata(observations: [
            .init(origin: .djiMetadata(schema: "dvtm_Mini5Pro.proto", track: 1, complete: true), field: .gamma, raw: "19"),
            .init(origin: .coreMedia(track: 0, description: 0), field: .transfer, raw: "ITU_R_709_2"),
            .init(origin: .coreMedia(track: 0, description: 0), field: .primaries, raw: "ITU_R_709_2")
        ], summaryOrigins: [.djiMetadata(schema: "dvtm_Mini5Pro.proto", track: 1, complete: true), .coreMedia(track: 0, description: 0)])
        check(dlogMWithSignal?.gammaPresentation?.labelKey == "hover.video.Gamma"
              && dlogMWithSignal?.gammaPresentation?.value == "D-Log M",
              "DJI D-Log M reaches gammaPresentation")
        check(dlogMWithSignal?.gamutPresentation?.labelKey == "hover.video.signalPrimaries"
              && dlogMWithSignal?.gamutPresentation?.value == "BT.709",
              "DJI D-Log M keeps signalPrimaries without inventing captureGamut")

        // Optional real camera-original clips passed as CLI arguments.
        for path in CommandLine.arguments.dropFirst() {
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            let metadata = await MediaExtractor.extractVideoMetadata(from: url)
            let gamma = metadata?.colorMetadata?.gammaPresentation
            let gamut = metadata?.colorMetadata?.gamutPresentation
            print("REAL \(name): djiConsensus=\(metadata?.djiColor?.colorConsensusMode ?? "nil") gamma=\(gamma.map { "\($0.labelKey)=\($0.value)" } ?? "nil") gamut=\(gamut.map { "\($0.labelKey)=\($0.value)" } ?? "nil")")
            check(metadata != nil, "supplied DJI clip produces VideoMetadata")
        }
        print("PASS DJI integration: \(checks) checks")
    }
}
