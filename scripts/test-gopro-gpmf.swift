import Foundation

@main struct GoProTests {
    static func be(_ n: Int, _ width: Int = 4) -> Data {
        Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: n >> ($0*8)) })
    }
    static func box(_ name: String, _ payload: Data, extended: Bool = false) -> Data {
        extended ? be(1)+Data(name.utf8)+be(payload.count+16,8)+payload : be(payload.count+8)+Data(name.utf8)+payload
    }
    static func record(_ key: String, _ value: Data, type: UInt8 = 99, width: Int = 1) -> Data {
        Data(key.utf8)+Data([type,UInt8(width)])+be(value.count/width,2)+value+Data(repeating:0xa5,count:(4-value.count%4)%4)
    }
    static func sample(_ raw: String) -> Data { record("DEVC",record("PTCL",Data(raw.utf8)),type:0) }
    static func movie(_ samples: [Data], type: String = "gpmd", extended: Bool = false,
                      co64: Bool = false, chunks: Bool = false, offsetAdjustment: Int = 0,
                      declaredCount: Int? = nil, fixed: Bool = false, extensions: Data = Data(), trackCopies: Int = 1) -> Data {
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
            let track = box("trak", box("mdia", box("minf", box("stbl", stsd + stsz + stsc + stco))))
            return box("moov", extensions + (0..<trackCopies).reduce(into: Data()) { data, _ in data += track }, extended: extended)
        }
        let header = moov(0)
        return moov(header.count + 8 + offsetAdjustment) + box("mdat", samples.reduce(Data(), +))
    }

    static func main() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        var checks = 0
        func read(_ bytes: Data) throws -> GoProGPMFColorMetadata.Result {
            try bytes.write(to: url); return try GoProGPMFColorMetadata.read(url)
        }
        func reject(_ bytes: Data) throws {
            try bytes.write(to: url)
            do {
                let result = try GoProGPMFColorMetadata.read(url)
                fatalError("accepted invalid input, fixture bytes=\(bytes.count), reads=\(result.bytesRead), globals=\(result.globals.count), samples=\(result.samplesRead), tracks=\(result.tracks.count), maxSample=\(result.maximumTimedSampleSize), timedFailure=\(String(describing: result.timedFailure))")
            } catch { checks += 1 }
        }
        for mode in ["LOG","GPLOG2","FLAT","NATURAL","GOPRO","VIBRANT","HDR","CINEMATIC","FUTURE"] {
            let result = try read(movie([sample(mode),sample(mode)], co64:true, chunks:true))
            precondition(result.samplesRead == 2 && result.tracks[0].complete && !result.tracks[0].conflicting)
            precondition(result.tracks[0].records.map(\.raw) == [mode,mode])
            precondition((result.tracks[0].records[0].documentedMode == nil) == (mode == "FUTURE"))
            checks += 1
        }
        let sizedNest = try read(movie([record("DEVC",record("PTCL",Data("LOG".utf8)),type:0,width:2)]))
        precondition(sizedNest.tracks[0].complete && sizedNest.tracks[0].records.map(\.raw) == ["LOG"])
        checks += 1
        func colorModel(_ global: String?, _ timed: String?, complete: Bool) -> VideoColorMetadata? {
            var observations: [VideoColorMetadata.Observation] = []
            var scopes = Set<VideoColorMetadata.Origin>()
            if let global {
                let field: VideoColorMetadata.Field = ["LOG", "GPLOG2"].contains(global) ? .gamma : .colorMode
                observations.append(.init(origin: .goProGlobal, field: field, raw: global)); scopes.insert(.goProGlobal)
            }
            if let timed {
                let origin = VideoColorMetadata.Origin.goProTimed(track: 0, complete: complete)
                let field: VideoColorMetadata.Field = ["LOG", "GPLOG2"].contains(timed) ? .gamma : .colorMode
                observations.append(.init(origin: origin, field: field, raw: timed))
                if complete { scopes.insert(origin) }
            }
            return VideoColorMetadata(observations: observations, summaryOrigins: scopes)
        }
        let flatPresentation = colorModel("FLAT", nil, complete: false)?.gammaPresentation
        precondition(flatPresentation?.labelKey == "hover.video.colorMode" && flatPresentation?.value == "Flat")
        let hdrModePresentation = colorModel("HDR", nil, complete: false)?.gammaPresentation
        precondition(hdrModePresentation?.labelKey == "hover.video.colorMode" && hdrModePresentation?.value == "HDR")
        if case nil = colorModel("GPLOG2", nil, complete: false)?.gamutPresentation {} else { fatalError("PTCL invented a gamut") }
        let logPresentation = colorModel("GPLOG2", "GPLOG2", complete: true)?.gammaPresentation
        precondition(logPresentation?.labelKey == "hover.video.goProGamma" && logPresentation?.value == "GP-Log2")
        if case nil = colorModel("LOG", "FLAT", complete: true)?.gammaPresentation {} else { fatalError("complete source conflict was displayed") }
        if case nil = colorModel("LOG", "FLAT", complete: false)?.gammaPresentation {} else { fatalError("observed conflict was displayed") }
        if case nil = colorModel(nil, "LOG", complete: false)?.gammaPresentation {} else { fatalError("incomplete timed mode was displayed") }
        precondition(colorModel(nil, "LOG", complete: true)?.gammaPresentation?.value == "GP-Log")
        checks += 8
        func global(_ value: Data) -> Data { box("udta", box("GPMF", value)) }
        let globalLog = global(sample("LOG"))
        let agreement = try read(movie([sample("LOG")], extensions: globalLog))
        precondition(agreement.consensusMode == "LOG")
        precondition(!agreement.conflicting && agreement.globals[0].complete && agreement.timedFailure == nil)
        let disagreement = try read(movie([sample("FLAT")], extensions: globalLog))
        precondition(disagreement.conflicting && disagreement.globals[0].items[0].text == "LOG")
        let nulBytes = Data([71,80,76,79,71,50,0,0,67,0])
        let tail = record("FUTR",Data([1,2,3]),type:90) + record("TYPE",Data("Lff".utf8)) +
                   record("CMPL",Data(repeating: 42,count:24),type:63)
        let globalNul = global(record("DEVC",record("PTCL",nulBytes)+tail,type:0)+Data(repeating:0,count:32))
        let parsedNul = try read(movie([sample("LOG")],extensions:globalNul))
        precondition(parsedNul.globals[0].items[0].bytes == nulBytes)
        precondition(parsedNul.globals[0].items[0].text == "GPLOG2")
        precondition(parsedNul.globals[0].items[0].normalized == "GPLOG2")
        let afterLargeOpaque = record("DEVC", record("JUNK",Data(repeating:0x4a,count:65512)),type:0)
            + record("DEVC", record("PTCL",Data("GPLOG2".utf8)),type:0)
        let largeTimed = try read(movie([afterLargeOpaque], extensions: global(record("DEVC",record("PTCL",Data("GPLOG2".utf8)),type:0))))
        precondition(largeTimed.timedFailure == nil && largeTimed.samplesRead == 1)
        precondition(largeTimed.maximumTimedSampleSize > 65536 && largeTimed.timedSamplesAbove64KiB == 1)
        precondition(largeTimed.tracks[0].complete && largeTimed.tracks[0].records.map(\.raw) == ["GPLOG2"])
        precondition(largeTimed.bytesRead < largeTimed.maximumTimedSampleSize)
        let missingGlobal = try read(movie([sample("LOG")],extensions:global(record("DEVC",record("JUNK",Data([1])),type:0))))
        precondition(missingGlobal.globals[0].complete && missingGlobal.globals[0].items.isEmpty)
        let unknownGlobal = try read(movie([sample("LOG")],extensions:global(sample("FUTURE"))))
        precondition(unknownGlobal.globals[0].items[0].normalized == nil)
        let repeated = try read(movie([sample("LOG")],extensions:globalLog+global(sample("FLAT"))))
        precondition(repeated.globals.count == 2 && repeated.conflicting)
        try reject(movie([sample("LOG")],extensions:global(Data(sample("LOG").dropLast()))))
        try reject(movie([sample("LOG")],extensions:global(Data(repeating:0,count:262145))))
        let incompleteLargeTimed = record("DEVC",record("JUNK",Data(repeating:0,count:60000)),type:0)
            + record("DEVC",record("JUNK",Data(repeating:0,count:50000)),type:0)
        let partial = try read(movie([incompleteLargeTimed],extensions:globalLog))
        precondition(partial.consensusMode == "LOG")
        precondition(partial.globals[0].complete && partial.timedFailure == nil && partial.tracks[0].scanComplete && !partial.tracks[0].complete)
        let paddedSample = record("DEVC",Data(repeating:0,count:65520),type:0)
        try reject(movie(Array(repeating:paddedSample,count:80))) // 4 MiB header/tail read budget
        let oversizedSample = (0..<18).reduce(into:Data()) { data,_ in
            data += record("DEVC",record("JUNK",Data(repeating:1,count:60000)),type:0)
        }
        try reject(movie([oversizedSample]))
        let preservedGlobal = try read(movie([oversizedSample], extensions: globalLog))
        precondition(preservedGlobal.globals[0].complete && preservedGlobal.timedFailure != nil)
        precondition(preservedGlobal.tracks.allSatisfy { !$0.scanComplete } && preservedGlobal.consensusMode == nil)
        try movie([sample("LOG")],extensions:globalLog).write(to:url)
        var calls = 0
        do { _ = try GoProGPMFColorMetadata.read(url, shouldCancel:{ calls += 1; return calls > 8 }); fatalError("cancel ignored") }
        catch is CancellationError { checks += 1 }
        checks += 10
        let missing = record("DEVC",record("DVNM",Data("Camera".utf8)),type:0)
        let incomplete = try read(movie([sample("LOG"),missing]))
        precondition(!incomplete.tracks[0].complete)
        let absent = try read(movie([missing]))
        precondition(absent.tracks[0].records.isEmpty)
        let different = try read(movie([sample("LOG"),sample("FLAT")]))
        precondition(different.tracks[0].conflicting)
        let other = try read(movie([sample("LOG")],type:"cndm"))
        precondition(other.tracks.isEmpty)
        let multi = try read(movie([sample("LOG")], trackCopies:2))
        precondition(multi.tracks.count == 2 && multi.tracks.allSatisfy { $0.complete })
        let duplicated = try read(movie([record("DEVC",record("PTCL",Data("LOG".utf8))+record("PTCL",Data("FLAT".utf8)),type:0)]))
        precondition(duplicated.tracks[0].conflicting)
        // Opaque timed payloads are skipped in place rather than materialized.
        let largeOpaque = record("DEVC",record("JUNK",Data(repeating:0,count:60000)),type:0)
        let skipped = try read(movie(Array(repeating: largeOpaque, count:80)))
        precondition(skipped.samplesRead == 80 && skipped.bytesRead < 80 * largeOpaque.count / 10)
        precondition(!skipped.tracks[0].complete)
        let extended = try read(movie([sample("LOG")], extensions: box("mvex",Data())))
        precondition(!extended.tracks[0].complete)
        let fragment = try read(movie([sample("LOG")])+box("moof",box("traf",Data())))
        precondition(!fragment.tracks[0].complete)
        for bad in [Data(sample("LOG").dropLast()), record("PTCL",Data("LOG".utf8)),
                    record("DEVC",record("PTCL",Data([1,2,3]),type:66),type:0)] {
            try reject(movie([bad]))
        }
        let invalidNested = Data("DEVC".utf8) + Data([0,0]) + be(0,2)
        try reject(movie([invalidNested]))
        let noPadding = record("PTCL",Data("LOG".utf8)).dropLast()
        try reject(movie([record("DEVC",Data(noPadding),type:0)]))
        var deep = sample("LOG")
        for _ in 0..<18 { deep = record("STRM",deep,type:0) }
        try reject(movie([deep]))
        try reject(Data(movie([sample("LOG")]).dropLast()))
        try reject(movie([sample("LOG")],offsetAdjustment:100))
        try reject(movie(Array(repeating:sample("LOG"),count:4097)))
        let malformed = Data("PTCL".utf8)+Data([99,255,255,255])
        try reject(movie([record("DEVC",malformed,type:0)]))
        try movie([sample("LOG")]).write(to:url)
        do { _ = try GoProGPMFColorMetadata.read(url,shouldCancel:{true}); fatalError("cancel ignored") }
        catch is CancellationError { checks += 1 }
        let h = try FileHandle(forWritingTo:url); try h.truncate(atOffset:4<<30); try h.close()
        let sparse = try GoProGPMFColorMetadata.read(url)
        precondition(sparse.bytesRead < 4096)
        checks += 5
        print("GoPro synthetic checks passed:",checks,"sparse bytes:",sparse.bytesRead)
        // Audit regressions: preserve validated observations across all failure boundaries.
        let invalidRecord = Data("BAD!".utf8) + Data([99, 255, 255, 255])
        let flatThenBad = record("DEVC", record("PTCL", Data("FLAT".utf8)) + invalidRecord, type: 0)
        let badSample = record("DEVC", invalidRecord, type: 0)
        let failureFixtures = [
            movie([sample("FLAT"), badSample], extensions: globalLog),
            movie([flatThenBad], extensions: globalLog),
            movie([sample("FLAT")] + Array(repeating: paddedSample, count: 80), extensions: globalLog),
            movie([sample("FLAT")], extensions: globalLog, trackCopies: 2) + Data(),
            movie([record("DEVC", record("STRM", record("PTCL", Data("FLAT".utf8)) + invalidRecord, type: 0), type: 0)], extensions: globalLog)
        ]
        for (caseIndex, fixture) in failureFixtures.enumerated() {
            if caseIndex == 3 { continue } // Dedicated second-track fixture below.
            let result = try read(fixture)
            precondition(result.timedFailure != nil && result.conflicting && result.consensusMode == nil)
            precondition(result.tracks.flatMap(\.records).contains { $0.raw == "FLAT" && $0.bytes == Data("FLAT".utf8) })
            let app = await MediaExtractor.extractVideoMetadata(from: url)
            precondition(app?.goProGPMF?.conflicting == true)
            precondition(app?.colorMetadata?.gammaPresentation?.value != "GP-Log")
            checks += 1
        }
        // Second track shares sample tables; corrupt its first stco offset only.
        var secondTrackBad = movie([sample("FLAT")], extensions: globalLog, trackCopies: 2)
        let stcoPositions = secondTrackBad.indices.filter { i in
            i + 4 <= secondTrackBad.count && secondTrackBad[i..<i+4] == Data("stco".utf8)
        }
        let secondOffset = stcoPositions[1] + 12
        secondTrackBad.replaceSubrange(secondOffset..<secondOffset+4, with: be(0))
        let secondFailed = try read(secondTrackBad)
        precondition(secondFailed.tracks.count == 2 && secondFailed.tracks[0].records.first?.raw == "FLAT")
        precondition(secondFailed.timedFailure != nil && secondFailed.conflicting)
        checks += 1
        let noGlobalAll = try read(movie([sample("LOG"), sample("LOG")]))
        precondition(noGlobalAll.consensusMode == "LOG")
        let noGlobalPartial = try read(movie([sample("LOG"), missing]))
        precondition(noGlobalPartial.consensusMode == nil && noGlobalPartial.tracks[0].scanComplete)
        let noGlobalConflict = try read(movie([sample("LOG"), sample("FLAT")]))
        precondition(noGlobalConflict.consensusMode == nil)
        let noGlobalFailed = try read(movie([sample("LOG"), badSample]))
        precondition(noGlobalFailed.consensusMode == nil && noGlobalFailed.tracks[0].records.count == 1)
        let agreeResult = try read(movie([sample("LOG")], extensions: globalLog)); precondition(agreeResult.consensusMode == "LOG")
        let absentResult = try read(movie([missing], extensions: globalLog)); precondition(absentResult.consensusMode == "LOG")
        let unknownResult = try read(movie([sample("LOG")], extensions: global(sample("FUTURE")))); precondition(unknownResult.consensusMode == nil)
        checks += 7
        var tooDeep = sample("FLAT")
        for _ in 0..<18 { tooDeep = record("STRM", tooDeep, type: 0) }
        let nestingFailure = try read(movie([sample("FLAT"), tooDeep], extensions: globalLog))
        precondition(nestingFailure.conflicting && nestingFailure.timedFailure != nil)
        let manyRecords = (0..<8200).reduce(into: Data()) { data, _ in data += record("JUNK", Data([1])) }
        // Distinct DEVC blocks keep each nested payload representable in its header.
        let recordLimitSample = sample("FLAT") + manyRecords
        let recordFailure = try read(movie([recordLimitSample], extensions: globalLog))
        precondition(recordFailure.conflicting && recordFailure.timedFailure != nil)
        let mixedTracks = try read(movie([sample("LOG"), missing], trackCopies: 2))
        precondition(mixedTracks.consensusMode == nil && mixedTracks.tracks.count == 2)
        let appMixed = await MediaExtractor.extractVideoMetadata(from: url)
        precondition(appMixed?.colorMetadata?.gammaPresentation?.value != "GP-Log")
        let nestedConflict = try read(movie([record("DEVC", record("STRM", record("PTCL", Data("FLAT".utf8)) + invalidRecord, type: 0), type: 0)], extensions: globalLog))
        precondition(nestedConflict.tracks[0].records[0].offset > 0 && nestedConflict.conflicting)
        precondition(!nestedConflict.tracks[0].records[0].sampleComplete)
        // A malformed global aborts the read; no prefix is published as a validated global.
        try reject(movie([sample("LOG")], extensions: global(sample("LOG") + invalidRecord)))
        try movie([sample("FLAT"), badSample], extensions: globalLog).write(to: url)
        var cancelCalls = 0
        do {
            _ = try GoProGPMFColorMetadata.read(url, shouldCancel: { cancelCalls += 1; return cancelCalls > 35 })
            fatalError("cancelled parsing returned observations")
        } catch is CancellationError { }
        checks += 6
        print("GoPro audit regressions passed; total checks:", checks)
        for path in CommandLine.arguments.dropFirst() {
            let start = ContinuousClock.now
            let result: GoProGPMFColorMetadata.Result
            do { result = try GoProGPMFColorMetadata.read(URL(fileURLWithPath:path)) }
            catch { fatalError("could not parse supplied original \(URL(fileURLWithPath:path).lastPathComponent): \(error)") }
            print(URL(fileURLWithPath:path).lastPathComponent,"samples",result.samplesRead,"bytes",result.bytesRead,"time",start.duration(to:.now))
            print("timedFailure",result.timedFailure as Any,"max sample",result.maximumTimedSampleSize,"over 64 KiB",result.timedSamplesAbove64KiB,"whole-file consensus",result.consensusMode as Any)
            print("firmware",result.firmware.map(\.text),"cross-source conflict",result.conflicting)
            for global in result.globals { print("global payload",String(global.offset,radix:16),"size",global.size,"complete",global.complete)
                for item in global.items { print(item.key,"raw",item.bytes.map { String(format:"%02x",$0) }.joined(),"text",item.text,"normalized",item.normalized as Any) }
            }
            for track in result.tracks { print("track",track.index,"scanComplete",track.scanComplete,"PTCL complete",track.complete,"conflict",track.conflicting,"PTCL",Set(track.records.map(\.raw)).sorted()) }
            precondition(!result.globals.isEmpty || !result.tracks.isEmpty)
            let app = await MediaExtractor.extractVideoMetadata(from: URL(fileURLWithPath:path))
            precondition(app?.goProGPMF != nil)
            print("MediaExtractor hover field",app?.colorMetadata?.gammaPresentation as Any,
                  "signal primaries",app?.colorMetadata?.gamutPresentation as Any,
                  "RAW source complete",app?.goProGPMF?.tracks.allSatisfy(\.scanComplete) as Any)
        }
    }
}
