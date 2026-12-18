import Foundation
import CoreMedia
import os

@main struct CanonMXFSignalTests {
    static func main() async throws {
        try await synthetic()
        let originals = Array(CommandLine.arguments.dropFirst())
        if originals.isEmpty {
            print("SKIP original MXF files not supplied")
        }
        for path in originals {
            let name = URL(fileURLWithPath: path).lastPathComponent
            let start = ContinuousClock.now
            let result = try CanonMXFSignalMetadata.read(URL(fileURLWithPath: path))
            let elapsed = start.duration(to: .now)
            guard let d = result.descriptors.first else { fatalError("No color descriptor in \(name)") }
            let observations = d.raw.flatMap { field, vals in vals.map { VideoColorMetadata.Observation(origin: .canonMXFSignal(descriptorOffset: d.offset), field: field == .transfer ? .transfer : field == .primaries ? .primaries : .matrix, raw: $0) } }
            let model = VideoColorMetadata(observations: observations, summaryOrigins: [.canonMXFSignal(descriptorOffset: d.offset)])!
            precondition(model.gammaPresentation?.labelKey == "hover.video.signalTransfer")
            precondition(model.gamutPresentation?.labelKey == "hover.video.signalPrimaries")
            print("\(name): descriptor=0x\(String(d.offset,radix:16)), raw=\(d.raw), normalized=\(d.normalized), bytes=\(result.bytesRead), KLV=\(result.klvCount), time=\(elapsed)")
        }
        precondition(CanonMXFSignalMetadata.normalize(.primaries, "060E2B34010101060401010103030000") == nil)
        print("Canon MXF signal original regression checks passed")
    }
    static func hex(_ s: String) -> Data {
        var d = Data(); var i = s.startIndex
        while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }; return d
    }
    static func be(_ n: UInt64, _ width: Int) -> Data {
        Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) })
    }
    static let partition = hex("060e2b34020501010d01020101020400")
    static let primer = hex("060e2b34020501010d01020101050100")
    static let descriptor = hex("060e2b34025301010d01010101012800")
    static let mpeg = hex("060e2b34025301010d01010101015100")
    static let fill = hex("060e2b34010101020301021001000000")
    static let properties = ["060e2b34010101020401020101010200", "060e2b34010101090401020101060100", "060e2b34010101020401020101030100"]
    static let sdr = ["060E2B34040101010401010101020000", "060E2B34040101060401010103030000", "060E2B34040101010401010102020000"]
    static let hlg = ["060E2B340401010D04010101010B0000", "060E2B340401010D0401010103040000", "060E2B340401010D0401010102060000"]
    static func klv(_ key: Data, _ payload: Data) -> Data {
        key + (payload.count < 128 ? be(UInt64(payload.count), 1) : Data([0x83]) + be(UInt64(payload.count), 3)) + payload
    }
    static func local(_ tag: UInt64, _ value: Data) -> Data { be(tag, 2) + be(UInt64(value.count), 2) + value }
    static func metadata(_ values: [String], remap: Bool = false, key: Data = descriptor, track: UInt64? = nil, includePrimer: Bool = true) -> Data {
        let tags: [UInt64] = remap ? [0x8001,0x8002,0x8003] : [0x3210,0x3219,0x321a]
        var entries = Data()
        for i in 0..<104 {
            entries += be(i < 3 ? tags[i] : UInt64(0x9000+i), 2)
            entries += i < 3 ? hex(properties[i]) : (i == 3 ? hex("060e2b34010101050601010305000000") : Data(repeating: 0, count: 16))
        }
        var body = local(0xabcd, Data([1,2,3])) // valid unknown item
        for i in 0..<3 { body += local(tags[i], hex(values[i])) }
        if let track { body += local(0x9003, be(track, 4)) }
        let prefix = includePrimer ? klv(primer, be(104,4)+be(18,4)+entries) : Data()
        return prefix + klv(key, body)
    }
    static func movie(_ meta: Data, key: Data = partition, declared: UInt64? = nil) -> Data {
        var pack = Data(repeating: 0, count: 88)
        pack.replaceSubrange(4..<8, with: be(512,4))
        pack.replaceSubrange(32..<40, with: be(declared ?? UInt64(meta.count),8))
        return klv(key,pack)+meta
    }
    static func synthetic() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("synthetic.mxf")
        func parse(_ d: Data) throws -> CanonMXFSignalMetadata.Result { try d.write(to:file); return try CanonMXFSignalMetadata.read(file) }
        var checks = 0
        func reject(_ d: Data) throws {
            try d.write(to:file)
            do { _ = try CanonMXFSignalMetadata.read(file); fatalError("accepted invalid input") } catch { checks += 1 }
        }
        for key in [partition, hex("060e2b34020501010d01020101020100")] {
            let r = try parse(movie(metadata(sdr),key:key))
            precondition(r.descriptors[0].normalized == [.transfer:["SDR"], .primaries:["BT.709"], .matrix:["ITU_R_709_2"]]); checks += 1
        }
        let integrated = await MediaExtractor.extractVideoMetadata(from: file)
        precondition(integrated?.colorMetadata?.gammaPresentation?.value == "BT.709")
        precondition(integrated?.colorMetadata?.gamutPresentation?.labelKey == "hover.video.signalPrimaries")
        precondition(integrated?.colorMetadata?.values(.captureGamut).isEmpty == true)
        let remapped = try parse(movie(metadata(hlg,remap:true)))
        precondition(remapped.descriptors[0].normalized == [.transfer:["HLG"], .primaries:["BT.2020"], .matrix:["ITU_R_2020"]]); checks += 1
        var unknown = sdr; unknown[1] = "060E2B34010101060401010103030000"
        let u = try parse(movie(metadata(unknown)))
        precondition(u.descriptors[0].normalized[.primaries] == nil && u.descriptors[0].raw[.primaries] == [unknown[1]]); checks += 1
        unknown[0] = String(repeating:"AB",count:16)
        let v = try parse(movie(metadata(unknown))); precondition(v.descriptors[0].normalized[.transfer] == nil); checks += 1
        let duplicate = try parse(movie(metadata(sdr)+metadata(sdr)))
        precondition(duplicate.descriptors.count == 2 && duplicate.conflicts.isEmpty); checks += 1
        let conflict = try parse(movie(metadata(sdr)+metadata(hlg)))
        precondition(conflict.descriptors.count == 2 && conflict.conflicts.count == 3); checks += 1
        let combined = CoreMediaLogMetadata.extract(tracks: [], canonMXF: duplicate.descriptors)
        precondition(combined?.gammaPresentation?.value == "BT.709")
        let distinct = CoreMediaLogMetadata.extract(tracks: [[], []], canonMXF: duplicate.descriptors)
        precondition(distinct?.gammaPresentation == nil)
        let disagreement = CoreMediaLogMetadata.extract(tracks: [], canonMXF: conflict.descriptors)
        precondition(disagreement?.gammaPresentation == nil && disagreement?.gamutPresentation == nil)
        let unmapped = Array(repeating: String(repeating: "AB", count: 16), count: 3)
        _ = try parse(movie(metadata(sdr)+metadata(unmapped)))
        let uncertain = await MediaExtractor.extractVideoMetadata(from: file)
        precondition(uncertain?.colorMetadata?.observations.count == 6)
        precondition(uncertain?.colorMetadata?.gammaPresentation == nil && uncertain?.colorMetadata?.gamutPresentation == nil)
        // Both sets use a single Primer with remapped local tags.
        var av: CMFormatDescription?
        let ext = [kCMFormatDescriptionExtension_TransferFunction: "ITU_R_709_2",
                   kCMFormatDescriptionExtension_ColorPrimaries: "ITU_R_709_2"]
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
            width: 16, height: 16, extensions: ext as CFDictionary, formatDescriptionOut: &av)
        guard status == noErr, let av else { fatalError("fixture format description") }
        for (second, gamma, primaries) in [
            (hlg, nil, nil), (sdr, "BT.709", "BT.709"), (unmapped, nil, nil),
            ([hlg[0], sdr[1], sdr[2]], nil, "BT.709"),
            ([sdr[0], hlg[1], sdr[2]], "BT.709", nil)
        ] as [([String], String?, String?)] {
            let sets = metadata(sdr, remap: true) + metadata(second, remap: true, key: mpeg, includePrimer: false)
            let result = try parse(movie(sets))
            precondition(result.descriptors.count == 2 && result.descriptors[1].raw[.transfer] == [second[0]])
            let video = await MediaExtractor.extractVideoMetadata(from: file)
            let fromAV = CoreMediaLogMetadata.extract(tracks: [[av]], canonMXF: result.descriptors)
            for model in [video?.colorMetadata, fromAV] {
                guard let model else { fatalError("missing MXF observations") }
                let raw = model.observations.filter { if case .canonMXFSignal = $0.origin { true } else { false } }
                precondition(raw.count == 6 && Set(raw.map(\.origin)).count == 2)
                precondition(model.gammaPresentation?.value == gamma && model.gamutPresentation?.value == primaries)
                precondition(model.presentationValue(.transfer) == gamma && model.presentationValue(.primaries) == primaries)
                if second[2] == sdr[2] { precondition(!model.values(.matrix).isEmpty) }
            }
            if second == sdr {
                precondition(fromAV?.state(.transfer) == .recognized("SDR"))
                precondition(fromAV?.state(.primaries) == .recognized("BT.709"))
            } else if second == hlg {
                precondition(fromAV?.state(.transfer) == .conflict)
                precondition(fromAV?.state(.primaries) == .conflict)
                for tracks in [[[av], [av]], [[av, av]]] {
                    let multi = CoreMediaLogMetadata.extract(tracks: tracks, canonMXF: result.descriptors)
                    precondition(multi?.presentationValue(.transfer) == nil && multi?.gamutPresentation == nil)
                    precondition(multi?.values(.transfer, origin: .coreMedia(track: 0, description: 0)).count == 1)
                }
            }
            checks += 1
        }
        let linked = try parse(movie(metadata(sdr, track: 7) + metadata(sdr, key: mpeg, track: 9, includePrimer: false)))
        precondition(linked.descriptors.compactMap(\.linkedTrackID) == [7, 9])
        let independent = CoreMediaLogMetadata.extract(tracks: [[av]], canonMXF: linked.descriptors)
        precondition(independent?.presentationValue(.transfer) == nil && independent?.gamutPresentation == nil)
        try reject(movie(metadata(sdr) + klv(mpeg, be(0x3210,2) + be(16,2) + Data([1]))))
        let m = metadata(sdr); let padded = m + klv(fill,Data(repeating:0,count:80))
        try reject(movie(padded,declared:UInt64(m.count+20)))
        let prePrimerFill = klv(fill, Data(repeating: 0, count: 15))
        let padding = try parse(movie(prePrimerFill+padded,declared:UInt64(padded.count)))
        precondition(padding.descriptors.count == 1); checks += 1
        for version: UInt8 in [2, 1, 0x7f] {
            var key = fill
            key[7] = version
            let before = klv(key, Data(repeating: 0, count: 387)) // Primer at 512
            let inside = padded + klv(key, Data(repeating: 0, count: 15))
            let aligned = movie(before + inside, declared: UInt64(inside.count))
            precondition(aligned[512..<528] == primer)
            let result = try parse(aligned)
            precondition(result.descriptors.count == 1)
            try reject(movie(before + inside, declared: UInt64(inside.count - 1)))
            try reject(Data(aligned.dropLast()))
            checks += 1
        }
        for index in fill.indices where index != 7 {
            var other = fill
            other[index] ^= 1
            try reject(movie(klv(other, Data()) + m, declared: UInt64(m.count)))
        }
        try reject(movie(m + klv(descriptor,Data(repeating:0,count:80)), declared:UInt64(m.count+20)))
        try reject(movie(klv(primer,be(104,4)+be(17,4))))
        try reject(movie(m + klv(descriptor,be(0x3210,2)+be(65535,2))))
        try reject(movie(m + klv(descriptor,local(0x3210,Data([1])))))
        try reject(movie(m + descriptor + Data([0x80]))) // indefinite BER
        try reject(movie(m + descriptor + Data([0x89])+Data(repeating:0,count:9)))
        try reject(movie(m + descriptor + Data([0x88])+Data(repeating:255,count:8)))
        try reject(Data(movie(m).dropLast()))
        try reject(movie(Data(repeating:0,count:4)))
        try reject(movie(Data(),declared:33<<20))
        // Many tiny valid items exceed the read budget while staying below descriptor limit.
        let large = klv(descriptor,Data(repeating:0,count:1024*1024))
        try reject(movie(m+large))
        try movie(m).write(to:file)
        #if FINDERHOVER_TEST_READS
        let reached = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let count = OSAllocatedUnfairLock(initialState: 0)
        CanonMXFSignalMetadata.didRead.withLock { callback in
            callback = {
                let n = count.withLock { $0 += 1; return $0 }
                if n == 8 {
                    reached.signal()
                    precondition(resume.wait(timeout: .now() + 5) == .success)
                }
            }
        }
        defer { CanonMXFSignalMetadata.didRead.withLock { $0 = nil } }
        let extraction = Task.detached { await MediaExtractor.extractVideoMetadata(from: file) }
        precondition(reached.wait(timeout: .now() + 5) == .success, "reader did not reach checkpoint in extraction scope")
        let cancelledAt = ContinuousClock.now
        extraction.cancel()
        resume.signal()
        let cancelled = await extraction.value
        let elapsed = cancelledAt.duration(to: .now)
        precondition(cancelled == nil && elapsed < .seconds(2))
        precondition(count.withLock { $0 } == 8, "continued reading after cancellation")
        print("Cancelled extraction after 8 completed reads; subsequent reads=0, return=\(elapsed)")
        #endif
        var calls = 0
        do { _ = try CanonMXFSignalMetadata.read(file,shouldCancel:{calls += 1; return calls > 5}); fatalError("cancel ignored") }
        catch is CancellationError { checks += 1 }
        let sparse = try FileHandle(forWritingTo:file)
        try sparse.truncate(atOffset: 4<<30); try sparse.close()
        let r = try CanonMXFSignalMetadata.read(file)
        precondition(r.bytesRead < 8192 && r.descriptors.count == 1); checks += 1
        print("Canon MXF synthetic checks passed: \(checks); sparse 4 GiB reads=\(r.bytesRead)")
    }

}
