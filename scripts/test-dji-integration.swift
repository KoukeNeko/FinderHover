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

        // Timed djmd fixture routed through MediaExtractor verifies D-Log M presentation.
        let djmdSample = pb(1, pb(1, pb(1, Data("dvtm_oq101.proto".utf8)) + pb(2, Data("02.01.13".utf8))))
            + pb(2, pb(1, scalar(2, 0)) + pb(4, scalar(1, 19)))
        let stsd = box("stsd", be(0) + be(1) + box("djmd", Data(repeating: 0, count: 6) + be(1, 2) + be(0)))
        let stsz = box("stsz", be(0) + be(0) + be(1) + be(UInt64(djmdSample.count)))
        let stsc = box("stsc", be(0) + be(1) + be(1) + be(1) + be(1))
        let placeholderStco = box("stco", be(0) + be(1) + be(0))
        let hdlr = box("hdlr", be(0) + be(0) + Data("meta".utf8))
        let stbl = box("stbl", stsd + stsz + stsc + placeholderStco)
        let moovPlaceholder = box("moov", box("trak", box("mdia", hdlr + box("minf", stbl))))
        let mdatOffset = UInt64(moovPlaceholder.count + 8)
        let stco = box("stco", be(0) + be(1) + be(mdatOffset))
        let moov = box("moov", box("trak", box("mdia", hdlr + box("minf", box("stbl", stsd + stsz + stsc + stco)))))
        let timedURL = try write("osmo360-dlogm.mp4", moov + box("mdat", djmdSample))
        let timedMeta = await MediaExtractor.extractVideoMetadata(from: timedURL)
        check(timedMeta?.djiColor?.colorConsensusMode == "D-Log M", "Timed djmd D-Log M consensus via MediaExtractor")
        check(timedMeta?.colorMetadata?.gammaPresentation?.labelKey == "hover.video.Gamma"
              && timedMeta?.colorMetadata?.gammaPresentation?.value == "D-Log M",
              "Timed djmd D-Log M reaches gammaPresentation")

        // FH-12: exercise both orders through MediaExtractor, including the hover label.
        let largeFrame = pb(3, Data(repeating: 0xab, count: 250_000))
        let stream = pb(2, pb(1, scalar(2, 0)) + pb(4, scalar(1, 19)))
        for frameFirst in [true, false] {
            let pair = frameFirst ? largeFrame + stream : stream + largeFrame
            var sizes = be(UInt64(djmdSample.count)), payload = djmdSample
            for _ in 0..<17 {
                sizes += be(UInt64(pair.count))
                payload += pair
            }
            let sz = box("stsz", be(0) + be(0) + be(18) + sizes)
            let sc = box("stsc", be(0) + be(1) + be(1) + be(18) + be(1))
            func movieHeader(_ start: UInt64) -> Data {
                let co = box("stco", be(0) + be(1) + be(start))
                let table = box("stbl", stsd + sz + sc + co)
                return box("moov", box("trak", box("mdia", hdlr + box("minf", table))))
            }
            let start = UInt64(movieHeader(0).count + 8)
            let url = try write("mixed-\(frameFirst).mp4", movieHeader(start) + box("mdat", payload))
            #if FINDERHOVER_TEST_READS
            let first = start + UInt64(djmdSample.count + (frameFirst ? 0 : stream.count) + largeFrame.count - 250_000)
            let forbidden = (0..<17).map { i -> Range<UInt64> in
                let base = first + UInt64(i * pair.count)
                return base..<(base + 250_000)
            }
            var limits = DJIColorMetadata.Limits()
            limits.didRead = { read in
                precondition(!forbidden.contains { $0.overlaps(read) }, "FrameMeta payload read")
            }
            let traced = try DJIColorMetadata.read(url, limits: limits)
            check(traced.colorConsensusMode == "D-Log M", "traced mixed sample")
            #endif
            let video = await MediaExtractor.extractVideoMetadata(from: url)
            let track = video?.djiColor?.tracks.first
            check(track?.scanComplete == true && track?.samplesRead == 18 && track?.observations.count == 18 &&
                  video?.djiColor?.colorConsensusMode == "D-Log M", "mixed-order metadata completeness")
            check(video?.colorMetadata?.gammaPresentation?.labelKey == "hover.video.Gamma" &&
                  video?.colorMetadata?.gammaPresentation?.value == "D-Log M", "mixed-order hover gamma")
        }

        // Keep mdat and offsets identical, swapping only the two trak boxes.
        for count in [32768, 32769] {
            let debugEntry = box("dbgi", Data(repeating: 0, count: 6) + be(1, 2))
            let debugSD = box("stsd", be(0) + be(1) + debugEntry)
            let debugSZ = box("stsz", be(0) + be(1) + be(UInt64(count)))
            let debugSC = box("stsc", be(0) + be(1) + be(1) + be(UInt64(count)) + be(1))
            func track(_ tables: Data, _ offset: UInt64) -> Data {
                let co = box("stco", be(0) + be(1) + be(offset))
                return box("trak", box("mdia", hdlr + box("minf", box("stbl", tables + co))))
            }
            let colorTables = stsd + stsz + stsc
            let debugTables = debugSD + debugSZ + debugSC
            let start = UInt64(16 + track(colorTables, 0).count + track(debugTables, 0).count)
            let color = track(colorTables, start)
            let debug = track(debugTables, start + UInt64(djmdSample.count))
            let payload = box("mdat", djmdSample + Data(repeating: 255, count: count))
            for (index, tracks) in [color + debug, debug + color].enumerated() {
                let url = try write("debug-\(count)-\(index).mp4", box("moov", tracks) + payload)
                #if FINDERHOVER_TEST_READS
                let debugStart = start + UInt64(djmdSample.count)
                var limits = DJIColorMetadata.Limits()
                limits.didRead = { range in precondition(range.upperBound <= debugStart, "Read debug payload") }
                _ = try DJIColorMetadata.read(url, limits: limits)
                #endif
                let video = await MediaExtractor.extractVideoMetadata(from: url)
                let result = video?.djiColor
                let debugTrack = result?.tracks.first { $0.kind == "dbgi" }
                check(result?.colorConsensusMode == "D-Log M" && video?.colorMetadata?.gammaPresentation?.value == "D-Log M",
                      "dbgi count=\(count) order=\(index) lost D-Log M")
                check(debugTrack?.samplesRead == 0 && debugTrack?.sampleCount == count
                      && (result?.bytesRead ?? Int.max) < Int(start) + djmdSample.count + 128, "Opaque debug payload")
            }
        }

        let extras = Data(quickTimeColorGamma("D-Log").dropFirst(8)) + box("mvex", Data())
        let fragmentedOffset = box("stco", be(0) + be(1) + be(mdatOffset + UInt64(extras.count)))
        let fragmentedTable = box("stbl", stsd + stsz + stsc + fragmentedOffset)
        let fragmentedTrack = box("trak", box("mdia", hdlr + box("minf", fragmentedTable)))
        let fragmentedURL = try write("fragmented-conflict.mp4", box("moov", extras + fragmentedTrack) + box("mdat", djmdSample))
        let partial = await MediaExtractor.extractVideoMetadata(from: fragmentedURL)
        check(partial?.djiColor?.conflicting == true && partial?.djiColor?.tracks.first?.scanComplete == false,
              "Incomplete timed declaration still conflicts with global D-Log")
        check(partial?.djiColor?.colorConsensusMode == nil, "No consensus for incomplete conflict")
        check(partial?.colorMetadata?.gammaPresentation == nil,
              "Incomplete conflict must not present global D-Log: \(String(describing: partial?.colorMetadata?.gammaPresentation))")

        // Conflicting DJI modes (19=D-Log M and 0=Default) on one djmd track must not surface unambiguous D-Log M.
        let s19 = pb(1, pb(1, pb(1, Data("dvtm_oq101.proto".utf8)) + pb(2, Data("02.01.13".utf8))))
            + pb(2, pb(1, scalar(2, 0)) + pb(4, scalar(1, 19)))
        let s0 = pb(2, pb(1, scalar(2, 0)) + pb(4, Data()))
        let sz2 = box("stsz", be(0) + be(0) + be(2) + be(UInt64(s19.count)) + be(UInt64(s0.count)))
        let sc2 = box("stsc", be(0) + be(1) + be(1) + be(2) + be(1))
        let ph2 = box("stco", be(0) + be(1) + be(0))
        let moovPh2 = box("moov", box("trak", box("mdia", hdlr + box("minf", box("stbl", stsd + sz2 + sc2 + ph2)))))
        let stco2 = box("stco", be(0) + be(1) + be(UInt64(moovPh2.count + 8)))
        let conflictURL = try write("osmo360-conflict.mp4",
                                    box("moov", box("trak", box("mdia", hdlr + box("minf", box("stbl", stsd + sz2 + sc2 + stco2)))))
                                        + box("mdat", s19 + s0))
        let conflictMeta = await MediaExtractor.extractVideoMetadata(from: conflictURL)
        check(conflictMeta?.djiColor?.conflicting == true && conflictMeta?.colorMetadata?.state(.gamma) == .conflict,
              "Mixed DJI mode 19 and 0 surfaces as gamma conflict")

        // Recognized DJI colorMode (1=D-Cinelike) uses DJI color mode provenance label.
        let dCinelike = VideoColorMetadata(observations: [
            .init(origin: .djiMetadata(schema: "dvtm_oq101.proto", track: 1, complete: true), field: .colorMode, raw: "1")
        ], summaryOrigins: [.djiMetadata(schema: "dvtm_oq101.proto", track: 1, complete: true)])
        check(dCinelike?.gammaPresentation?.labelKey == "hover.video.djiColorMode"
              && dCinelike?.gammaPresentation?.value == "D-Cinelike",
              "DJI D-Cinelike uses DJI colorMode provenance label")

        // Fragmented DJI metadata-only file retains observations without exposing a clip-wide gamma.
        let fragMeta = box("meta", box("hdlr", be(0) + be(0) + Data("mdta".utf8))
            + box("keys", be(0) + be(1) + box("mdta", Data("com.dji.camera.ColorGammaSxS".utf8)))
            + box("ilst", be(UInt64(16 + 6 + 8)) + be(1) + box("data", be(1) + be(0) + Data("D-Log2".utf8))))
        let fragURL = try write("fragmented-dji.mp4", box("moov", fragMeta + box("mvex", Data())))
        let fragResult = await MediaExtractor.extractVideoMetadata(from: fragURL)
        check(fragResult != nil && fragResult?.djiColor?.colorConsensusMode == nil
              && fragResult?.colorMetadata?.gammaPresentation == nil,
              "Fragmented DJI file keeps VideoMetadata without clip-wide gamma")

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
