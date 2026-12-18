import Foundation

/// Independent metadata-only reader based on GoPro's public GPMF specification.
/// https://gopro.github.io/gpmf-parser/ (MIT or Apache-2.0)
/// PTCL is the selected camera color mode; it does not declare signal primaries.
nonisolated enum GoProGPMFColorMetadata {
    struct Item: Sendable {
        let key: String
        let bytes: Data
        let text: String
        let relativeOffset: Int
        var normalized: String? {
            guard key == "PTCL" else { return nil }
            return ["GOPRO","VIBRANT","FLAT","NATURAL","HDR","LOG","GPLOG2","CINEMATIC"].contains(text) ? text : nil
        }
    }
    struct Global: Sendable {
        let offset: UInt64
        let size: Int
        let items: [Item]
        let complete: Bool
    }
    struct Record: Sendable {
        let track: Int
        let sample: Int
        let offset: UInt64
        let raw: String
        let bytes: Data
        var sampleComplete: Bool = true
        var documentedMode: String? {
            ["GOPRO","VIBRANT","FLAT","NATURAL","HDR","LOG","GPLOG2","CINEMATIC"].contains(raw) ? raw : nil
        }
    }
    struct Track: Sendable {
        let index: Int
        /// All sample entries were structurally traversed and the track is
        /// non-fragmented; PTCL may still be absent from some/all samples.
        let scanComplete: Bool
        /// PTCL was present in every sample and the track covers the movie.
        let complete: Bool
        let records: [Record]
        var conflicting: Bool { Set(records.map(\.raw)).count > 1 }
    }
    struct Result: Sendable {
        let timedFailure: String?
        let globals: [Global]
        let firmware: [Item]
        let tracks: [Track]
        /// A global declaration can be queried independently. Whole-file
        /// consensus is unavailable when a timed source could not be examined.
        var consensusMode: String? {
            guard timedFailure == nil, !conflicting, tracks.allSatisfy(\.scanComplete) else { return nil }
            let modes = globals.flatMap { $0.items.filter { $0.key == "PTCL" }.compactMap(\.normalized) }
                + tracks.flatMap { $0.records.compactMap(\.documentedMode) }
            let originals = globals.flatMap { $0.items.filter { $0.key == "PTCL" }.map(\.text) }
                + tracks.flatMap { $0.records.map(\.raw) }
            let validatedGlobal = globals.contains { $0.complete && $0.items.contains { $0.key == "PTCL" && $0.normalized != nil } }
            guard validatedGlobal || tracks.allSatisfy(\.complete) else { return nil }
            guard globals.allSatisfy(\.complete), modes.count == originals.count else { return nil }
            return modes.first
        }
        var conflicting: Bool {
            let values = globals.flatMap { $0.items.filter { $0.key == "PTCL" }.map(\.text) } + tracks.flatMap { $0.records.map(\.raw) }
            return Set(values).count > 1
        }
        let bytesRead: Int
        let samplesRead: Int
        let maximumTimedSampleSize: Int
        let timedSamplesAbove64KiB: Int
    }
    private struct PartialSample: Error {
        let items: [Item]
        let failure: String
    }
    private struct PartialTimed: Error {
        let tracks: [Track]
        let failure: String
        let samplesRead: Int
        let maximumSampleSize: Int
        let samplesAbove64KiB: Int
    }
    private enum Invalid: Error {
        case structure, budget, sampleSizeLimit
        case sampleStructure(sample: Int, offset: UInt64, reason: String)
    }
    private struct Box {
        let type: UInt32
        let payload: Range<UInt64>
    }
    private struct Reader {
        let file: FileHandle
        let size: UInt64
        let shouldCancel: () -> Bool
        var bytesRead = 0
        var boxBudget = 10_000

        mutating func bytes(_ offset: UInt64, _ count: Int) throws -> Data {
            if shouldCancel() { throw CancellationError() }
            guard count >= 0, offset <= size, UInt64(count) <= size - offset else { throw Invalid.structure }
            guard count <= 4 * 1024 * 1024 - bytesRead else { throw Invalid.budget }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: count), data.count == count else { throw Invalid.structure }
            bytesRead += count
            return data
        }
        mutating func boxes(_ range: Range<UInt64>) throws -> [Box] {
            var result: [Box] = []
            var offset = range.lowerBound
            while offset < range.upperBound {
                if shouldCancel() { throw CancellationError() }
                guard boxBudget > 0, range.upperBound - offset >= 8 else { throw Invalid.structure }
                boxBudget -= 1
                let header = try bytes(offset, 8)
                var length = number(header, 0, 4)
                let type = UInt32(number(header, 4, 4))
                var prefix: UInt64 = 8
                if length == 1 {
                    guard range.upperBound - offset >= 16 else { throw Invalid.structure }
                    length = number(try bytes(offset + 8, 8), 0, 8)
                    prefix = 16
                } else if length == 0 { length = range.upperBound - offset }
                guard length >= prefix, length <= range.upperBound - offset else { throw Invalid.structure }
                result.append(Box(type: type, payload: offset + prefix..<offset + length))
                offset += length
            }
            return result
        }
        mutating func unique(_ type: UInt32, in boxes: [Box]) throws -> Box {
            let matches = boxes.filter { $0.type == type }
            guard matches.count == 1 else { throw Invalid.structure }
            return matches[0]
        }
        mutating func table(_ box: Box, stride: Int, prefix: Int = 8) throws -> Data {
            guard box.payload.count >= prefix else { throw Invalid.structure }
            let header = try bytes(box.payload.lowerBound, prefix)
            guard header.prefix(4).allSatisfy({ $0 == 0 }) else { throw Invalid.structure }
            let count = Int(number(header, prefix - 4, 4))
            guard count <= 4096, count <= (box.payload.count - prefix) / stride,
                  prefix + count * stride == box.payload.count else { throw Invalid.structure }
            return try bytes(box.payload.lowerBound + UInt64(prefix), count * stride)
        }
    }
    private static func number(_ data: Data, _ at: Int, _ length: Int) -> UInt64 {
        data[at..<at + length].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    static func read(_ url: URL, shouldCancel: @escaping () -> Bool = { Task.isCancelled }) throws -> Result {
        if shouldCancel() { throw CancellationError() }
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        var reader = Reader(file: file, size: try file.seekToEnd(), shouldCancel: shouldCancel)
        let top = try reader.boxes(0..<reader.size)
        let mediaRanges = top.filter { $0.type == 0x6d646174 }.map(\.payload)
        let movie = try reader.unique(0x6d6f6f76, in: top)
        let movieChildren = try reader.boxes(movie.payload)
        var globals: [Global] = []
        var firmware: [Item] = []
        for userData in movieChildren where userData.type == 0x75647461 {
            for item in try reader.boxes(userData.payload) {
                if item.type == 0x47504d46 {
                    guard item.payload.count <= 262144 else { throw Invalid.budget }
                    let data = try reader.bytes(item.payload.lowerBound, item.payload.count)
                    let items = try parseItems(data, shouldCancel: shouldCancel)
                    globals.append(Global(offset: item.payload.lowerBound, size: item.payload.count, items: items, complete: true))
                } else if item.type == 0x4649524d {
                    guard item.payload.count <= 128 else { throw Invalid.budget }
                    let data = try reader.bytes(item.payload.lowerBound, item.payload.count)
                    firmware.append(try textItem("FIRM", bytes: data, offset: 0))
                }
            }
        }
        // Only stbl samples are covered. Without a verified fragment-to-track
        // association, neither Capture nor Look can summarize the whole clip.
        let coversWholeMovie = !top.contains { $0.type == 0x6d6f6f66 } && // moof
                               !movieChildren.contains { $0.type == 0x6d766578 } // mvex
        do {
            let (tracks, sampleCount, maximumSampleSize, samplesAbove64KiB) = try readTimed(movieChildren, mediaRanges: mediaRanges,
                                                     coversWholeMovie: coversWholeMovie, reader: &reader,
                                                     shouldCancel: shouldCancel)
            return Result(timedFailure: nil, globals: globals, firmware: firmware, tracks: tracks,
                          bytesRead: reader.bytesRead, samplesRead: sampleCount,
                          maximumTimedSampleSize: maximumSampleSize, timedSamplesAbove64KiB: samplesAbove64KiB)
        } catch is CancellationError { throw CancellationError() }
        catch let partial as PartialTimed {
            guard !globals.isEmpty || partial.tracks.contains(where: { !$0.records.isEmpty }) else { throw partial }
            return Result(timedFailure: partial.failure, globals: globals, firmware: firmware,
                          tracks: partial.tracks, bytesRead: reader.bytesRead, samplesRead: partial.samplesRead,
                          maximumTimedSampleSize: partial.maximumSampleSize,
                          timedSamplesAbove64KiB: partial.samplesAbove64KiB)
        }
        catch {
            // An independently validated global block survives a timed-track
            // failure. Its scope is global only; no whole-clip consensus is claimed.
            guard !globals.isEmpty else { throw error }
            return Result(timedFailure: String(describing: error), globals: globals, firmware: firmware,
                          tracks: [], bytesRead: reader.bytesRead, samplesRead: 0,
                          maximumTimedSampleSize: 0, timedSamplesAbove64KiB: 0)
        }
    }

    private static func readTimed(_ movieChildren: [Box], mediaRanges: [Range<UInt64>],
                                  coversWholeMovie: Bool, reader: inout Reader,
                                  shouldCancel: @escaping () -> Bool) throws -> ([Track], Int, Int, Int) {
        var tracks: [Track] = []
        var sampleCount = 0
        var maximumSampleSize = 0
        var samplesAbove64KiB = 0
        for (trackIndex, track) in movieChildren.filter({ $0.type == 0x7472616b }).enumerated() {
            var records: [Record] = []
            var completedSamples = 0
            do {
            let trackChildren = try reader.boxes(track.payload)
            let mdia = try reader.unique(0x6d646961, in: trackChildren)
            let mdiaChildren = try reader.boxes(mdia.payload)
            let minf = try reader.unique(0x6d696e66, in: mdiaChildren)
            let minfChildren = try reader.boxes(minf.payload)
            let stbl = try reader.unique(0x7374626c, in: minfChildren)
            let tables = try reader.boxes(stbl.payload)
            let stsd = try reader.unique(0x73747364, in: tables)
            guard stsd.payload.count >= 8 else { throw Invalid.structure }
            let descriptions = try reader.boxes(stsd.payload.lowerBound + 8..<stsd.payload.upperBound)
            guard descriptions.contains(where: { $0.type == 0x67706d64 }) else { continue }
            let stsdHeader = try reader.bytes(stsd.payload.lowerBound, 8)
            guard stsdHeader.prefix(4).allSatisfy({ $0 == 0 }),
                  number(stsdHeader, 4, 4) == descriptions.count else { throw Invalid.structure }
            var selfContainedDataReferences: Set<Int>?
            for dinf in minfChildren where dinf.type == 0x64696e66 {
                let dinfChildren = try reader.boxes(dinf.payload)
                let dref = try reader.unique(0x64726566, in: dinfChildren)
                guard dref.payload.count >= 8 else { throw Invalid.structure }
                let dh = try reader.bytes(dref.payload.lowerBound, 8)
                let refs = try reader.boxes(dref.payload.lowerBound + 8..<dref.payload.upperBound)
                guard dh.prefix(4).allSatisfy({ $0 == 0 }),
                      number(dh, 4, 4) == refs.count else { throw Invalid.structure }
                var validRefs = Set<Int>()
                for (refIndex, ref) in refs.enumerated() where [0x75726c20, 0x616c6973].contains(ref.type) {
                    if ref.payload.count == 4, number(try reader.bytes(ref.payload.lowerBound, 4), 0, 4) == 1 {
                        validRefs.insert(refIndex + 1)
                    }
                }
                selfContainedDataReferences = validRefs
            }
            let sizesBox = try reader.unique(0x7374737a, in: tables)
            guard sizesBox.payload.count >= 12 else { throw Invalid.structure }
            let sizesHeader = try reader.bytes(sizesBox.payload.lowerBound, 12)
            let fixedSize = Int(number(sizesHeader, 4, 4))
            let count = Int(number(sizesHeader, 8, 4))
            guard sizesHeader.prefix(4).allSatisfy({ $0 == 0 }), count > 0,
                  count <= 4096 - sampleCount else { throw Invalid.budget }
            let sizeData: Data
            if fixedSize == 0 {
                sizeData = try reader.table(sizesBox, stride: 4, prefix: 12)
            } else {
                guard sizesBox.payload.count == 12 else { throw Invalid.structure }
                sizeData = Data()
            }
            let offsetBoxes = tables.filter { $0.type == 0x7374636f || $0.type == 0x636f3634 }
            guard offsetBoxes.count == 1 else { throw Invalid.structure }
            let offsetWidth = offsetBoxes[0].type == 0x7374636f ? 4 : 8
            let offsets = try reader.table(offsetBoxes[0], stride: offsetWidth)
            let mappingBox = try reader.unique(0x73747363, in: tables)
            let mapping = try reader.table(mappingBox, stride: 12)
            let chunkCount = offsets.count / offsetWidth
            guard chunkCount > 0, !mapping.isEmpty else { throw Invalid.structure }
            var entries: [(first: Int, samples: Int)] = []
            for at in stride(from: 0, to: mapping.count, by: 12) {
                let first = Int(number(mapping, at, 4))
                let samples = Int(number(mapping, at + 4, 4))
                let description = Int(number(mapping, at + 8, 4))
                guard first >= 1, first <= chunkCount, first > (entries.last?.first ?? 0),
                      samples > 0, samples <= count, description > 0, description <= descriptions.count,
                      descriptions[description - 1].type == 0x67706d64 else { throw Invalid.structure }
                if let validRefs = selfContainedDataReferences {
                    let entry = descriptions[description - 1]
                    guard entry.payload.count >= 8 else { throw Invalid.structure }
                    let refIndex = Int(number(try reader.bytes(entry.payload.lowerBound + 6, 2), 0, 2))
                    guard validRefs.contains(refIndex) else { throw Invalid.structure }
                }
                entries.append((first, samples))
            }
            guard entries[0].first == 1 else { throw Invalid.structure }
            let scanComplete = coversWholeMovie
            var complete = coversWholeMovie
            var index = 0, entryIndex = 0
            for chunk in 1...chunkCount {
                if entryIndex + 1 < entries.count, entries[entryIndex + 1].first == chunk { entryIndex += 1 }
                var offset = number(offsets, (chunk - 1) * offsetWidth, offsetWidth)
                for _ in 0..<entries[entryIndex].samples {
                    if shouldCancel() { throw CancellationError() }
                    guard index < count else { throw Invalid.structure }
                    let size = fixedSize == 0 ? Int(number(sizeData, index * 4, 4)) : fixedSize
                    // Large timed GPMF samples can contain opaque telemetry
                    // payloads. Their record headers are parsed in place and
                    // unrelated payloads are skipped, so this bounds the
                    // structure rather than an allocation of that size.
                    guard size <= 1_048_576 else { throw Invalid.sampleSizeLimit }
                    guard size > 0,
                          mediaRanges.contains(where: { offset >= $0.lowerBound && offset <= $0.upperBound && UInt64(size) <= $0.upperBound - offset }) else { throw Invalid.structure }
                    maximumSampleSize = max(maximumSampleSize, size)
                    if size > 65536 { samplesAbove64KiB += 1 }
                    let items: [Item]
                    do {
                        items = try parseSample(offset: offset, size: size, sample: index,
                                                reader: &reader, shouldCancel: shouldCancel).filter { $0.key == "PTCL" }
                    } catch let partial as PartialSample {
                        for item in partial.items where item.key == "PTCL" {
                            records.append(Record(track: trackIndex, sample: index,
                                offset: offset + UInt64(item.relativeOffset), raw: item.text, bytes: item.bytes, sampleComplete: false))
                        }
                        throw partial
                    }
                    let values = items.map(\.text)
                    complete = complete && !values.isEmpty
                    for item in items { records.append(Record(track: trackIndex, sample: index, offset: offset + UInt64(item.relativeOffset), raw: item.text, bytes: item.bytes)) }
                    offset += UInt64(size)
                    index += 1
                    completedSamples = index
                }
            }
            guard index == count else { throw Invalid.structure }
            sampleCount += count
            tracks.append(Track(index: trackIndex, scanComplete: scanComplete,
                                complete: complete, records: records))
            } catch is CancellationError { throw CancellationError() }
            catch {
                tracks.append(Track(index: trackIndex, scanComplete: false, complete: false, records: records))
                throw PartialTimed(tracks: tracks,
                    failure: (error as? PartialSample)?.failure ?? String(describing: error),
                    samplesRead: sampleCount + completedSamples, maximumSampleSize: maximumSampleSize,
                    samplesAbove64KiB: samplesAbove64KiB)
            }
        }
        return (tracks, sampleCount, maximumSampleSize, samplesAbove64KiB)
    }

    /// Walk a timed GPMF sample in place. Only record headers and selected
    /// textual values are read; binary/unknown payloads are advanced over by
    /// their validated declared lengths. This avoids copying a >64 KiB sample
    /// just to find PTCL within it.
    private static func parseSample(offset: UInt64, size: Int, sample: Int, reader: inout Reader,
                                    shouldCancel: @escaping () -> Bool) throws -> [Item] {
        var remainingRecords = 8192
        var output: [Item] = []
        func malformed(_ cursor: Int, _ reason: String) -> Invalid {
            .sampleStructure(sample: sample, offset: offset + UInt64(cursor), reason: reason)
        }
        func walk(_ start: Int, _ end: Int, _ depth: Int, _ inDevice: Bool) throws {
            guard depth <= 16 else { throw Invalid.budget }
            var cursor = start
            while cursor < end {
                if shouldCancel() { throw CancellationError() }
                let rest = end - cursor
                if rest < 8 {
                    let tail = try reader.bytes(offset + UInt64(cursor), rest)
                    guard tail.allSatisfy({ $0 == 0 }) else { throw malformed(cursor, "nonzero short tail") }
                    break
                }
                guard remainingRecords > 0 else { throw Invalid.budget }
                let header = try reader.bytes(offset + UInt64(cursor), 8)
                if header.allSatisfy({ $0 == 0 }) {
                    var tailOffset = cursor
                    while tailOffset < end {
                        let count = min(4096, end - tailOffset)
                        let tail = try reader.bytes(offset + UInt64(tailOffset), count)
                        guard tail.allSatisfy({ $0 == 0 }) else { throw malformed(tailOffset, "nonzero zero-padding tail") }
                        tailOffset += count
                    }
                    break
                }
                remainingRecords -= 1
                let key = String(decoding: header[0..<4], as: UTF8.self)
                let type = header[4]
                let width = Int(header[5])
                let count = Int(number(header, 6, 2))
                let (length, overflow) = width.multipliedReportingOverflow(by: count)
                guard !overflow, length <= end - cursor - 8 else { throw malformed(cursor, "declared record length exceeds parent") }
                let (padded, padOverflow) = length.addingReportingOverflow(3)
                guard !padOverflow else { throw malformed(cursor, "padding length overflow") }
                let paddedLength = padded & ~3
                guard paddedLength <= end - cursor - 8 else { throw malformed(cursor, "padded record exceeds parent") }
                let valueOffset = cursor + 8
                if type == 0 {
                    // Nested GPMF records still encode struct-size × repeat;
                    // valid containers can have a struct size greater than 1.
                    guard width > 0, length > 0 else { throw malformed(cursor, "invalid nested container") }
                    try walk(valueOffset, valueOffset + length, depth + 1, inDevice || key == "DEVC")
                } else if ["PTCL", "MINF", "FIRM"].contains(key) {
                    guard inDevice, type == 99, length > 0, length <= 128 else { throw malformed(cursor, "invalid selected text record") }
                    let raw = try reader.bytes(offset + UInt64(valueOffset), length)
                    output.append(try textItem(key, bytes: raw, offset: cursor))
                }
                cursor = valueOffset + paddedLength
            }
        }
        do {
            try walk(0, size, 0, false)
            return output
        } catch is CancellationError { throw CancellationError() }
        catch { throw PartialSample(items: output, failure: String(describing: error)) }
    }

    private static func textItem(_ key: String, bytes: Data, offset: Int) throws -> Item {
        var trimmed = Array(bytes)
        if let nul = trimmed.firstIndex(of: 0) { trimmed = Array(trimmed[..<nul]) }
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0 >= 32 && $0 <= 126 }),
              let text = String(bytes: trimmed, encoding: .ascii) else { throw Invalid.structure }
        return Item(key: key, bytes: bytes, text: text, relativeOffset: offset)
    }

    static func parseRecords(_ data: Data, shouldCancel: () -> Bool = { Task.isCancelled }) throws -> [String] {
        try parseItems(data, shouldCancel: shouldCancel).filter { $0.key == "PTCL" }.map(\.text)
    }

    static func parseItems(_ data: Data, shouldCancel: () -> Bool = { Task.isCancelled }) throws -> [Item] {
        var remaining = 8192
        func walk(_ range: Range<Int>, depth: Int, inDevice: Bool) throws -> [Item] {
            guard depth <= 16 else { throw Invalid.budget }
            var cursor = range.lowerBound
            var values: [Item] = []
            while cursor < range.upperBound {
                if shouldCancel() { throw CancellationError() }
                guard remaining > 0, range.upperBound - cursor >= 8 else { throw Invalid.structure }
                // Global settings reserve a fixed-size buffer; its unused tail
                // is zero-filled. Validate the whole tail before ending traversal.
                if data[cursor..<cursor+8].allSatisfy({ $0 == 0 }) {
                    guard data[cursor..<range.upperBound].allSatisfy({ $0 == 0 }) else { throw Invalid.structure }
                    break
                }
                remaining -= 1
                let key = String(decoding: data[cursor..<cursor+4], as: UTF8.self)
                let type = data[cursor+4], width = Int(data[cursor+5])
                let count = Int(number(data,cursor+6,2))
                let length = width * count
                let padded = (length + 3) & ~3
                guard padded <= range.upperBound-cursor-8 else { throw Invalid.structure }
                let start = cursor+8
                if type == 0 {
                    guard width > 0, length > 0 else { throw Invalid.structure }
                    values += try walk(start..<start+length, depth: depth+1, inDevice: inDevice || key == "DEVC")
                } else if ["PTCL","MINF","FIRM"].contains(key) {
                    guard inDevice, type == 99, length > 0, length <= 128 else { throw Invalid.structure }
                    let bytes = data.subdata(in: start..<start+length)
                    values.append(try textItem(key, bytes: bytes, offset: cursor))
                }
                cursor = start + padded
            }
            return values
        }
        return try walk(0..<data.count, depth: 0, inDevice: false)
    }
}
