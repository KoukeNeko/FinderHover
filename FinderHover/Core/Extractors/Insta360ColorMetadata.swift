import Foundation

/// Independent metadata-only reader. Wire facts: telemetry-parser
/// 7ab3b3d81b0def1ad849d3870470e2cb5bf89321 (MIT OR Apache-2.0).
/// No generated source or external implementation is included.
nonisolated enum Insta360ColorMetadata {
    struct Observation: Sendable {
        let field: String
        let path: [Int]
        let bytes: Data
        let text: String?
        let number: UInt64?
        let offset: UInt64
        let recordOffset: UInt64
        var normalized: String? {
            // Some camera strings are NUL padded. Keep the original bytes and
            // decoded text untouched; remove only terminal NULs for lookup.
            var normalizedText = text
            while normalizedText?.last == "\0" { normalizedText?.removeLast() }
            switch field {
            case "gamma_mode": return ["I_Log": "I-Log", "standard": "Standard"][normalizedText ?? ""]
            case "ColorMode": return [1: "Standard", 2: "I-Log", 3: "Dolby"][number ?? 0]
            case "VideoColorSpace": return [1: "BT.709", 2: "Display P3", 3: "BT.2020 HLG", 4: "Dolby Vision 8.4"][number ?? 0]
            default: return nil
            }
        }
    }
    struct Result: Sendable {
        var recognized = false
        var version: UInt32?
        var indexed = false
        var complete = false
        var observations: [Observation] = []
        var failure: String?
        var bytesRead = 0
        /// Any disagreement, including diagnostic fields such as firmware or
        /// VideoColorSpace. This is diagnostic and does not gate Capture mode.
        var conflicting: Bool {
            if captureConflicting { return true }
            for field in Set(observations.map(\.field)) {
                if Set(observations.filter { $0.field == field }.map(\.bytes)).count > 1 { return true }
            }
            return false
        }
        /// Conflicts among the two Capture declarations only. Other fields are
        /// retained and reported by `conflicting`, but cannot veto this result.
        var captureConflicting: Bool {
            let captureFields = ["gamma_mode", "ColorMode"]
            let declarations = observations.filter { captureFields.contains($0.field) }
            if Set(declarations.compactMap(\.normalized)).count > 1 { return true }
            for field in captureFields {
                let values = declarations.filter { $0.field == field }
                let keys = values.map { $0.normalized.map { "normalized:\($0)" } ?? "raw:\($0.bytes.map { String(format: "%02x", $0) }.joined())" }
                if Set(keys).count > 1 { return true }
            }
            return false
        }
        /// Camera color-mode declarations only. VideoColorSpace is retained
        /// separately; it neither supplies acquisition gamut nor proves Dolby HDR.
        var consensusMode: String? {
            let colors = observations.filter { ["gamma_mode", "ColorMode"].contains($0.field) }
            guard complete, !captureConflicting, !colors.isEmpty,
                  colors.allSatisfy({ $0.normalized != nil }),
                  Set(colors.compactMap(\.normalized)).count == 1 else { return nil }
            return colors.first?.normalized
        }
    }
    struct Limits {
        var bytes = 1024 * 1024
        var metadataBytes = 256 * 1024
        var records = 256
        var fields = 16384
    }
    private enum Invalid: Error { case footer, version, bounds, index, overlap, duplicate, format, budget, protobuf }
    private struct Record { let id: UInt8; let format: UInt8; let range: Range<UInt64> }
    private struct Reader {
        let file: FileHandle
        let size: UInt64
        let cancel: () -> Bool
        let limits: Limits
        var count = 0
        var fields = 0
        mutating func read(_ offset: UInt64, _ n: Int) throws -> Data {
            if cancel() { throw CancellationError() }
            guard n >= 0, offset <= size, UInt64(n) <= size - offset else { throw Invalid.bounds }
            guard n <= limits.bytes - count else { throw Invalid.budget }
            try file.seek(toOffset: offset)
            guard let d = try file.read(upToCount: n), d.count == n else { throw Invalid.bounds }
            count += n
            return d
        }
    }
    private static func le(_ d: Data, _ i: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(d[i + $1]) << ($1 * 8) }
    }
    static func read(_ url: URL, limits: Limits = .init(), shouldCancel: @escaping () -> Bool = { Task.isCancelled }) throws -> Result {
        if shouldCancel() { throw CancellationError() }
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        var r = Reader(file: file, size: try file.seekToEnd(), cancel: shouldCancel, limits: limits)
        var result = Result()
        do {
            guard r.size >= 72 else { return result }
            let footer = try r.read(r.size - 72, 72)
            guard footer.suffix(32) == Data("8db42d694ccc418790edff439fe026bf".utf8) else {
                result.bytesRead = r.count; return result
            }
            result.recognized = true
            let size = UInt64(le(footer, 32)), version = le(footer, 36)
            result.version = version
            guard size >= 72, size <= r.size else { throw Invalid.footer }
            // Version 3 is evidenced on X5. Other versions are retained but not
            // interpreted until their record layout is independently checked.
            guard version == 3 else { throw Invalid.version }
            let start = r.size - size, end = r.size - 72
            var records: [Record] = []
            if end > start {
                guard end - start >= 6 else { throw Invalid.bounds }
                let last = try r.read(end - 6, 6), n = UInt64(le(last, 2))
                guard n <= end - 6 - start else { throw Invalid.bounds }
                if last[1] == 0 {
                    result.indexed = true
                    guard last[0] == 0, n % 10 == 0, n / 10 <= UInt64(max(0, limits.records)) else { throw Invalid.index }
                    let tableStart = end - 6 - n
                    let table = try r.read(tableStart, Int(n))
                    var ids = Set<UInt8>()
                    for i in stride(from: 0, to: table.count, by: 10) {
                        if shouldCancel() { throw CancellationError() }
                        let id = table[i]
                        if id == 0 { continue }
                        guard ids.insert(id).inserted else { throw Invalid.duplicate }
                        let offset = UInt64(le(table, i + 6)), length = UInt64(le(table, i + 2))
                        guard offset <= tableStart - start, length <= tableStart - start - offset else { throw Invalid.bounds }
                        records.append(Record(id: id, format: table[i + 1], range: start + offset..<start + offset + length))
                    }
                    let sorted = records.sorted { $0.range.lowerBound < $1.range.lowerBound }
                    for i in sorted.indices.dropFirst() {
                        guard sorted[i - 1].range.upperBound <= sorted[i].range.lowerBound else { throw Invalid.overlap }
                    }
                } else {
                    var cursor = end
                    while cursor > start {
                        guard records.count < limits.records, cursor - start >= 6 else { throw Invalid.budget }
                        let d = try r.read(cursor - 6, 6), n = UInt64(le(d, 2))
                        guard n <= cursor - 6 - start else { throw Invalid.bounds }
                        let record = Record(id: d[1], format: d[0], range: cursor - 6 - n..<cursor - 6)
                        // Decode immediately to preserve observations if an older
                        // descriptor is subsequently found truncated or malformed.
                        if record.id == 1 { try metadata(record, result: &result, reader: &r) }
                        cursor = record.range.lowerBound
                        records.append(record)
                    }
                }
            }
            if result.indexed {
                for record in records where record.id == 1 { try metadata(record, result: &result, reader: &r) }
            }
            result.complete = true
        } catch is CancellationError { throw CancellationError() }
        catch { result.failure = String(describing: error) }
        if shouldCancel() { throw CancellationError() }
        result.bytesRead = r.count
        return result
    }
    private static func metadata(_ record: Record, result: inout Result, reader r: inout Reader) throws {
        guard record.format == 1 else { throw Invalid.format }
        guard record.range.count <= r.limits.metadataBytes else { throw Invalid.budget }
        let data = try r.read(record.range.lowerBound, record.range.count)
        func walk(_ range: Range<Int>, nested: Bool) throws {
            var i = range.lowerBound
            func vi() throws -> UInt64 {
                var n: UInt64 = 0
                for shift in 0..<10 {
                    guard i < range.upperBound else { throw Invalid.protobuf }
                    let b = data[i]; i += 1
                    guard shift != 9 || b <= 1 else { throw Invalid.protobuf }
                    n |= UInt64(b & 127) << (shift * 7)
                    if b & 128 == 0 { return n }
                }
                throw Invalid.protobuf
            }
            while i < range.upperBound {
                if r.cancel() { throw CancellationError() }
                guard r.fields < r.limits.fields else { throw Invalid.budget }; r.fields += 1
                let key = try vi(), tag = key >> 3, wire = key & 7
                guard tag > 0, tag <= 0x1fffffff else { throw Invalid.protobuf }
                var begin = i, value: UInt64?
                switch wire {
                case 0: value = try vi()
                case 1, 5:
                    let n = wire == 1 ? 8 : 4
                    guard n <= range.upperBound - i else { throw Invalid.protobuf }; i += n
                case 2:
                    let n = try vi(); begin = i
                    guard n <= UInt64(range.upperBound - i) else { throw Invalid.protobuf }; i += Int(n)
                default: throw Invalid.protobuf
                }
                if !nested && tag == 212 {
                    guard wire == 2 else { throw Invalid.protobuf }
                    try walk(begin..<i, nested: true)
                }
                let field = nested ? (tag == 8 ? "ColorMode" : nil) : [UInt64(2): "camera_type", 3: "fw_version", 22: "gamma_mode", 205: "VideoColorSpace"][tag]
                if let field {
                    let textField = ["camera_type", "fw_version", "gamma_mode"].contains(field)
                    guard textField ? wire == 2 : wire == 0 else { throw Invalid.protobuf }
                    let raw = data.subdata(in: begin..<i)
                    let text = textField ? String(data: raw, encoding: .utf8) : nil
                    guard !textField || (raw.count <= 128 && text != nil) else { throw Invalid.protobuf }
                    result.observations.append(.init(field: field, path: nested ? [212, 8] : [Int(tag)], bytes: raw,
                        text: text, number: value, offset: record.range.lowerBound + UInt64(begin), recordOffset: record.range.lowerBound))
                }
            }
        }
        try walk(0..<data.count, nested: false)
    }
}
