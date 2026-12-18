import Foundation

/// Reads the clip-level capture color labels from an ARRI RDD 55 MXF header.
/// It walks only the declared header metadata KLV region and never enters essence.
nonisolated enum ARRIMXFColorEncoding {
    struct Record: Sendable {
        let localSetOffset: UInt64
        let gammaValues: [String]
        let gamutValues: [String]

        var observations: [VideoColorMetadata.Observation] {
            let origin = VideoColorMetadata.Origin.arriMXF(localSetOffset: localSetOffset)
            return gammaValues.map {
                VideoColorMetadata.Observation(origin: origin, field: .gamma, raw: $0)
            } + gamutValues.map {
                VideoColorMetadata.Observation(origin: origin, field: .captureGamut, raw: $0)
            }
        }
    }

    struct Result {
        let records: [Record]
        let bytesRead: UInt64
        let klvCount: Int

        var gammaValues: [String] { Array(Set(records.flatMap(\.gammaValues))).sorted() }
        var gamutValues: [String] { Array(Set(records.flatMap(\.gamutValues))).sorted() }
    }

    private enum Failure: Error { case malformed }

    private static let partitionPackKeys: Set<Data> = [
        Data(hex: "060e2b34020501010d01020101020100")!,
        Data(hex: "060e2b34020501010d01020101020400")!
    ]
    private static let primerPackKey = Data(hex: "060e2b34020501010d01020101050100")!
    private static let pictureDescriptorKeys: Set<Data> = [
        Data(hex: "060e2b34025301010d01010101012800")!,
        Data(hex: "060e2b34025301010d01010101012900")!
    ]

    // SMPTE ST 377-1 primer mappings used by ExifTool/MediaInfo for these
    // registered local tags. The values are RDD 55 color-encoding ULs below.
    private static let captureGammaItemUL = Data(hex: "060e2b34010101020401020101010200")!
    private static let colorPrimariesItemUL = Data(hex: "060e2b34010101090401020101060100")!
    private static let logC4UL = Data(hex: "060e2b340401010d0e17010204020000")!
    private static let awg4UL = Data(hex: "060e2b340401010d0e17010203020000")!

    static func read(_ url: URL) throws -> Result {
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        var reader = Reader(file: file, fileSize: end)

        let partition = try reader.klv(at: 0, limit: end)
        guard partitionPackKeys.contains(partition.key), partition.value.count >= 88 else { throw Failure.malformed }
        let partitionFields = try reader.bytes(at: partition.value.lowerBound, count: 40)
        let kagSize = UInt64(Self.uint32(partitionFields[4..<8]))
        let headerMetadataSize = Self.uint64(partitionFields[32..<40])
        // A malformed or unusual header must not turn a hover lookup into a scan
        // through essence. Standard RDD 55 metadata used here is far below 32 MiB.
        guard headerMetadataSize > 0, headerMetadataSize <= 32 * 1024 * 1024,
              kagSize > 0, kagSize <= 1024 * 1024,
              headerMetadataSize <= end - partition.end else { throw Failure.malformed }
        var cursor = partition.end
        let first = try reader.klv(at: cursor, limit: end)
        if MXFKLV.isFill(first.key) { cursor = first.end }
        guard headerMetadataSize <= end - cursor else { throw Failure.malformed }
        let primerStart = cursor
        let headerEnd = cursor + headerMetadataSize

        var gammaTagUL: Data?
        var primariesTagUL: Data?
        var records: [Record] = []

        while cursor < headerEnd {
            let item = try reader.klv(at: cursor, limit: headerEnd)
            reader.klvCount += 1
            guard reader.klvCount <= 65_536 else { throw Failure.malformed }
            if cursor == primerStart && item.key != primerPackKey {
                return Result(records: [], bytesRead: reader.bytesRead, klvCount: reader.klvCount)
            }
            if item.key == primerPackKey {
                let size = item.value.count
                guard size >= 8, size <= 128 * 1024 else { throw Failure.malformed }
                let prefix = try reader.bytes(at: item.value.lowerBound, count: 8)
                let count = Int(Self.uint32(prefix[0..<4]))
                let elementSize = Int(Self.uint32(prefix[4..<8]))
                guard elementSize == 18, count <= 65_536,
                      count <= (size - 8) / elementSize,
                      8 + count * elementSize == size else { throw Failure.malformed }
                var offset = item.value.lowerBound + 8
                for _ in 0..<count {
                    let tagBytes = try reader.bytes(at: offset, count: 2)
                    let tag = UInt16(tagBytes[0]) << 8 | UInt16(tagBytes[1])
                    if tag == 0x3210 || tag == 0x3219 {
                        let ul = try reader.bytes(at: offset + 2, count: 16)
                        if tag == 0x3210 {
                            if let previous = gammaTagUL, previous != ul { throw Failure.malformed }
                            gammaTagUL = ul
                        } else {
                            if let previous = primariesTagUL, previous != ul { throw Failure.malformed }
                            primariesTagUL = ul
                        }
                    }
                    offset += 18
                }
            } else if pictureDescriptorKeys.contains(item.key) {
                // Large sets may contain 3D LUT data. Skip their payloads; color
                // labels are expected in small capture metadata sets elsewhere.
                if item.value.count <= 1024 * 1024,
                   gammaTagUL != nil || primariesTagUL != nil {
                    var offset = item.value.lowerBound
                    var localGamma = Set<String>()
                    var localGamut = Set<String>()
                    while offset < item.value.upperBound {
                        guard item.value.upperBound - offset >= 4 else { throw Failure.malformed }
                        let header = try reader.bytes(at: offset, count: 4)
                        let tag = UInt16(header[0]) << 8 | UInt16(header[1])
                        let length = UInt64(UInt16(header[2]) << 8 | UInt16(header[3]))
                        offset += 4
                        guard length <= item.value.upperBound - offset else { throw Failure.malformed }

                        if length == 16, (tag == 0x3210 && gammaTagUL == captureGammaItemUL) ||
                            (tag == 0x3219 && primariesTagUL == colorPrimariesItemUL) {
                            let value = try reader.bytes(at: offset, count: 16)
                            let hex = Self.hex(value)
                            if tag == 0x3210, value.prefix(13) == logC4UL.prefix(13) { localGamma.insert(hex) }
                            if tag == 0x3219, value.prefix(13) == awg4UL.prefix(13) { localGamut.insert(hex) }
                        }
                        offset += length
                    }
                    if !localGamma.isEmpty || !localGamut.isEmpty {
                        records.append(Record(localSetOffset: cursor,
                                              gammaValues: localGamma.sorted(),
                                              gamutValues: localGamut.sorted()))
                    }
                }
            }
            cursor = item.end
        }

        return Result(records: records, bytesRead: reader.bytesRead, klvCount: reader.klvCount)
    }

    static func normalizedGamma(_ raw: String) -> String? {
        raw.caseInsensitiveCompare(hex(logC4UL)) == .orderedSame ? VideoLogProfile.arriLogC4.rawValue : nil
    }

    static func normalizedGamut(_ raw: String) -> String? {
        raw.caseInsensitiveCompare(hex(awg4UL)) == .orderedSame ? VideoColorGamut.arriWideGamut4.rawValue : nil
    }

    private struct KLV {
        let key: Data
        let value: Range<UInt64>
        let end: UInt64
    }

    private struct Reader {
        let file: FileHandle
        let fileSize: UInt64
        var bytesRead: UInt64 = 0
        var klvCount = 0

        mutating func bytes(at offset: UInt64, count: Int) throws -> Data {
            try Task.checkCancellation()
            guard count >= 0, offset <= fileSize, UInt64(count) <= fileSize - offset,
                  bytesRead <= 1024 * 1024, UInt64(count) <= 1024 * 1024 - bytesRead else {
                throw Failure.malformed
            }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: count), data.count == count else { throw Failure.malformed }
            bytesRead += UInt64(count)
            return data
        }

        mutating func klv(at offset: UInt64, limit: UInt64) throws -> KLV {
            guard offset <= limit, limit - offset >= 17 else { throw Failure.malformed }
            let key = try bytes(at: offset, count: 16)
            let firstLengthByte = try bytes(at: offset + 16, count: 1)[0]
            var length: UInt64
            var lengthBytes: UInt64 = 1
            if firstLengthByte & 0x80 == 0 {
                length = UInt64(firstLengthByte)
            } else {
                let count = Int(firstLengthByte & 0x7f)
                guard count > 0, count <= 8, limit - offset >= UInt64(17 + count) else { throw Failure.malformed }
                let encoded = try bytes(at: offset + 17, count: count)
                length = encoded.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                lengthBytes += UInt64(count)
            }
            let valueStart = offset + 16 + lengthBytes
            guard valueStart <= limit, length <= limit - valueStart else { throw Failure.malformed }
            return KLV(key: key, value: valueStart..<(valueStart + length), end: valueStart + length)
        }
    }

    private static func uint32(_ bytes: Data.SubSequence) -> UInt32 {
        bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func uint64(_ bytes: Data.SubSequence) -> UInt64 {
        bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }
}

private extension Data {
    nonisolated init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var output = Data(capacity: hex.count / 2)
        var cursor = hex.startIndex
        while cursor < hex.endIndex {
            let next = hex.index(cursor, offsetBy: 2)
            guard let byte = UInt8(hex[cursor..<next], radix: 16) else { return nil }
            output.append(byte)
            cursor = next
        }
        self = output
    }
}

/// ST 377-1 §6.3.3 exempts only the registry-version byte of the Fill key.
nonisolated enum MXFKLV {
    private static let fill = Data(hex: "060e2b34010101020301021001000000")!

    static func isFill(_ key: Data) -> Bool {
        key.count == fill.count && key.prefix(7) == fill.prefix(7) && key.suffix(8) == fill.suffix(8)
    }
}
