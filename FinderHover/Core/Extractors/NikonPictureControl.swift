import Foundation

/// Nikon Z8 QuickTime: moov/udta/NCDT/NCTG. Reads box headers and bounded
/// tag tables. Offsets inside PictureControlData apply only to layout 0302.
nonisolated enum NikonPictureControl {
    struct Record: Equatable {
        let name: String
        let base: String

        var observations: [VideoColorMetadata.Observation] {
            var result: [VideoColorMetadata.Observation] = [
                .init(origin: .nikonPictureControl, field: .pictureControlName, raw: name),
                .init(origin: .nikonPictureControl, field: .pictureControlBase, raw: base)
            ]
            if name == "N-LOG" && base == name {
                result.append(.init(origin: .nikonPictureControl, field: .gamma, raw: name))
            }
            return result
        }
    }

    private enum Failure: Error { case invalid }

    static func read(_ url: URL) -> Record? {
        try? scan(url)
    }

    private static func scan(_ url: URL) throws -> Record? {
        let handle = try RegularMetadataFile.open(url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        var budget = 4096
        var table: Data?
        func bytes(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
            try Task.checkCancellation()
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: count), data.count == count else { throw Failure.invalid }
            return Array(data)
        }
        func visit(_ start: UInt64, _ limit: UInt64, _ path: ArraySlice<String>) throws {
            var pos = start
            while pos < limit {
                guard budget > 0, limit - pos >= 8 else { throw Failure.invalid }
                budget -= 1
                let header = try bytes(pos, 8)
                let kind = String(decoding: header[4...], as: UTF8.self)
                var size = header.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                var prefix: UInt64 = 8
                if size == 1 {
                    guard limit - pos >= 16 else { throw Failure.invalid }
                    size = try bytes(pos + 8, 8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                    prefix = 16
                } else if size == 0 { size = limit - pos }
                guard size >= prefix, size <= limit - pos else { throw Failure.invalid }
                if kind == path.first {
                    if path.count > 1 {
                        try visit(pos + prefix, pos + size, path.dropFirst())
                    } else {
                        guard table == nil, size - prefix <= 65536 else { throw Failure.invalid }
                        table = Data(try bytes(pos + prefix, Int(size - prefix)))
                    }
                }
                pos += size
            }
        }
        try visit(0, end, ["moov", "udta", "NCDT", "NCTG"])
        return table.flatMap(decode)
    }

    static func decode(_ data: Data) -> Record? {
        let d = Array(data)
        // TIFF-format type widths used by the NCTG big-endian tag records.
        let widths = [0,1,1,2,4,8,1,1,2,4,8,4,8]
        func number(_ i: Int, _ n: Int) -> Int {
            d[i..<i+n].reduce(0) { $0 << 8 | Int($1) }
        }
        func string(_ i: Int) -> String? {
            let field = d[i..<i+20]
            let chars = field.prefix { $0 != 0 }
            guard !chars.isEmpty, chars.allSatisfy({ (32...126).contains($0) }),
                  field.dropFirst(chars.count).allSatisfy({ $0 == 0 }) else { return nil }
            return String(decoding: chars, as: UTF8.self)
        }
        var i = 0
        var record: Record?
        while i < d.count {
            guard d.count - i >= 8 else { return nil }
            let tag = number(i, 4), type = number(i+4, 2), count = number(i+6, 2)
            i += 8
            guard type > 0, type < widths.count else { return nil }
            let size = count * widths[type]
            guard size <= d.count - i else { return nil }
            if tag == 0x02000023 {
                guard record == nil, type == 7, size == 108,
                      d[i..<i+8].elementsEqual("03020302".utf8),
                      let name = string(i+8), let base = string(i+28) else { return nil }
                record = Record(name: name, base: base)
            }
            i += size
        }
        return record
    }
}
