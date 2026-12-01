import Foundation

/// Read-only Canon cndm metadata. Capture tags (e211/e212) and separate
/// GammaForLook / ColorPrimariesForLook tags (e20e/e20f) were cross-checked
/// against AdrianEddy/telemetry-parser (MIT OR Apache-2.0):
/// https://github.com/AdrianEddy/telemetry-parser/tree/master/src/canon
/// This reader uses its own bounded ISO BMFF traversal and never decodes media.
nonisolated enum CanonAcquisitionMetadata {
    struct Result: Sendable {
        let observations: [VideoColorMetadata.Observation]
        let samplesRead: Int
        let bytesRead: Int
    }
    private enum Invalid: Error { case structure, budget }
    private static let hexDigits = Array("0123456789abcdef".utf8)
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
    private static func hex(_ data: Data, range: Range<Int>) -> String {
        var output: [UInt8] = []
        output.reserveCapacity(range.count * 2)
        for index in range { appendHex(data[index], to: &output) }
        return String(decoding: output, as: UTF8.self)
    }
    private static func appendHex(_ byte: UInt8, to output: inout [UInt8]) {
        output.append(hexDigits[Int(byte >> 4)])
        output.append(hexDigits[Int(byte & 0x0f)])
    }

    /// All cndm samples must fit within 4096 samples / 4 MiB of reads, otherwise
    /// the extraction fails closed. A field missing from any sample is retained
    /// with complete=false and excluded from the summary. Distinct values remain
    /// conflicts. The Look tags are one-byte enums; 0xff is retained as the
    /// documented no-information value and is never normalized.
    /// Only unfragmented cndm with stsz, stsc and stco/co64 is supported.
    static func read(_ url: URL, shouldCancel: @escaping () -> Bool = { false }) throws -> Result {
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        var reader = Reader(file: file, size: try file.seekToEnd(), shouldCancel: shouldCancel)
        let top = try reader.boxes(0..<reader.size)
        let mediaRanges = top.filter { $0.type == 0x6d646174 }.map(\.payload)
        let movie = try reader.unique(0x6d6f6f76, in: top)
        let movieChildren = try reader.boxes(movie.payload)
        // Only stbl samples are covered. Without a verified fragment-to-track
        // association, neither Capture nor Look can summarize the whole clip.
        let coversWholeMovie = !top.contains { $0.type == 0x6d6f6f66 } && // moof
                               !movieChildren.contains { $0.type == 0x6d766578 } // mvex
        var observations: [VideoColorMetadata.Observation] = []
        var sampleCount = 0
        for (trackIndex, track) in movieChildren.filter({ $0.type == 0x7472616b }).enumerated() {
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
            guard descriptions.contains(where: { $0.type == 0x636e646d }) else { continue }
            let stsdHeader = try reader.bytes(stsd.payload.lowerBound, 8)
            guard stsdHeader.prefix(4).allSatisfy({ $0 == 0 }),
                  number(stsdHeader, 4, 4) == descriptions.count else { throw Invalid.structure }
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
                      descriptions[description - 1].type == 0x636e646d else { throw Invalid.structure }
                entries.append((first, samples))
            }
            guard entries[0].first == 1 else { throw Invalid.structure }
            var gamma = Set<String>(), gamut = Set<String>()
            var lookGamma = Set<String>(), lookPrimaries = Set<String>()
            var gammaComplete = coversWholeMovie, gamutComplete = coversWholeMovie
            var lookGammaComplete = coversWholeMovie, lookPrimariesComplete = coversWholeMovie
            var index = 0, entryIndex = 0
            for chunk in 1...chunkCount {
                if entryIndex + 1 < entries.count, entries[entryIndex + 1].first == chunk { entryIndex += 1 }
                var offset = number(offsets, (chunk - 1) * offsetWidth, offsetWidth)
                for _ in 0..<entries[entryIndex].samples {
                    if shouldCancel() { throw CancellationError() }
                    guard index < count else { throw Invalid.structure }
                    let size = fixedSize == 0 ? Int(number(sizeData, index * 4, 4)) : fixedSize
                    guard size > 0, size <= 65536,
                          mediaRanges.contains(where: { offset >= $0.lowerBound && offset <= $0.upperBound && UInt64(size) <= $0.upperBound - offset }) else { throw Invalid.structure }
                    let values = try sample(reader.bytes(offset, size))
                    gamma.formUnion(values.gamma)
                    gamut.formUnion(values.gamut)
                    guard gamma.count <= 128, gamut.count <= 128 else { throw Invalid.budget }
                    gammaComplete = gammaComplete && !values.gamma.isEmpty
                    gamutComplete = gamutComplete && !values.gamut.isEmpty
                    lookGamma.formUnion(values.lookGamma)
                    lookPrimaries.formUnion(values.lookPrimaries)
                    lookGammaComplete = lookGammaComplete && !values.lookGamma.isEmpty
                    lookPrimariesComplete = lookPrimariesComplete && !values.lookPrimaries.isEmpty
                    offset += UInt64(size)
                    index += 1
                }
            }
            guard index == count else { throw Invalid.structure }
            sampleCount += count
            observations += gamma.sorted().map {
                .init(origin: .canonAcquisition(track: trackIndex, complete: gammaComplete), field: .gamma, raw: $0)
            }
            observations += gamut.sorted().map {
                .init(origin: .canonAcquisition(track: trackIndex, complete: gamutComplete), field: .captureGamut, raw: $0)
            }
            observations += lookGamma.sorted().map {
                .init(origin: .canonLook(track: trackIndex, complete: lookGammaComplete), field: .lookGamma, raw: $0)
            }
            observations += lookPrimaries.sorted().map {
                .init(origin: .canonLook(track: trackIndex, complete: lookPrimariesComplete), field: .lookPrimaries, raw: $0)
            }
            guard observations.count <= 256 else { throw Invalid.budget }
        }
        return Result(observations: observations, samplesRead: sampleCount, bytesRead: reader.bytesRead)
    }

    private struct Values {
        var gamma = Set<String>()
        var gamut = Set<String>()
        var lookGamma = Set<String>()
        var lookPrimaries = Set<String>()
    }
    private static func sample(_ data: Data) throws -> Values {
        var result = Values()
        var offset = 0
        while offset < data.count {
            guard data.count - offset >= 8 else { throw Invalid.structure }
            let id = data[offset..<offset + 4].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
            let length = data[offset + 4..<offset + 8].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << ($1.offset * 8) }
            offset += 8
            guard Int(length) <= data.count - offset else { throw Invalid.structure }
            if id == 2 { try klv(Data(data[offset..<offset + Int(length)]), into: &result) }
            offset += Int(length)
        }
        return result
    }
    private static func klv(_ data: Data, into values: inout Values) throws {
        let acquisitionKey = "060e2b34025301010c0201017f010000"
        var offset = 0
        while offset < data.count {
            guard data.count - offset >= 17 else { throw Invalid.structure }
            let key = hex(data, range: offset..<offset + 16)
            offset += 16
            var length = Int(data[offset]); offset += 1
            if length & 128 != 0 {
                let width = length & 127
                guard width > 0, width <= 4, width <= data.count - offset else { throw Invalid.structure }
                length = Int(number(data, offset, width)); offset += width
            }
            guard length <= data.count - offset else { throw Invalid.structure }
            if key == acquisitionKey { try tags(Data(data[offset..<offset + length]), depth: 0, into: &values) }
            offset += length
        }
    }
    private static func tags(_ data: Data, depth: Int, into values: inout Values) throws {
        guard depth < 16 else { throw Invalid.structure }
        var offset = 0
        while offset < data.count {
            guard data.count - offset >= 4 else { throw Invalid.structure }
            let tag = number(data, offset, 2), length = Int(number(data, offset + 2, 2))
            offset += 4
            guard length <= data.count - offset else { throw Invalid.structure }
            let valueRange = offset..<offset + length
            if tag == 0x8300 { try tags(Data(data[valueRange]), depth: depth + 1, into: &values) }
            if tag == 0xe211 || tag == 0xe212 {
                guard length == 16 else { throw Invalid.structure }
                if tag == 0xe211 { values.gamma.insert(hex(data, range: valueRange)) }
                else { values.gamut.insert(hex(data, range: valueRange)) }
            } else if tag == 0xe20e || tag == 0xe20f {
                // telemetry-parser identifies these as GammaForLook and
                // ColorPrimariesForLook, both u8 enums distinct from e211/e212.
                guard length == 1 else { throw Invalid.structure }
                if tag == 0xe20e { values.lookGamma.insert(hex(data, range: valueRange)) }
                else { values.lookPrimaries.insert(hex(data, range: valueRange)) }
            }
            offset += length
        }
    }
}
