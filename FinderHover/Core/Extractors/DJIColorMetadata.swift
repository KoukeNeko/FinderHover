import Foundation

/// Standalone diagnostic reader. No application integration or signal/gamut inference.
/// Wire layout references (not copied implementation): telemetry-parser, commit
/// 7ab3b3d81b0def1ad849d3870470e2cb5bf89321, src/dji/*.proto (MIT/Apache-2.0).
/// Only exact published schema names select a ColorMode path. dbgi is not djmd.
nonisolated enum DJIColorMetadata {
    struct Observation: Sendable {
        let schema: String
        let track: Int
        let sample: Int
        let streamID: UInt64
        let offset: UInt64
        let path: [Int]
        let raw: UInt64
        /// Empty means the explicit ColorMode message used the proto3 default.
        let encodedValue: Data
        let defaulted: Bool
        var mode: String? {
            switch raw {
            case 0: return "Default"
            case 1: return "D-Cinelike"
            case 2: return "D-Log"
            case 9: return "HLG"
            case 19: return "D-Log M"
            case 22: return "D-Log 2"
            default: return nil
            }
        }
        var isLog: Bool { [2, 19, 22].contains(raw) }
    }
    struct Header: Sendable, Equatable {
        let schema: String
        let libraryVersion: String?
        let productVersion: String?
        let model: String?
        let firmware: String?
    }
    struct Track: Sendable {
        let index: Int
        var kind: String = "unresolved"
        var headers: [Header] = []
        var observations: [Observation] = []
        var samplesRead = 0
        var sampleCount = 0
        /// Coverage of the supported protobuf envelopes, not of opaque fields.
        var scanComplete = false
        var declarationAtStart = false
        var streamSamples: [Int] = []
        var failure: String?
        var supported: Bool {
            !headers.isEmpty && headers.allSatisfy { colorPath($0.schema) != nil }
                && Set(headers.map(\.schema)).count == 1
        }
    }
    struct Global: Sendable {
        let key: String
        let raw: String
        let offset: UInt64
        var mode: String? {
            ["D-Log": "D-Log", "D-Log2": "D-Log 2", "Rec.709": "BT.709", "Rec.2100 HLG": "HLG"][raw]
        }
    }
    struct Result: Sendable {
        let globals: [Global]
        let tracks: [Track]
        let bytesRead: Int
        let fragmented: Bool
        let failure: String?
        /// Conservative whole-result consensus. Unsupported/debug/fragmented or
        /// incomplete sources prevent it; validated observations still survive.
        var consensusMode: String? {
            guard failure == nil else { return nil }
            if tracks.isEmpty {
                guard !fragmented, !globals.isEmpty, globals.allSatisfy({ $0.mode != nil }), Set(globals.map(\.raw)).count == 1 else { return nil }
                return globals.first?.mode
            }
            guard
                  tracks.allSatisfy({ $0.scanComplete && $0.supported && $0.declarationAtStart && !$0.observations.isEmpty }) else { return nil }
            let values = tracks.flatMap(\.observations)
            guard values.allSatisfy({ $0.mode != nil }), Set(values.map(\.raw)).count == 1 else { return nil }
            let modes = values.compactMap(\.mode) + globals.compactMap(\.mode)
            guard globals.allSatisfy({ $0.mode != nil }), Set(modes).count == 1 else { return nil }
            return modes.first
        }
        var conflicting: Bool {
            Set(tracks.flatMap(\.observations).compactMap(\.mode) + globals.compactMap(\.mode)).count > 1
                || Set(tracks.flatMap(\.observations).map(\.raw)).count > 1 || Set(globals.map(\.raw)).count > 1
        }
        /// Consensus across global QuickTime keys and supported `djmd` tracks,
        /// ignoring opaque `dbgi` debug tracks that do not carry color metadata.
        var colorConsensusMode: String? {
            guard failure == nil else { return nil }
            let djmdTracks = tracks.filter { $0.kind != "dbgi" }
            if djmdTracks.isEmpty {
                guard !fragmented, !globals.isEmpty, globals.allSatisfy({ $0.mode != nil }), Set(globals.map(\.raw)).count == 1 else { return nil }
                return globals.first?.mode
            }
            guard djmdTracks.allSatisfy({ $0.scanComplete && $0.supported && $0.declarationAtStart && !$0.observations.isEmpty }) else {
                return nil
            }
            let values = djmdTracks.flatMap(\.observations)
            guard values.allSatisfy({ $0.mode != nil }), Set(values.map(\.raw)).count == 1 else { return nil }
            let modes = values.compactMap(\.mode) + globals.compactMap(\.mode)
            guard globals.allSatisfy({ $0.mode != nil }), Set(modes).count == 1 else { return nil }
            return modes.first
        }
    }
    struct Limits {
        #if FINDERHOVER_TEST_READS
        var didRead: ((Range<UInt64>) -> Void)?
        #endif
        var bytes = 4 * 1024 * 1024
        var samples = 4096
        var supportedSamples = 32_768
        var sampleBytes = 256 * 1024
        var boxes = 10_000
        var protobufFields = 65_536
    }
    private enum Invalid: Error { case structure, budget, unsupportedWire, varint, schema, externalData }
    private struct Box { let type: UInt32; let payload: Range<UInt64> }
    private static func number(_ data: Data, _ at: Int, _ length: Int) -> UInt64 {
        data[at..<at + length].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    private static func colorPath(_ schema: String) -> [Int]? {
        switch schema {
        case "dvtm_ac206.proto", "dvtm_oq101.proto": return [2, 4, 1]
        case "dvtm_eagle4_wa530.proto": return [2, 2, 4, 1]
        case "dvtm_osmo_pocket_4.proto", "dvtm_Mini5Pro.proto": return [2, 2, 3, 1]
        default: return nil
        }
    }
    private struct Reader {
        let file: FileHandle
        let size: UInt64
        let limits: Limits
        let cancel: () -> Bool
        var bytesRead = 0
        var boxesRead = 0
        var samplesRead = 0
        var fieldsRead = 0
        mutating func bytes(_ offset: UInt64, _ count: Int) throws -> Data {
            if cancel() { throw CancellationError() }
            guard count >= 0, offset <= size, UInt64(count) <= size - offset else { throw Invalid.structure }
            guard count <= limits.bytes - bytesRead else { throw Invalid.budget }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: count), data.count == count else { throw Invalid.structure }
            #if FINDERHOVER_TEST_READS
            limits.didRead?(offset..<(offset + UInt64(count)))
            #endif
            bytesRead += count
            return data
        }
        mutating func boxes(_ range: Range<UInt64>) throws -> [Box] {
            var result: [Box] = [], offset = range.lowerBound
            while offset < range.upperBound {
                guard boxesRead < limits.boxes, range.upperBound - offset >= 8 else { throw Invalid.structure }
                boxesRead += 1
                let h = try bytes(offset, 8)
                var size = number(h, 0, 4), prefix: UInt64 = 8
                if size == 1 {
                    guard range.upperBound - offset >= 16 else { throw Invalid.structure }
                    size = number(try bytes(offset + 8, 8), 0, 8); prefix = 16
                } else if size == 0 { size = range.upperBound - offset }
                guard size >= prefix, size <= range.upperBound - offset else { throw Invalid.structure }
                result.append(Box(type: UInt32(number(h, 4, 4)), payload: offset + prefix..<offset + size))
                offset += size
            }
            return result
        }
        func unique(_ type: UInt32, _ boxes: [Box]) throws -> Box {
            let matches = boxes.filter { $0.type == type }
            guard matches.count == 1 else { throw Invalid.structure }
            return matches[0]
        }
        var maxSamples: Int { limits.samples < 4096 ? limits.samples : max(limits.samples, limits.supportedSamples) }
        mutating func table(_ box: Box, stride: Int, prefix: Int = 8, debugTable: Bool = false) throws -> Data {
            guard box.payload.count >= prefix else { throw Invalid.structure }
            let h = try bytes(box.payload.lowerBound, prefix)
            let n = Int(number(h, prefix - 4, 4))
            guard h.prefix(4).allSatisfy({ $0 == 0 }),
                  n <= (box.payload.count - prefix) / stride,
                  prefix + n * stride == box.payload.count else { throw Invalid.structure }
            // Opaque debug tracks can have one chunk per sample. Bound their
            // structural tables independently (at most 768 KiB per stsc).
            guard n <= (debugTable ? 65_536 : maxSamples) else { throw Invalid.budget }
            return try bytes(box.payload.lowerBound + UInt64(prefix), n * stride)
        }
    }
    /// Finite wire decoder: length-delimited unknown fields remain opaque; they
    /// are not guessed to be nested protobuf. No groups, recursion or allocation
    /// based on untrusted lengths. Previously validated fields survive a tail error.
    private static func decodeVarint(_ data: Data, cursor: inout Int, upperBound: Int) throws -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<10 {
            guard cursor < upperBound else { throw Invalid.varint }
            let byte = data[cursor]; cursor += 1
            guard i != 9 || byte <= 1 else { throw Invalid.varint }
            value |= UInt64(byte & 127) << (i * 7)
            if byte & 128 == 0 { return value }
        }
        throw Invalid.varint
    }
    private struct Field { let tag: Int; let wire: Int; let range: Range<Int>; let scalar: UInt64? }
    private static func fields(_ data: Data, _ range: Range<Int>, reader: inout Reader) throws -> ([Field], Error?) {
        var cursor = range.lowerBound, output: [Field] = []
        func varint() throws -> UInt64 {
            try decodeVarint(data, cursor: &cursor, upperBound: range.upperBound)
        }
        do {
            while cursor < range.upperBound {
                if reader.cancel() { throw CancellationError() }
                guard reader.fieldsRead < reader.limits.protobufFields else { throw Invalid.budget }
                reader.fieldsRead += 1
                let key = try varint(), tag = key >> 3, wire = Int(key & 7)
                guard tag > 0, tag <= 0x1fffffff else { throw Invalid.structure }
                var start = cursor, scalar: UInt64?
                switch wire {
                case 0: scalar = try varint()
                case 1, 5:
                    let length = wire == 1 ? 8 : 4
                    guard length <= range.upperBound - cursor else { throw Invalid.structure }; cursor += length
                case 2:
                    let length = try varint(); start = cursor
                    guard length <= UInt64(range.upperBound - cursor) else { throw Invalid.structure }; cursor += Int(length)
                default: throw Invalid.unsupportedWire
                }
                output.append(Field(tag: Int(tag), wire: wire, range: start..<cursor, scalar: scalar))
            }
            return (output, nil)
        } catch is CancellationError { throw CancellationError() }
        catch { return (output, error) }
    }
    private static func sample(_ data: Data, offset: UInt64, index: Int, track: inout Track, reader: inout Reader) throws {
        let (top, tailError) = try fields(data, 0..<data.count, reader: &reader)
        if top.contains(where: { $0.tag == 2 && $0.wire == 2 }) { track.streamSamples.append(index) }
        var headerError: Error?
        for clip in top where clip.tag == 1 {
            do {
                guard clip.wire == 2 else { throw Invalid.structure }
                let (clips, e) = try fields(data, clip.range, reader: &reader)
                for header in clips where header.tag == 1 {
                    guard header.wire == 2 else { throw Invalid.structure }
                    let (items, error) = try fields(data, header.range, reader: &reader)
                    if let error { throw error }
                    func text(_ tag: Int) throws -> String? {
                        let xs = items.filter { $0.tag == tag }
                        guard xs.count <= 1 else { throw Invalid.schema }
                        guard let x = xs.first else { return nil }
                        guard x.wire == 2, x.range.count <= 128,
                              let s = String(data: data.subdata(in: x.range), encoding: .utf8), !s.contains("\0") else { throw Invalid.schema }
                        return s
                    }
                    guard let schema = try text(1), !schema.isEmpty else { throw Invalid.schema }
                    track.headers.append(try Header(schema: schema, libraryVersion: text(2), productVersion: text(3), model: text(10), firmware: text(6)))
                }
                if let e { throw e }
            } catch is CancellationError { throw CancellationError() }
            catch { headerError = error }
        }
        // Do not use an old schema after a damaged or contradictory header.
        if let headerError { throw headerError }
        guard Set(track.headers.map(\.schema)).count <= 1 else { throw Invalid.schema }
        if let schema = track.headers.first?.schema, let path = colorPath(schema) {
            func walk(_ items: [Field], level: Int, streamID: UInt64 = 0) throws {
                guard level < path.count, level < 8 else { throw Invalid.budget }
                for item in items where item.tag == path[level] {
                    guard item.wire == 2 else { throw Invalid.structure }
                    let (children, error) = try fields(data, item.range, reader: &reader)
                    var videoStream = streamID
                    if level == 0 {
                        let headers = children.filter { $0.tag == 1 }
                        guard headers.count == 1, headers[0].wire == 2 else { throw Invalid.schema }
                        let (values, headerFailure) = try fields(data, headers[0].range, reader: &reader)
                        if let headerFailure { throw headerFailure }
                        func scalar(_ tag: Int) throws -> UInt64 {
                            let found = values.filter { $0.tag == tag }
                            guard found.count <= 1, found.allSatisfy({ $0.wire == 0 }) else { throw Invalid.schema }
                            return found.first?.scalar ?? 0
                        }
                        guard try scalar(2) == 0 else { throw Invalid.schema }
                        videoStream = try scalar(1)
                    }
                    if level == path.count - 2 {
                        let codes = children.filter { $0.tag == 1 }
                        for code in codes {
                            guard code.wire == 0, let raw = code.scalar else { throw Invalid.structure }
                            track.observations.append(Observation(schema: schema, track: track.index, sample: index, streamID: videoStream,
                                offset: offset + UInt64(code.range.lowerBound), path: path, raw: raw,
                                encodedValue: data.subdata(in: code.range), defaulted: false))
                        }
                        // A present, fully valid empty ColorMode is proto3 zero;
                        // an absent message is not Normal/Default.
                        if codes.isEmpty && error == nil {
                            track.observations.append(Observation(schema: schema, track: track.index, sample: index, streamID: videoStream,
                                offset: offset + UInt64(item.range.lowerBound), path: path, raw: 0,
                                encodedValue: Data(), defaulted: true))
                        }
                    } else { try walk(children, level: level + 1, streamID: videoStream) }
                    if let error { throw error }
                }
            }
            try walk(top, level: 0)
        }
        if let tailError { throw tailError }
        if index == 0 { track.declarationAtStart = !track.observations.isEmpty && !track.headers.isEmpty }
    }
    static func read(_ url: URL, limits: Limits = Limits(), shouldCancel: @escaping () -> Bool = { Task.isCancelled }) throws -> Result {
        if shouldCancel() { throw CancellationError() }
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        var r = Reader(file: file, size: try file.seekToEnd(), limits: limits, cancel: shouldCancel)
        var tracks: [Track] = [], failure: String?
        var globals: [Global] = []
        var fragmented = false
        do {
            let top = try r.boxes(0..<r.size)
            let mdats = top.filter { $0.type == 0x6d646174 }.map(\.payload)
            let movie = try r.unique(0x6d6f6f76, top)
            let children = try r.boxes(movie.payload)
            try readGlobals(children, globals: &globals, reader: &r)
            fragmented = top.contains { $0.type == 0x6d6f6f66 } || children.contains { $0.type == 0x6d766578 }
            for (ti, box) in children.filter({ $0.type == 0x7472616b }).enumerated() {
                var track = Track(index: ti)
                do {
                    let tc = try r.boxes(box.payload)
                    let mdia = try r.unique(0x6d646961, tc)
                    let mc = try r.boxes(mdia.payload)
                    let handler = try r.unique(0x68646c72, mc)
                    guard handler.payload.count >= 12 else { throw Invalid.structure }
                    let h = try r.bytes(handler.payload.lowerBound, 12)
                    // Video/audio payloads and their sample tables are not read.
                    guard number(h, 8, 4) == 0x6d657461 else { continue }
                    let minf = try r.unique(0x6d696e66, mc)
                    let ic = try r.boxes(minf.payload)
                    let stbl = try r.unique(0x7374626c, ic)
                    let tables = try r.boxes(stbl.payload)
                    let stsd = try r.unique(0x73747364, tables)
                    guard stsd.payload.count >= 8 else { throw Invalid.structure }
                    let sh = try r.bytes(stsd.payload.lowerBound, 8)
                    let descriptions = try r.boxes(stsd.payload.lowerBound + 8..<stsd.payload.upperBound)
                    guard descriptions.contains(where: { [0x646a6d64, 0x64626769].contains($0.type) }) else { continue }
                    guard sh.prefix(4).allSatisfy({ $0 == 0 }), number(sh, 4, 4) == descriptions.count else { throw Invalid.structure }
                    // Resolve dref if present; external URLs cannot authorize a
                    // read of unrelated bytes in this local file.
                    for dinf in ic where dinf.type == 0x64696e66 {
                        let dc = try r.boxes(dinf.payload), dref = try r.unique(0x64726566, dc)
                        guard dref.payload.count >= 8 else { throw Invalid.structure }
                        let dh = try r.bytes(dref.payload.lowerBound, 8)
                        let refs = try r.boxes(dref.payload.lowerBound + 8..<dref.payload.upperBound)
                        guard dh.prefix(4).allSatisfy({ $0 == 0 }), number(dh, 4, 4) == 1, refs.count == 1,
                              refs[0].type == 0x75726c20, refs[0].payload.count == 4,
                              number(try r.bytes(refs[0].payload.lowerBound, 4), 0, 4) == 1 else { throw Invalid.externalData }
                    }
                    try readSamples(tables, descriptions: descriptions, mdats: mdats, track: &track, reader: &r)
                    if track.kind == "dbgi" {
                        track.failure = "dbgi schema not supported; payload not read"
                        tracks.append(track); continue
                    }
                    track.scanComplete = !fragmented
                    if fragmented { track.failure = "fragmented metadata not covered" }
                } catch is CancellationError { throw CancellationError() }
                catch { track.failure = String(describing: error) }
                tracks.append(track)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { failure = String(describing: error) }
        if shouldCancel() { throw CancellationError() }
        return Result(globals: globals, tracks: tracks, bytesRead: r.bytesRead, fragmented: fragmented, failure: failure)
    }
    /// Same keys/ilst layout used by the existing ARRI reader, using this
    /// reader's aggregate budget and injectable cancellation; no ARRI changes.
    private static func readGlobals(_ children: [Box], globals: inout [Global], reader r: inout Reader) throws {
        var parents = children.filter { $0.type == 0x6d657461 }
        for udta in children where udta.type == 0x75647461 {
            parents += try r.boxes(udta.payload).filter { $0.type == 0x6d657461 }
        }
        let wanted = "com.dji.camera.ColorGammaSxS"
        for meta in parents {
            guard meta.payload.count >= 8 else { throw Invalid.structure }
            let prefix = try r.bytes(meta.payload.lowerBound, 4)
            let start = meta.payload.lowerBound + (prefix.allSatisfy { $0 == 0 } ? 4 : 0)
            let boxes = try r.boxes(start..<meta.payload.upperBound)
            guard boxes.contains(where: { $0.type == 0x6b657973 }) else { continue }
            let handler = try r.unique(0x68646c72, boxes)
            guard handler.payload.count >= 12 else { throw Invalid.structure }
            guard number(try r.bytes(handler.payload.lowerBound + 8, 4), 0, 4) == 0x6d647461 else { continue }
            let keys = try r.unique(0x6b657973, boxes)
            guard keys.payload.count >= 8 else { throw Invalid.structure }
            let header = try r.bytes(keys.payload.lowerBound, 8)
            let entries = try r.boxes(keys.payload.lowerBound + 8..<keys.payload.upperBound)
            guard header.prefix(4).allSatisfy({ $0 == 0 }), number(header, 4, 4) == entries.count else { throw Invalid.structure }
            var indexes = Set<UInt32>()
            for (i, entry) in entries.enumerated() where entry.type == 0x6d647461 && entry.payload.count == wanted.utf8.count {
                if try r.bytes(entry.payload.lowerBound, entry.payload.count) == Data(wanted.utf8) { indexes.insert(UInt32(i + 1)) }
            }
            guard !indexes.isEmpty else { continue }
            let list = try r.unique(0x696c7374, boxes)
            for item in try r.boxes(list.payload) where indexes.contains(item.type) {
                for value in try r.boxes(item.payload) where value.type == 0x64617461 {
                    guard (9...136).contains(value.payload.count) else { throw Invalid.structure }
                    let data = try r.bytes(value.payload.lowerBound, value.payload.count)
                    guard number(data, 0, 4) == 1, let raw = String(data: data.dropFirst(8), encoding: .utf8) else { throw Invalid.structure }
                    globals.append(Global(key: wanted, raw: raw, offset: value.payload.lowerBound + 8))
                }
            }
        }
    }
    /// Skip pure top-level FrameMeta (field 3) envelopes via bounded header
    /// peeks once sample 0 confirmed a supported schema.
    private static func readSampleStreaming(at offset: UInt64, size: Int, index: Int,
                                            track: inout Track, reader r: inout Reader) throws {
        var cursor = offset
        let end = offset + UInt64(size)
        while cursor < end {
            let peekCount = Int(min(20, end - cursor))
            let peek = try r.bytes(cursor, peekCount)
            var pos = 0
            let key = try decodeVarint(peek, cursor: &pos, upperBound: peek.count)
            let tag = Int(key >> 3), wire = Int(key & 7)
            guard tag > 0 else { throw Invalid.structure }
            if tag == 3, wire == 2 {
                guard r.fieldsRead < r.limits.protobufFields else { throw Invalid.budget }
                r.fieldsRead += 1
                let len = try decodeVarint(peek, cursor: &pos, upperBound: peek.count)
                guard len <= end - cursor - UInt64(pos) else { throw Invalid.structure }
                cursor += UInt64(pos) + len
                continue
            }
            // Any non-FrameMeta field (ClipMeta/StreamMeta) falls back to full sample parsing.
            let data = try r.bytes(offset, size)
            try sample(data, offset: offset, index: index, track: &track, reader: &r)
            return
        }
    }

    private static func readSamples(_ tables: [Box], descriptions: [Box], mdats: [Range<UInt64>],
                                    track: inout Track, reader r: inout Reader) throws {
        let sizesBox = try r.unique(0x7374737a, tables)
        guard sizesBox.payload.count >= 12 else { throw Invalid.structure }
        let h = try r.bytes(sizesBox.payload.lowerBound, 12)
        let fixed = Int(number(h, 4, 4)), count = Int(number(h, 8, 4))
        track.sampleCount = count
        guard h.prefix(4).allSatisfy({ $0 == 0 }), count > 0 else { throw Invalid.structure }
        guard fixed == 0 || sizesBox.payload.count == 12 else { throw Invalid.structure }
        let ob = tables.filter { $0.type == 0x7374636f || $0.type == 0x636f3634 }
        guard ob.count == 1 else { throw Invalid.structure }
        let width = ob[0].type == 0x7374636f ? 4 : 8
        let hasDebug = descriptions.contains { $0.type == 0x64626769 }
        let offsets = try r.table(ob[0], stride: width, debugTable: hasDebug)
        let mapping = try r.table(r.unique(0x73747363, tables), stride: 12, debugTable: hasDebug)
        let chunks = offsets.count / width
        guard chunks > 0, !mapping.isEmpty else { throw Invalid.structure }
        var entries: [(first: Int, samples: Int)] = []
        var selected = Set<Int>()
        for i in stride(from: 0, to: mapping.count, by: 12) {
            let first = Int(number(mapping, i, 4)), samples = Int(number(mapping, i + 4, 4)), desc = Int(number(mapping, i + 8, 4))
            guard first >= 1, first <= chunks, first > (entries.last?.first ?? 0), samples > 0, samples <= count,
                  desc > 0, desc <= descriptions.count else { throw Invalid.structure }
            selected.insert(desc - 1)
            entries.append((first, samples))
        }
        guard entries[0].first == 1 else { throw Invalid.structure }
        // Only stsc runs that cover actual chunks select sample descriptions.
        // A mixed or unresolved track must never be ignored as debug-only.
        var remaining = count
        for (index, entry) in entries.enumerated() {
            let end = index + 1 < entries.count ? entries[index + 1].first : chunks + 1
            let span = end - entry.first
            guard span <= remaining / entry.samples else { throw Invalid.structure }
            remaining -= span * entry.samples
        }
        guard remaining == 0, let first = selected.first else { throw Invalid.structure }
        let kind = descriptions[first].type
        guard selected.allSatisfy({ descriptions[$0].type == kind }),
              kind == 0x646a6d64 || kind == 0x64626769 else { throw Invalid.structure }
        for index in selected {
            let d = descriptions[index]
            guard d.payload.count >= 8 else { throw Invalid.structure }
            let entry = try r.bytes(d.payload.lowerBound, 8)
            guard entry.prefix(6).allSatisfy({ $0 == 0 }), number(entry, 6, 2) == 1 else { throw Invalid.externalData }
        }
        let debug = kind == 0x64626769
        if !debug && count > r.maxSamples - r.samplesRead { throw Invalid.budget }
        let sizes = fixed == 0 ? try r.table(sizesBox, stride: 4, prefix: 12, debugTable: debug) : Data()
        if debug {
            // Validate chunk extents without opening the opaque payload. Fixed
            // sizes take constant time per chunk even for very large stsz counts.
            var index = 0, run = 0
            for chunk in 1...chunks {
                if r.cancel() { throw CancellationError() }
                if run + 1 < entries.count, entries[run + 1].first == chunk { run += 1 }
                let offset = number(offsets, (chunk - 1) * width, width)
                let samples = entries[run].samples
                // Both factors are unsigned 32-bit stsz/stsc fields.
                var length = UInt64(fixed) * UInt64(samples)
                if fixed == 0 {
                    for i in index..<(index + samples) {
                        if i.isMultiple(of: 256), r.cancel() { throw CancellationError() }
                        let size = number(sizes, i * 4, 4)
                        guard size > 0 else { throw Invalid.structure }
                        length += size
                    }
                }
                guard mdats.contains(where: { offset >= $0.lowerBound && offset <= $0.upperBound &&
                    length <= $0.upperBound - offset }) else { throw Invalid.structure }
                index += samples
            }
            track.kind = "dbgi"
            return
        }
        track.kind = "djmd"
        let trackStartSamples = r.samplesRead
        var sampleIndex = 0, mappingIndex = 0
        for chunk in 1...chunks {
            if mappingIndex + 1 < entries.count, entries[mappingIndex + 1].first == chunk { mappingIndex += 1 }
            var offset = number(offsets, (chunk - 1) * width, width)
            for _ in 0..<entries[mappingIndex].samples {
                guard sampleIndex < count else { throw Invalid.structure }
                let size = fixed == 0 ? Int(number(sizes, sampleIndex * 4, 4)) : fixed
                guard size > 0, size <= r.limits.sampleBytes else { throw Invalid.budget }
                guard mdats.contains(where: { offset >= $0.lowerBound && offset <= $0.upperBound && UInt64(size) <= $0.upperBound - offset }) else { throw Invalid.structure }
                r.samplesRead += 1
                if sampleIndex > 0 && track.supported {
                    try readSampleStreaming(at: offset, size: size, index: sampleIndex, track: &track, reader: &r)
                } else {
                    let data = try r.bytes(offset, size)
                    try sample(data, offset: offset, index: sampleIndex, track: &track, reader: &r)
                    if sampleIndex == 0 && !track.supported && count > r.limits.samples - trackStartSamples {
                        throw Invalid.budget
                    }
                }
                sampleIndex += 1; track.samplesRead = sampleIndex; offset += UInt64(size)
            }
        }
        guard sampleIndex == count else { throw Invalid.structure }
    }
}
