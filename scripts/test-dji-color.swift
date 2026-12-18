import Foundation

@main struct DJITests {
    static func be(_ n: UInt64, _ width: Int = 4) -> Data {
        Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) })
    }
    static func box(_ name: String, _ payload: Data) -> Data { be(UInt64(payload.count + 8)) + Data(name.utf8) + payload }
    static func vi(_ n: UInt64) -> Data {
        var v = n, out = Data()
        repeat { let b = UInt8(v & 127); v >>= 7; out.append(b | (v == 0 ? 0 : 128)) } while v != 0
        return out
    }
    static func pb(_ tag: Int, _ value: Data) -> Data { vi(UInt64(tag * 8 + 2)) + vi(UInt64(value.count)) + value }
    static func scalar(_ tag: Int, _ value: UInt64) -> Data { vi(UInt64(tag * 8)) + vi(value) }
    static let oq = "dvtm_oq101.proto"
    static let wa = "dvtm_eagle4_wa530.proto"
    static let p4p = "dvtm_osmo_pocket_4.proto"
    static let mini5 = "dvtm_Mini5Pro.proto"
    static func header(_ schema: String) -> Data {
        pb(1, pb(1, pb(1, Data(schema.utf8)) + pb(2, Data("02.01.16".utf8))))
    }
    static func stream(_ mode: Data?, schema: String = oq, streamType: UInt64 = 0) -> Data {
        let color: Data
        switch (mode, schema) {
        case (let mode?, wa): color = pb(2, pb(4, mode))
        case (let mode?, p4p), (let mode?, mini5): color = pb(2, pb(3, mode))
        case (let mode?, _): color = pb(4, mode)
        case (nil, _): color = Data()
        }
        return pb(2, pb(1, scalar(2, streamType)) + color)
    }
    static func sample(_ raw: UInt64, schema: String = oq) -> Data { header(schema) + stream(scalar(1, raw), schema: schema) }
    struct FixtureTrack {
        var samples: [Data]
        var type = "djmd"
        var offsetAdjustment: UInt64 = 0
        var declaredCount: Int? = nil
        var co64 = false
        var fixed = false
        var chunks = false
        var badMapping = false
        var external = false
        var secondType: String?
        var selected: UInt64 = 1
        var switchDescription = false
    }
    static func movie(_ tracks: [FixtureTrack], fragmented: Bool = false, badSize: Bool = false) -> Data {
        let payload = tracks.flatMap(\.samples).reduce(into: Data()) { $0.append($1) }
        func moov(_ start: UInt64) -> Data {
            var cursor = start, content = Data()
            for t in tracks {
                let entry = Data(repeating: 0, count: 6) + be(1, 2) + be(0)
                let extra = t.secondType.map { box($0, entry) } ?? Data()
                let stsd = box("stsd", be(0) + be(extra.isEmpty ? 1 : 2) + box(t.type, entry) + extra)
                let count = t.declaredCount ?? t.samples.count
                let sz = box("stsz", be(0) + be(t.fixed ? UInt64(t.samples[0].count) : 0) + be(UInt64(count)) +
                    (t.fixed ? Data() : t.samples.reduce(into: Data()) { $0.append(be(UInt64($1.count))) }))
                var positions = [cursor + t.offsetAdjustment]
                if t.chunks { for s in t.samples.dropLast() { positions.append(positions.last! + UInt64(s.count)) } }
                let co = box(t.co64 ? "co64" : "stco", be(0) + be(UInt64(positions.count)) + positions.map { be($0, t.co64 ? 8 : 4) }.reduce(Data(), +))
                let firstRun = be(t.badMapping ? 0 : 1) + be(t.chunks ? 1 : UInt64(t.samples.count)) + be(t.selected)
                let secondRun = t.switchDescription ? be(2) + be(1) + be(2) : Data()
                let sc = box("stsc", be(0) + be(t.switchDescription ? 2 : 1) + firstRun + secondRun)
                let refs = box("dinf", box("dref", be(0) + be(1) + box("url ", be(t.external ? 0 : 1))))
                let minf = box("minf", refs + box("stbl", stsd + sz + sc + co))
                let handler = box("hdlr", be(0) + be(0) + Data("meta".utf8))
                content += box("trak", box("mdia", handler + minf))
                cursor += UInt64(t.samples.reduce(0) { $0 + $1.count })
            }
            return box("moov", content + (fragmented ? box("mvex", Data()) : Data()))
        }
        let m = moov(0)
        return moov(UInt64(m.count + 8)) + box("mdat", payload) + (badSize ? Data([0,0,0]) : Data())
    }
    static func main() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        var checks = 0
        func check(_ value: Bool, _ name: String) { precondition(value, name); checks += 1 }
        func read(_ bytes: Data, limits: DJIColorMetadata.Limits = .init()) throws -> DJIColorMetadata.Result {
            try bytes.write(to: url)
            return try DJIColorMetadata.read(url, limits: limits)
        }
        func one(_ bytes: Data, limits: DJIColorMetadata.Limits = .init()) throws -> DJIColorMetadata.Result {
            try read(movie([.init(samples: [bytes])]), limits: limits)
        }
        for schema in [oq, wa] {
            for (code, name) in [(UInt64(0), "Default"), (1, "D-Cinelike"), (2, "D-Log"), (9, "HLG"), (19, "D-Log M"), (22, "D-Log 2")] {
                let r = try one(sample(code, schema: schema))
                check(r.consensusMode == name && r.tracks[0].observations[0].raw == code, "schema/enum \(schema) \(code)")
            }
        }
        check(try one(header(oq) + stream(Data())).consensusMode == "Default", "explicit proto3 default")
        check(try one(header(oq) + stream(nil)).consensusMode == nil, "absent is not default")
        check(try one(sample(999)).tracks[0].observations[0].mode == nil, "unknown preserved")
        check(try one(sample(19, schema: "dvtm_future.proto")).consensusMode == nil, "unknown schema")
        check(try one(sample(19, schema: "dvtm_Mavic4.proto")).tracks[0].observations.isEmpty, "no cross-schema guess")
        check(try one(header(wa) + stream(scalar(1, 19))).consensusMode == nil, "wa direct field4 is not color")
        check(try one(header(oq) + stream(scalar(1, 19), streamType: 1)).consensusMode == nil, "audio is not video")
        check(try one(stream(scalar(1, 19))).consensusMode == nil, "no header")
        check(try one(header(oq) + header(wa) + stream(scalar(1, 19))).consensusMode == nil, "conflicting headers")
        let same = try one(header(oq) + stream(scalar(1, 19) + scalar(1, 19)))
        check(same.consensusMode == "D-Log M" && same.tracks[0].observations.count == 2, "duplicates retained")
        let conflict = try one(header(oq) + stream(scalar(1, 19) + scalar(1, 0)))
        check(conflict.conflicting && conflict.consensusMode == nil, "conflicting duplicates")
        let later = try read(movie([.init(samples: [sample(19), pb(3, Data())])]))
        check(later.consensusMode == "D-Log M" && later.tracks[0].samplesRead == 2, "stream declaration persists; no repeat default")
        let lateHeader = try read(movie([.init(samples: [pb(3, Data()), sample(19)])]))
        check(lateHeader.consensusMode == nil && lateHeader.tracks[0].observations.count == 1, "missing initial declaration")
        let temporal = try read(movie([.init(samples: [sample(19), stream(scalar(1, 2))])]))
        check(temporal.conflicting && temporal.consensusMode == nil, "temporal conflict")
        let afterError = try read(movie([.init(samples: [sample(19), Data([0x80])])]))
        check(afterError.tracks[0].observations.count == 1 && !afterError.tracks[0].scanComplete && afterError.consensusMode == nil, "later error retains observation")
        let tail = try one(sample(19) + Data([0x80]))
        check(tail.tracks[0].observations.count == 1 && tail.consensusMode == nil, "same-sample malformed tail")
        let nestedTail = try one(header(oq) + stream(scalar(1, 19) + Data([0x80])))
        check(nestedTail.tracks[0].observations.count == 1 && nestedTail.consensusMode == nil, "nested malformed tail")
        let invalidCases: [Data] = [
            Data([0]), Data([0x0b]), Data([0x0f]), Data([0x80]),
            Data(repeating: 0xff, count: 10),
            Data([0x08]) + Data(repeating: 0xff, count: 9) + Data([2]),
            Data([0x0a, 0x7f, 0]), Data([0x09, 0]), Data([0x0d, 0])
        ]
        for invalid in invalidCases {
            check(try one(invalid).tracks[0].failure != nil, "invalid wire/varint/length")
        }
        check(try one(header(oq) + stream(pb(1, Data([19])))).consensusMode == nil, "wrong enum wire")
        let unknownFields = try one(sample(19) + scalar(99, UInt64.max) + pb(100, Data(repeating: 0xff, count: 100)))
        check(unknownFields.consensusMode == "D-Log M", "unknown opaque fields skipped")
        var deep = Data([0xff])
        for _ in 0..<1000 { deep = pb(100, deep) }
        check(try one(sample(19) + deep).consensusMode == "D-Log M", "opaque nested payload never recursed")
        for fixture in [FixtureTrack(samples: [sample(19)], co64: true),
                        FixtureTrack(samples: [sample(19), sample(19)], fixed: true),
                        FixtureTrack(samples: [sample(19), sample(19)], chunks: true)] {
            check(try read(movie([fixture])).consensusMode == "D-Log M", "sample table variant")
        }
        let multi = try read(movie([.init(samples: [sample(19)]), .init(samples: [sample(2)])]))
        check(multi.conflicting && multi.tracks.count == 2 && multi.consensusMode == nil, "multiple tracks")
        let multiError = try read(movie([.init(samples: [sample(19)]), .init(samples: [Data([0x80])])]))
        check(multiError.tracks[0].observations.count == 1 && multiError.consensusMode == nil, "second track error")
        for index in [UInt64(1), 2] {
            let selected = try read(movie([.init(samples: [sample(19)], type: index == 1 ? "djmd" : "dbgi",
                                                  secondType: index == 1 ? "dbgi" : "djmd", selected: index)]))
            check(selected.tracks.first?.kind == "djmd" && selected.colorConsensusMode == "D-Log M",
                  "Unused dbgi hid djmd: \(selected.tracks.first?.kind ?? "missing")")
        }
        let opaque = try read(movie([.init(samples: [Data([255])], secondType: "dbgi", selected: 2)]))
        check(opaque.tracks.first?.kind == "dbgi" && opaque.tracks.first?.samplesRead == 0, "Only dbgi selected")
        for track in [FixtureTrack(samples: [sample(19), Data([255])], chunks: true, secondType: "dbgi", switchDescription: true),
                      FixtureTrack(samples: [sample(19)], secondType: "dbgi", selected: 3)] {
            let unresolved = try read(movie([.init(samples: [sample(2)]), track]))
            check(unresolved.tracks.last?.scanComplete == false && unresolved.colorConsensusMode == nil,
                  "Mixed or invalid stsc blocks consensus")
        }
        for count in [32768, 32769] {
            let opaqueTrack = FixtureTrack(samples: Array(repeating: Data([255]), count: count), type: "dbgi", chunks: true)
            let colorTrack = FixtureTrack(samples: [sample(19)])
            for order in [[opaqueTrack, colorTrack], [colorTrack, opaqueTrack]] {
                let parsed = try read(movie(order))
                check(parsed.colorConsensusMode == "D-Log M" && parsed.tracks.first { $0.kind == "dbgi" }?.samplesRead == 0,
                      "Variable debug sizes are independent of color sample budget")
            }
        }
        let invalidDebug = try read(movie([.init(samples: [sample(19)]), .init(samples: [Data([255])], type: "dbgi", offsetAdjustment: 1)]))
        check(invalidDebug.colorConsensusMode == nil && invalidDebug.tracks.last?.kind == "unresolved", "Invalid debug extent")
        let debug = try read(movie([.init(samples: [sample(19)]), .init(samples: [Data([0xff])], type: "dbgi")]))
        check(debug.tracks[1].samplesRead == 0 && debug.consensusMode == nil, "dbgi is opaque and blocks whole-file consensus")
        check(try read(movie([.init(samples: [sample(19)], type: "abcd")])).tracks.isEmpty, "non-DJI metadata")
        check(try read(movie([.init(samples: [sample(19)])], fragmented: true)).consensusMode == nil, "fragments")
        for t in [FixtureTrack(samples: [sample(19)], offsetAdjustment: 1),
                  FixtureTrack(samples: [sample(19)], declaredCount: 2),
                  FixtureTrack(samples: [sample(19)], badMapping: true),
                  FixtureTrack(samples: [sample(19)], external: true)] {
            check(try read(movie([t])).tracks[0].failure != nil, "invalid tables/external reference")
        }
        var limited = DJIColorMetadata.Limits(); limited.bytes = 10
        check(try one(sample(19), limits: limited).failure != nil, "read budget")
        limited = .init(); limited.samples = 1
        check(try read(movie([.init(samples: [sample(19), sample(19)])]), limits: limited).tracks[0].failure != nil, "sample budget")
        limited = .init(); limited.sampleBytes = 4
        check(try one(sample(19), limits: limited).tracks[0].failure != nil, "sample bytes limit")
        limited = .init(); limited.protobufFields = 1
        check(try one(sample(19), limits: limited).consensusMode == nil, "field budget")
        let baseline = try one(sample(19))
        limited = .init(); limited.bytes = baseline.bytesRead + 12
        let budgetAfter = try read(movie([.init(samples: [sample(19), sample(2)])]), limits: limited)
        check(budgetAfter.tracks[0].observations.count == 1 && budgetAfter.consensusMode == nil && budgetAfter.colorConsensusMode == nil, "budget after validated observation")
        let valid = movie([.init(samples: [sample(19)])])
        for n in [0, 4, valid.count - 1] { check(try read(Data(valid.prefix(n))).consensusMode == nil, "truncated file") }
        check(try read(valid + Data([0,0,0])).failure != nil, "trailing box truncation")
        try valid.write(to: url)
        for threshold in [0, 30] {
            var calls = 0
            do {
                _ = try DJIColorMetadata.read(url, shouldCancel: { calls += 1; return calls > threshold })
                preconditionFailure("cancellation lost")
            } catch is CancellationError { checks += 1 }
        }
        var cancellationCalls = 0
        _ = try DJIColorMetadata.read(url, shouldCancel: { cancellationCalls += 1; return false })
        var finalCalls = 0
        do {
            _ = try DJIColorMetadata.read(url, shouldCancel: { finalCalls += 1; return finalCalls == cancellationCalls })
            preconditionFailure("final cancellation returned stale result")
        } catch is CancellationError { checks += 1 }
        let unknownTrack = try read(movie([.init(samples: [sample(19)]), .init(samples: [sample(19, schema: "dvtm_future.proto")])]))
        check(unknownTrack.consensusMode == nil && unknownTrack.tracks[0].observations.count == 1, "unknown source cannot establish consensus")
        do { _ = try DJIColorMetadata.read(url.deletingLastPathComponent()); preconditionFailure("directory accepted") }
        catch { checks += 1 }
        // 8 GiB sparse mdat after the real metadata sample. Only headers and
        // djmd bytes may be read, regardless of the opaque essence size.
        try valid.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: be(1) + Data("mdat".utf8) + be(8 * 1024 * 1024 * 1024, 8))
        try handle.truncate(atOffset: UInt64(valid.count) + 8 * 1024 * 1024 * 1024)
        try handle.close()
        let sparse = try DJIColorMetadata.read(url)
        check(sparse.consensusMode == "D-Log M" && sparse.bytesRead == baseline.bytesRead + 16, "sparse essence skipped")
        func global(_ values: [String], fullBox: Bool = false, udta: Bool = false, key: String = "com.dji.camera.ColorGammaSxS") -> Data {
            let keys = box("keys", be(0) + be(1) + box("mdta", Data(key.utf8)))
            let items = values.map { value in
                be(UInt64(16 + value.utf8.count + 8)) + be(1) + box("data", be(1) + be(0) + Data(value.utf8))
            }.reduce(Data(), +)
            let meta = box("meta", (fullBox ? be(0) : Data()) + box("hdlr", be(0) + be(0) + Data("mdta".utf8)) + keys + box("ilst", items))
            return box("moov", udta ? box("udta", meta) : meta)
        }
        for (raw, mode) in [("D-Log", "D-Log"), ("D-Log2", "D-Log 2"), ("Rec.709", "BT.709"), ("Rec.2100 HLG", "HLG")] {
            for flags in [false, true] {
                let r = try read(global([raw], fullBox: flags, udta: flags))
                check(r.consensusMode == mode && r.globals.first?.raw == raw, "QuickTime exact value/layout")
            }
        }
        check(try read(global(["D-Log", "D-Log"])).globals.count == 2, "global duplicates retained")
        check(try read(global(["D-Log", "D-Log2"])).conflicting, "global conflict")
        check(try read(global(["D-Log3"])).consensusMode == nil, "unknown global")
        check(try read(global(["D-Log"], key: "com.other.camera.ColorGammaSxS")).globals.isEmpty, "exact vendor key")
        func mixed(_ raw: String, code: UInt64) -> Data {
            let q = global([raw])
            let timed = movie([.init(samples: [sample(code)], offsetAdjustment: UInt64(q.count))])
            // Merge moov payloads; retain exactly the same additional prefix size
            // via a free box, so timed sample offsets remain correct.
            let size = Int(timed.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
            return box("moov", Data(q.dropFirst(8)) + Data(timed[8..<size]) + box("free", Data())) + timed.dropFirst(size)
        }
        check(try read(mixed("D-Log", code: 2)).consensusMode == "D-Log", "global protobuf agreement")
        let cross = try read(mixed("D-Log2", code: 19))
        check(cross.conflicting && cross.consensusMode == nil, "global protobuf disagreement")
        check(try read(Data(global(["D-Log"]).dropLast())).consensusMode == nil, "global truncation")
        for code in [UInt64(0), 2, 9, 19, 22] {
            check(try one(sample(code, schema: "dvtm_ac206.proto")).tracks[0].observations.first?.raw == code, "Action6 schema path")
        }
        check(try read(movie([.init(samples: [sample(19, schema: "dvtm_ac206.proto"), pb(3, Data())])])).consensusMode == "D-Log M", "Action6 initial stream plus frame")
        check(try read(movie([.init(samples: [sample(2, schema: p4p)])])).colorConsensusMode == "D-Log", "Pocket 4 Pro D-Log")
        check(try read(movie([.init(samples: [sample(22, schema: p4p)])])).colorConsensusMode == "D-Log 2", "Pocket 4 Pro D-Log 2")
        let p4pWithDbgi = try read(movie([.init(samples: [sample(22, schema: p4p)]), .init(samples: [Data([0xff])], type: "dbgi")]))
        check(p4pWithDbgi.consensusMode == nil && p4pWithDbgi.colorConsensusMode == "D-Log 2", "Pocket 4 Pro with dbgi keeps colorConsensusMode")
        let mini5WithDbgi = try read(movie([.init(samples: [sample(19, schema: mini5)]), .init(samples: [Data([0xff])], type: "dbgi")]))
        check(mini5WithDbgi.consensusMode == nil && mini5WithDbgi.colorConsensusMode == "D-Log M", "Mini 5 Pro D-Log M with dbgi keeps colorConsensusMode")
        // Streaming FrameMeta skip allows >4096 samples on supported schemas while keeping unsupported schemas bounded at 4096.
        let frameOnly = pb(3, Data(repeating: 0xab, count: 512))
        let longSupported = try read(movie([.init(samples: [sample(19, schema: oq)] + Array(repeating: frameOnly, count: 4100))]))
        check(longSupported.colorConsensusMode == "D-Log M" && longSupported.tracks[0].samplesRead == 4101 && longSupported.bytesRead < 200_000,
              "supported schema streams past 4096 samples without reading FrameMeta payloads")
        let longUnsupported = try read(movie([.init(samples: [sample(19, schema: "dvtm_wm169.proto")] + Array(repeating: frameOnly, count: 4100))]))
        check(longUnsupported.colorConsensusMode == nil && longUnsupported.tracks[0].failure == "budget",
              "unsupported schema stops at 4096 sample budget")
        // FH-10: compare each header with the initial schema, retaining the full history.
        let repeated = [sample(19)] + Array(repeating: header(oq), count: 7_999)
        let matching = try read(movie([.init(samples: repeated)]))
        let history = matching.tracks[0]
        check(history.scanComplete && history.supported && matching.colorConsensusMode == "D-Log M",
              "repeated headers preserve the initial declaration")
        check(history.headers.count == repeated.count && history.headers.allSatisfy {
            $0.schema == oq && $0.libraryVersion == "02.01.16"
        }, "all original headers retained")
        for position in [1, repeated.count - 1] {
            var changed = repeated
            changed[position] = header(wa)
            let result = try read(movie([.init(samples: changed)]))
            let track = result.tracks[0]
            check(!track.supported && !track.scanComplete && track.failure == "schema" &&
                  result.colorConsensusMode == nil, "early or final schema disagreement")
            check(track.headers.count == position + 1 && track.headers.last?.schema == wa &&
                  track.observations.map(\.raw) == [19], "retain conflicting header and prior observation")
        }

        // FH-11: the initial ClipMeta + StreamMeta costs 9 fields. Each subsequent
        // sample costs exactly 3, independent of the position of the opaque field.
        let frames = pb(3, Data()) + pb(3, Data())
        let unknown = scalar(8, 1)
        for tail in [frames + unknown, unknown + frames] {
            let inputs = [sample(19)] + Array(repeating: tail, count: 16_382)
            let result = try read(movie([.init(samples: inputs)]))
            let track = result.tracks[0]
            check(track.scanComplete && track.samplesRead == inputs.count && track.failure == nil &&
                  result.colorConsensusMode == "D-Log M" && track.observations.map(\.raw) == [19],
                  "production field budget is independent of fallback order")
            let small = movie([.init(samples: Array(inputs.prefix(101)))])
            var exact = DJIColorMetadata.Limits()
            exact.protobufFields = 9 + 100 * 3
            let fits = try read(small, limits: exact)
            check(fits.tracks[0].scanComplete && fits.colorConsensusMode == "D-Log M", "exact field limit")
            exact.protobufFields -= 1
            let over = try read(small, limits: exact)
            let stopped = over.tracks[0]
            check(stopped.failure == "budget" && !stopped.scanComplete && stopped.samplesRead == 100 &&
                  over.colorConsensusMode == nil && stopped.observations.map(\.raw) == [19],
                  "repeated fallback cannot bypass the cumulative field limit")
        }
        let suffix = movie([.init(samples: [sample(19), frames + stream(scalar(1, 2))])])
        let laterMode = try read(suffix)
        let values = laterMode.tracks[0].observations
        check(laterMode.conflicting && laterMode.colorConsensusMode == nil && values.map(\.raw) == [19, 2] &&
              values.last?.offset == UInt64(suffix.count - 1), "fallback preserves absolute offsets and conflicts")
        // FH-12: the position of a large opaque FrameMeta must not affect either budget.
        let largePayload = Data(repeating: 0xab, count: 250_000)
        let bigFrame = pb(3, largePayload)
        let declaration = stream(scalar(1, 19))
        let initial = sample(19)
        var totals: [Int] = []
        for frameFirst in [true, false] {
            let pair = frameFirst ? bigFrame + declaration : declaration + bigFrame
            let bytes = movie([.init(samples: [initial] + Array(repeating: pair, count: 17))])
            var exact = DJIColorMetadata.Limits()
            exact.protobufFields = 9 + 17 * 6 // One frame envelope and five stream fields.
            let result = try read(bytes, limits: exact)
            let track = result.tracks[0]
            check(track.scanComplete && track.samplesRead == 18 && track.observations.count == 18 &&
                  result.colorConsensusMode == "D-Log M", "mixed sample coverage at exact field limit")
            totals.append(result.bytesRead)
            let firstCode = bytes.count - 17 * pair.count + (frameFirst ? bigFrame.count : 0) + declaration.count - 1
            let offsets = (0..<17).map { UInt64(firstCode + $0 * pair.count) }
            check(track.observations.dropFirst().map(\.offset) == offsets, "absolute offsets across skipped frames")
            exact.protobufFields -= 1
            let short = try read(bytes, limits: exact)
            check(short.tracks[0].failure == "budget" && short.colorConsensusMode == nil, "one field short")
        }
        check(totals[0] == totals[1] && totals[0] < 1024, "same bounded reads regardless of wire order")
        let heavyStream = stream(scalar(1, 19) + pb(90, largePayload))
        let heavy = try read(movie([.init(samples: [initial] + Array(repeating: heavyStream, count: 17))]))
        check(heavy.bytesRead >= 4_000_000 && heavy.bytesRead <= 4 * 1024 * 1024 &&
              heavy.tracks[0].failure == "budget" && heavy.tracks[0].samplesRead == 17 &&
              !heavy.tracks[0].scanComplete && heavy.colorConsensusMode == nil, "real 4 MiB stream read cap")
        let opaqueFields = scalar(300, UInt64.max) + pb(301, largePayload)
        let mixedTop = try one(declaration + opaqueFields + header(oq))
        check(mixedTop.colorConsensusMode == "D-Log M" && mixedTop.bytesRead < 1024,
              "multibyte unknown fields and stream before initial header")
        let lateConflict = declaration + bigFrame + header(wa)
        let rejected = try read(movie([.init(samples: [initial, lateConflict])]))
        check(rejected.tracks[0].failure == "schema" && rejected.tracks[0].observations.count == 1 &&
              rejected.colorConsensusMode == nil, "late header invalidates same-sample stream")
        let badFrame = declaration + Data([0x1a, 0x80, 0x02, 0])
        let broken = try read(movie([.init(samples: [initial, badFrame, initial])]))
        check(broken.tracks[0].failure == "structure" && broken.tracks[0].observations.count == 2 &&
              !broken.tracks[0].scanComplete && broken.colorConsensusMode == nil, "frame length crosses sample boundary")
        let syntheticChecks = checks
        // Optional public raw-stream prefix, not a complete MOV or a known-profile fixture.
        if let path = ProcessInfo.processInfo.environment["FH_DJI_ACTION6_INITIAL_ENVELOPE"] {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let r = try one(bytes)
            check(r.tracks[0].headers.first?.schema == "dvtm_ac206.proto", "public Action6 header")
            check(r.tracks[0].observations.first?.raw == 0 && r.tracks[0].observations.first?.defaulted == true, "public Action6 empty ColorMode")
        }
        print("PASS DJI: \(checks) checks (\(syntheticChecks) synthetic; optional external checks counted separately when enabled)")
        for path in CommandLine.arguments.dropFirst() {
            let source = URL(fileURLWithPath: path), start = Date()
            let result = try DJIColorMetadata.read(source)
            print("ORIGINAL \(source.lastPathComponent): bytes=\(result.bytesRead) ms=\(String(format: "%.3f", Date().timeIntervalSince(start)*1000)) consensus=\(result.consensusMode ?? "unknown") colorConsensus=\(result.colorConsensusMode ?? "unknown") error=\(result.failure ?? "none")")
            for t in result.tracks {
                print(" track=\(t.index) kind=\(t.kind) samples=\(t.samplesRead)/\(t.sampleCount) scanComplete=\(t.scanComplete) global=\(result.globals.map(\.raw)) streamSamples=\(t.streamSamples) headers=\(t.headers) values=\(t.observations.map(\.raw)) error=\(t.failure ?? "none")")
            }
        }
    }
}
