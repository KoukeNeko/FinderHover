// Synthetic cndm containers exercise the production reader. Optional arguments:
// four EOS C50 clips (Canon 709, Wide DR, Canon Log 2, Canon Log 3), in that order.
import Foundation
import CoreMedia
import Darwin

@main struct CanonAcquisitionTests {
    static let log2 = "060e2b340401010d0e15000102000000"
    static let log3 = "060e2b340401010d0e15000107000000"
    static let cinema = "060e2b340401010d0e15000202000000"
    static func hex(_ value: String) -> Data {
        let chars = Array(value)
        return Data(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...$0 + 1]), radix: 16)! })
    }
    static func be(_ value: Int, _ size: Int = 4) -> Data {
        Data((0..<size).reversed().map { UInt8((UInt64(value) >> ($0 * 8)) & 255) })
    }
    static func le(_ value: Int) -> Data { Data(be(value).reversed()) }
    static func box(_ name: String, _ body: Data, extended: Bool = false) -> Data {
        extended ? be(1) + Data(name.utf8) + be(body.count + 16, 8) + body : be(body.count + 8) + Data(name.utf8) + body
    }
    static func sample(_ gamma: [String], _ gamut: [String], lookGamma: [UInt8] = [], lookPrimaries: [UInt8] = []) -> Data {
        var tags = Data()
        for (tag, values) in [(0xe211, gamma), (0xe212, gamut)] {
            for value in values { tags += be(tag, 2) + be(16, 2) + hex(value) }
        }
        for (tag, values) in [(0xe20e, lookGamma), (0xe20f, lookPrimaries)] {
            for value in values { tags += be(tag, 2) + be(1, 2) + Data([value]) }
        }
        let klv = hex("060e2b34025301010c0201017f010000") + Data([0x82]) + be(tags.count, 2) + tags
        return le(2) + le(klv.count) + klv
    }
    static func movie(_ samples: [Data], type: String = "cndm", extended: Bool = false,
                      co64: Bool = false, chunks: Bool = false, offsetAdjustment: Int = 0,
                      declaredCount: Int? = nil, fixed: Bool = false, extensions: Data = Data()) -> Data {
        func moov(_ offset: Int) -> Data {
            let stsd = box("stsd", be(0) + be(1) + box(type, Data(repeating: 0, count: 8)))
            let count = declaredCount ?? samples.count
            let stsz = box("stsz", be(0) + be(fixed ? samples[0].count : 0) + be(count) +
                           (fixed ? Data() : samples.map { be($0.count) }.reduce(Data(), +)))
            let stsc = box("stsc", be(0) + be(1) + be(1) + be(chunks ? 1 : samples.count) + be(1))
            var positions = [offset]
            if chunks {
                for sample in samples.dropLast() { positions.append(positions.last! + sample.count) }
            }
            let stco = box(co64 ? "co64" : "stco", be(0) + be(positions.count) +
                           positions.map { be($0, co64 ? 8 : 4) }.reduce(Data(), +))
            return box("moov", extensions + box("trak", box("mdia", box("minf", box("stbl", stsd + stsz + stsc + stco)))), extended: extended)
        }
        let header = moov(0)
        return moov(header.count + 8 + offsetAdjustment) + box("mdat", samples.reduce(Data(), +))
    }
    static func model(_ values: CanonAcquisitionMetadata.Result, representations: Int = 1) -> VideoColorMetadata? {
        var desc: CMFormatDescription?
        precondition(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
            width: 16, height: 16, extensions: nil, formatDescriptionOut: &desc) == 0)
        return CoreMediaLogMetadata.extract(tracks: Array(repeating: [desc!], count: representations), canon: values.observations)
    }
    static func main() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        func parse(_ bytes: Data) throws -> CanonAcquisitionMetadata.Result {
            try bytes.write(to: url)
            return try CanonAcquisitionMetadata.read(url)
        }
        let a = sample([log2], [cinema]), b = sample([log3], [cinema])
        for (payload, expected) in [(a, "Canon Log 2"), (b, "Canon Log 3")] {
            for variant in 0..<4 {
                let result = try parse(movie([payload, payload], extended: variant == 1,
                    co64: variant == 2, chunks: variant == 2, fixed: variant == 3))
                precondition(result.samplesRead == 2)
                precondition(model(result)?.presentationValue(.gamma) == expected)
                precondition(model(result)?.presentationValue(.captureGamut) == "Cinema Gamut")
                precondition(model(result)?.presentationValue(.primaries) == nil)
                precondition(result.observations.allSatisfy {
                    if case .canonAcquisition(_, true) = $0.origin { return true }; return false
                })
            }
        }
        let base = sample([log2], [cinema], lookGamma: [5], lookPrimaries: [2])
        let tfhd = box("tfhd", be(0) + be(1))
        for fragmented in [
            movie([base]) + box("moof", box("traf", tfhd + box("trun", be(0) + be(1)))),
            movie([base]) + box("moof", box("traf", Data())),
            movie([base], extensions: box("mvex", box("trex", be(0) + be(1) + be(1) + be(0) + be(0) + be(0))))
        ] {
            let partial = try parse(fragmented)
            precondition(partial.samplesRead == 1 && partial.observations.count == 4)
            precondition(partial.observations.allSatisfy {
                switch $0.origin {
                case .canonAcquisition(_, false), .canonLook(_, false): return true
                default: return false
                }
            })
            precondition(model(partial)?.gammaPresentation == nil && model(partial)?.gamutPresentation == nil)
        }
        let conflict = try parse(movie([a,b]))
        precondition(model(conflict)?.state(.gamma) == .conflict)
        precondition(model(conflict)?.gamma?.classification == nil)
        let duplicate = try parse(movie([sample([log2,log2],[cinema])]))
        precondition(model(duplicate)?.gamma?.classification == .canonLog2)

        let lookCases: [(UInt8, UInt8, VideoLogProfile, VideoColorGamut, String, String)] = [
            (3, 0, .canon709, .bt709, "Canon 709", "BT.709"),
            (4, 0, .canonWideDR, .bt709, "Wide DR", "BT.709"),
            (5, 2, .canonLog2, .canonCinemaGamut, "Canon Log 2", "Cinema Gamut"),
            (6, 2, .canonLog3, .canonCinemaGamut, "Canon Log 3", "Cinema Gamut"),
            (5, 1, .canonLog2, .bt2020, "Canon Log 2", "BT.2020")
        ]
        for (gammaCode, primariesCode, gammaClass, primariesClass, gammaName, primariesName) in lookCases {
            let result = try parse(movie([sample([log2], [cinema], lookGamma: [gammaCode], lookPrimaries: [primariesCode])]))
            let color = model(result)!
            precondition(color.values(.lookGamma).map(\.raw) == [String(format: "%02x", gammaCode)])
            precondition(color.lookGamma?.classification == gammaClass)
            precondition(color.lookPrimaries?.classification == primariesClass)
            precondition(color.lookGammaDisplayName == gammaName && color.lookPrimariesDisplayName == primariesName)
        }
        let look709Result = try parse(movie([sample(["060e2b34040101010401010101020000"], ["060e2b34040101060401010103030000"], lookGamma: [3], lookPrimaries: [0])]))
        let look709 = model(look709Result)!
        precondition(look709.gammaPresentation?.labelKey == "hover.video.gammaLook")
        precondition(look709.gammaPresentation?.value == "Canon 709")
        precondition(look709.gamutPresentation?.labelKey == "hover.video.primariesLook")
        precondition(look709.gamutPresentation?.value == "BT.709")
        let wideDRResult = try parse(movie([sample(["060e2b34040101010401010101020000"], ["060e2b34040101060401010103030000"], lookGamma: [4], lookPrimaries: [0])]))
        let wideDR = model(wideDRResult)!
        precondition(wideDR.gammaPresentation?.value == "Wide DR")
        precondition(wideDR.gammaPresentation?.labelKey == "hover.video.gammaLook")
        // Recognized capture values retain priority over divergent Look tags.
        let captureWinsResult = try parse(movie([sample([log3], [cinema], lookGamma: [3], lookPrimaries: [0])]))
        let captureWins = model(captureWinsResult)!
        precondition(captureWins.gammaPresentation?.labelKey == "hover.video.gammaCaptureLook")
        precondition(captureWins.gammaPresentation?.value == "Canon Log 3 / Canon 709")
        precondition(captureWins.gamutPresentation?.labelKey == "hover.video.gamutCaptureLook")
        precondition(captureWins.gamutPresentation?.value == "Cinema Gamut / BT.709")
        precondition(captureWins.lookGammaDisplayName == "Canon 709")
        precondition(captureWins.lookPrimariesDisplayName == "BT.709")
        let captureConflictResult = try parse(movie([
            sample([log2], [cinema], lookGamma: [3], lookPrimaries: [0]),
            sample([log3], ["060e2b34040101060401010103030000"], lookGamma: [3], lookPrimaries: [0])
        ]))
        let captureConflict = model(captureConflictResult)!
        precondition(captureConflict.state(.gamma) == .conflict)
        precondition(captureConflict.gammaPresentation?.labelKey == "hover.video.gammaCaptureLook")
        precondition(captureConflict.gammaPresentation?.value.contains("Canon 709") == true)
        precondition(captureConflict.state(.captureGamut) == .conflict)
        precondition(captureConflict.gamutPresentation?.labelKey == "hover.video.gamutCaptureLook")
        precondition(captureConflict.gamutPresentation?.value.contains("BT.709") == true)
        let unavailableResult = try parse(movie([sample([], [], lookGamma: [0xff], lookPrimaries: [0xff])]))
        let unavailableLook = model(unavailableResult)!
        precondition(unavailableLook.lookGamma?.classification == nil && unavailableLook.lookPrimaries?.classification == nil)
        precondition(unavailableLook.lookGammaDisplayName == nil && unavailableLook.lookPrimariesDisplayName == nil)
        precondition(unavailableLook.values(.lookGamma).first?.raw == "ff")
        precondition(unavailableLook.values(.lookGamma).first?.origin == .canonLook(track: 0, complete: true))
        let provenanceGuard = VideoColorMetadata(observations: [
            .init(origin: .canonLook(track: 0, complete: true), field: .gamma, raw: "05"),
            .init(origin: .canonAcquisition(track: 0, complete: true), field: .lookGamma, raw: "05")
        ], summaryOrigins: [.canonLook(track: 0, complete: true), .canonAcquisition(track: 0, complete: true)])!
        precondition(provenanceGuard.gamma?.classification == nil && provenanceGuard.lookGamma?.classification == nil)
        let reservedResult = try parse(movie([sample([], [], lookGamma: [7], lookPrimaries: [3])]))
        let reservedLook = model(reservedResult)!
        precondition(reservedLook.lookGamma?.classification == nil && reservedLook.lookPrimaries?.classification == nil)
        let duplicateResult = try parse(movie([sample([], [], lookGamma: [4,4], lookPrimaries: [1,1])]))
        let duplicateLook = model(duplicateResult)!
        precondition(duplicateLook.lookGamma?.classification == .canonWideDR)
        precondition(duplicateLook.lookPrimaries?.classification == .bt2020)
        let duplicateLookConflict = model(try parse(movie([sample([], [], lookGamma: [3,4], lookPrimaries: [0,2])])))!
        precondition(duplicateLookConflict.state(.lookGamma) == .conflict)
        precondition(duplicateLookConflict.state(.lookPrimaries) == .conflict)
        let lookConflictResult = try parse(movie([sample([], [], lookGamma: [3]), sample([], [], lookGamma: [4])]))
        let lookConflict = model(lookConflictResult)!
        precondition(lookConflict.state(.lookGamma) == .conflict && lookConflict.lookGammaDisplayName == nil)
        precondition(lookConflict.values(.lookGamma).count == 2)
        let lookAbsentResult = try parse(movie([sample([log2], [cinema])]))
        let lookAbsent = model(lookAbsentResult)!
        precondition(lookAbsent.lookGamma == nil && lookAbsent.lookPrimaries == nil)
        let lookPartial = try parse(movie([sample([], [], lookGamma: [3]), sample([], [])]))
        precondition(model(lookPartial)?.lookGamma == nil)
        precondition(lookPartial.observations.contains { $0.field == .lookGamma && $0.origin == .canonLook(track: 0, complete: false) })
        var cancelChecks = 0
        do {
            _ = try CanonAcquisitionMetadata.read(url, shouldCancel: {
                cancelChecks += 1
                return cancelChecks > 3
            })
            preconditionFailure("Cancelled Canon parse returned a result")
        } catch is CancellationError {
            precondition(cancelChecks > 3)
        }
        let unknown = try parse(movie([sample(["060e2b340401010d0e150001ff000000"], [])]))
        precondition(model(unknown)?.state(.gamma) == .unrecognized && model(unknown)?.gamut == nil)
        let absent = try parse(movie([sample([],[])]))
        precondition(absent.observations.isEmpty)
        let partial = try parse(movie([a,sample([], [cinema])]))
        precondition(model(partial)?.gamma == nil && partial.observations.contains { $0.field == .gamma })
        precondition(model(partial)?.gamutDisplayName == "Cinema Gamut")
        let unrelated = try parse(movie([a], type: "rtmd"))
        precondition(unrelated.observations.isEmpty)
        for invalid in [movie([a]).dropLast(), be(3) + Data("moov".utf8),
                        movie([a], offsetAdjustment: -16), movie([a], declaredCount: 4097),
                        movie([a], declaredCount: 2), movie([Data([1,2,3])])] {
            do { _ = try parse(Data(invalid)); preconditionFailure("Malformed fixture accepted") } catch {}
        }
        // A final conflicting sample cannot be missed by checking only the first sample.
        let temporal = try parse(movie(Array(repeating: a, count: 50) + [b], chunks: true))
        precondition(temporal.samplesRead == 51 && model(temporal)?.state(.gamma) == .conflict)
        let noTables = box("moov", box("trak", box("mdia", box("minf", box("stbl", Data())))))
        do { _ = try parse(noTables); preconditionFailure("Missing sample table accepted") } catch {}
        let withinValueLimit = (0..<128).map { String(format: "060e2b340401010d0e150001%08x", $0) }
        let atBudget = try parse(movie([sample(withinValueLimit, [])]))
        precondition(atBudget.observations.count == 128)
        let unknowns = (0..<129).map { String(format: "060e2b340401010d0e150001%08x", $0) }
        do {
            _ = try parse(movie([sample(unknowns, [])]))
            preconditionFailure("Distinct-value budget ignored")
        } catch {
            precondition(String(describing: error) == "budget", "Expected budget error, got \(error)")
        }
        let largeSample = sample(Array(repeating: log2, count: 100), [cinema])
        do {
            _ = try parse(movie(Array(repeating: largeSample, count: 2100)))
            preconditionFailure("Read budget ignored")
        } catch {
            precondition(String(describing: error) == "budget", "Expected budget error, got \(error)")
        }
        // Metadata in a sparse 1 GiB mdat is located via tables, not a payload scan.
        let gap = 1 << 30
        let sparse = movie([a], offsetAdjustment: gap)
        let movieLength = Int(sparse.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        var prefix = Data(sparse.prefix(movieLength))
        prefix += be(a.count + gap + 8) + Data("mdat".utf8)
        try prefix.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: UInt64(prefix.count + gap))
        try handle.write(contentsOf: a)
        try handle.close()
        let sparseResult = try CanonAcquisitionMetadata.read(url)
        precondition(model(sparseResult)?.gammaDisplayName == "Canon Log 2" && sparseResult.bytesRead < 16384)
        // Multiple metadata tracks stay available but are not merged into one summary.
        let observations = duplicate.observations + duplicate.observations.map {
            VideoColorMetadata.Observation(origin: .canonAcquisition(track: 2, complete: true), field: $0.field, raw: $0.raw)
        }
        let multipleMetadata = CanonAcquisitionMetadata.Result(observations: observations, samplesRead: 2, bytesRead: 0)
        precondition(model(multipleMetadata)?.gamma == nil)
        precondition(model(duplicate, representations: 2)?.gamma == nil)
        let originals = Array(CommandLine.arguments.dropFirst())
        precondition(originals.isEmpty || originals.count == 4)
        let expected = [("Canon 709", "BT.709", "03", "00"),
                        ("Wide DR", "BT.709", "04", "00"),
                        ("Canon Log 2", "Cinema Gamut", "05", "02"),
                        ("Canon Log 3", "Cinema Gamut", "06", "02")]
        for (index, path) in originals.enumerated() {
            let original = URL(fileURLWithPath: path)
            let timings = try (0..<7).map { _ -> Duration in
                let start = ContinuousClock.now
                _ = try CanonAcquisitionMetadata.read(original)
                return start.duration(to: .now)
            }.sorted()
            let result = try CanonAcquisitionMetadata.read(original)
            let video = await MediaExtractor.extractVideoMetadata(from: original)
            precondition(video?.colorMetadata?.gammaPresentation?.value == expected[index].0)
            precondition(video?.colorMetadata?.gamutPresentation?.value == expected[index].1)
            precondition(video?.colorMetadata?.values(.lookGamma).first?.raw == expected[index].2)
            precondition(video?.colorMetadata?.values(.lookPrimaries).first?.raw == expected[index].3)
            precondition(video?.colorMetadata?.values(.lookGamma).first?.origin == .canonLook(track: index == 0 ? 2 : 3, complete: true))
            precondition(video?.colorMetadata?.values(.lookPrimaries).first?.origin == .canonLook(track: index == 0 ? 2 : 3, complete: true))
            print("Original", index + 1, "samples", result.samplesRead, "bytes", result.bytesRead,
                  "7 parser reads min/median/max", timings[0], timings[3], timings[6])
        }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            print("Test process peak RSS (includes AVFoundation and fixtures):", usage.ru_maxrss, "bytes")
        }
        print("Canon acquisition checks passed")
    }
}
