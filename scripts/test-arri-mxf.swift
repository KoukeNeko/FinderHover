import Foundation

@main struct ARRIMXFColorEncodingTests {
    static let gammaTagUL = Data(hex: "060e2b34010101020401020101010200")
    static let primariesTagUL = Data(hex: "060e2b34010101090401020101060100")
    static let logC4UL = Data(hex: "060e2b340401010d0e17010204020000")
    static let awg4UL = Data(hex: "060e2b340401010d0e17010203020000")
    static let unknownUL = Data(hex: "060e2b340401010d0e17010204ff0000")
    static let logC3UL = Data(hex: "060e2b340401010d0e17010204010000")
    static let awg3UL = Data(hex: "060e2b340401010d0e17010203010000")
    static let localSetKey = Data(hex: "060e2b34025301010d01010101012800")

    static func u16(_ n: Int) -> Data { Data([UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]) }
    static func u32(_ n: Int) -> Data { Data([UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]) }
    static func u64(_ n: UInt64) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
    static func klv(_ key: Data, _ value: Data) -> Data {
        precondition(key.count == 16)
        let length = value.count
        if length < 128 { return key + Data([UInt8(length)]) + value }
        let bytes = max(1, (length.bitWidth + 7) / 8)
        let encoded = (0..<bytes).reversed().map { UInt8((length >> ($0 * 8)) & 0xff) }
        return key + Data([0x80 | UInt8(bytes)]) + Data(encoded) + value
    }
    static func localSet(_ values: [(UInt16, Data)]) -> Data {
        var body = Data()
        for (tag, value) in values { body += u16(Int(tag)) + u16(value.count) + value }
        return klv(localSetKey, body)
    }
    static func primer() -> Data {
        let entries = u16(0x3210) + gammaTagUL + u16(0x3219) + primariesTagUL
        return klv(Data(hex: "060e2b34020501010d01020101050100"), u32(2) + u32(18) + entries)
    }
    static func fixture(gamma: [Data] = [], gamut: [Data] = [], includePrimer: Bool = true,
                        separateRecords: Bool = false, fillVersion: UInt8 = 2, invalidFill: Bool = false, shortHeader: Bool = false) -> Data {
        var metadata = Data()
        if includePrimer { metadata += primer() }
        if separateRecords {
            metadata += gamma.map { localSet([(0x3210, $0)]) }.reduce(Data(), +)
            metadata += gamut.map { localSet([(0x3219, $0)]) }.reduce(Data(), +)
        } else if gamma.count > 1 || gamut.count > 1 {
            let fields = gamma.map { (UInt16(0x3210), $0) } + gamut.map { (UInt16(0x3219), $0) }
            metadata += localSet(fields)
        } else {
            for value in zipLongest(gamma, gamut) {
                var fields: [(UInt16, Data)] = []
                if let g = value.0 { fields.append((0x3210, g)) }
                if let p = value.1 { fields.append((0x3219, p)) }
                metadata += localSet(fields)
            }
        }
        var fillKey = Data(hex: "060e2b34010101020301021001000000")
        fillKey[7] = fillVersion
        metadata += klv(fillKey, Data(repeating: 0, count: 15))
        if invalidFill { fillKey[8] ^= 1 }
        var pack = Data()
        pack += u16(1) + u16(3) + u32(512)
        pack += u64(0) + u64(0) + u64(0) + u64(UInt64(metadata.count - (shortHeader ? 1 : 0))) + u64(0)
        pack += u32(0) + u64(0) + u32(0)
        pack += Data(hex: "060e2b34040101010d01020101010900")
        pack += u32(0) + u32(0)
        precondition(pack.count == 88)
        return klv(Data(hex: "060e2b34020501010d01020101020100"), pack) + klv(fillKey, Data(repeating: 0, count: 15)) + metadata
    }
    static func zipLongest(_ a: [Data], _ b: [Data]) -> [(Data?, Data?)] {
        (0..<max(a.count, b.count)).map { ($0 < a.count ? a[$0] : nil, $0 < b.count ? b[$0] : nil) }
    }
    static func file(_ bytes: Data, _ url: URL) throws { try bytes.write(to: url) }
    static func hex(_ data: Data?) -> String? { data?.map { String(format: "%02X", $0) }.joined() }

    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mxf")
        defer { try? FileManager.default.removeItem(at: temp) }

        try file(fixture(gamma: [logC4UL], gamut: [awg4UL]), temp)
        var result = try ARRIMXFColorEncoding.read(temp)
        precondition(result.gammaValues == [hex(logC4UL)!] && result.gamutValues == [hex(awg4UL)!])
        let extracted = await MediaExtractor.extractVideoMetadata(from: temp)
        precondition(extracted?.colorMetadata?.presentationValue(.gamma) == "Log C4")
        precondition(extracted?.colorMetadata?.presentationValue(.captureGamut) == "ARRI Wide Gamut 4")
        precondition(extracted?.resolution == nil && extracted?.codec == nil && extracted?.videoTracks == nil)

        for version: UInt8 in [2, 1, 0x7f] {
            let padded = fixture(gamma: [logC4UL], fillVersion: version)
            try file(padded, temp)
            result = try ARRIMXFColorEncoding.read(temp)
            precondition(result.gammaValues == [hex(logC4UL)!])
            try file(Data(padded.dropLast()), temp)
            precondition((try? ARRIMXFColorEncoding.read(temp)) == nil)
            try file(fixture(gamma: [logC4UL], fillVersion: version, shortHeader: true), temp)
            precondition((try? ARRIMXFColorEncoding.read(temp)) == nil)
        }
        try file(fixture(gamma: [logC4UL], invalidFill: true), temp)
        result = try ARRIMXFColorEncoding.read(temp)
        precondition(result.records.isEmpty)

        // Separate records are retained but not combined into one clip summary.
        try file(fixture(gamma: [logC4UL], gamut: [awg4UL], separateRecords: true), temp)
        result = try ARRIMXFColorEncoding.read(temp)
        precondition(result.records.count == 2)
        let separate = await MediaExtractor.extractVideoMetadata(from: temp)
        precondition(separate?.colorMetadata?.observations.filter { if case .arriMXF = $0.origin { true } else { false } }.count == 2)
        precondition(separate?.colorMetadata?.presentationValue(.gamma) == nil)
        precondition(separate?.colorMetadata?.presentationValue(.captureGamut) == nil)

        // Unknown values stay raw and are not normalized. A missing field stays absent.
        try file(fixture(gamma: [unknownUL]), temp)
        result = try ARRIMXFColorEncoding.read(temp)
        precondition(result.gammaValues == [hex(unknownUL)!] && result.gamutValues.isEmpty)
        let unknown = await MediaExtractor.extractVideoMetadata(from: temp)
        precondition(unknown?.colorMetadata?.state(.gamma) == .unrecognized)
        precondition(unknown?.colorMetadata?.presentationValue(.gamma) == hex(unknownUL))
        precondition(unknown?.colorMetadata?.presentationValue(.captureGamut) == nil)

        // This implementation is intentionally exact to LogC4/AWG4. It does
        // not relabel other RDD 55 encodings as the requested profiles.
        try file(fixture(gamma: [logC3UL], gamut: [awg3UL]), temp)
        let olderEncoding = try ARRIMXFColorEncoding.read(temp)
        precondition(olderEncoding.gammaValues == [hex(logC3UL)!])
        precondition(olderEncoding.gamutValues == [hex(awg3UL)!])
        precondition(ARRIMXFColorEncoding.normalizedGamma(hex(logC3UL)!) == nil)
        precondition(ARRIMXFColorEncoding.normalizedGamut(hex(awg3UL)!) == nil)

        // Repeated conflicting declarations are preserved; no single class wins.
        try file(fixture(gamma: [logC4UL, unknownUL], gamut: [awg4UL]), temp)
        result = try ARRIMXFColorEncoding.read(temp)
        precondition(result.gammaValues.count == 2 && result.gamutValues == [hex(awg4UL)!])
        let conflict = await MediaExtractor.extractVideoMetadata(from: temp)
        precondition(conflict?.colorMetadata?.state(.gamma) == .conflict)
        precondition(conflict?.colorMetadata?.gamma?.classification == nil)

        // Missing primer/metadata, truncated KLV data and invalid MXF headers.
        try file(fixture(gamma: [logC4UL], includePrimer: false), temp)
        let noPrimer = try ARRIMXFColorEncoding.read(temp)
        precondition(noPrimer.gammaValues.isEmpty && noPrimer.gamutValues.isEmpty)
        try file(fixture(), temp)
        let empty = try ARRIMXFColorEncoding.read(temp)
        precondition(empty.gammaValues.isEmpty && empty.gamutValues.isEmpty)
        let emptyVideo = await MediaExtractor.extractVideoMetadata(from: temp)
        precondition(emptyVideo == nil)
        let malformed = fixture(gamma: [logC4UL]).dropLast()
        try file(Data(malformed), temp)
        precondition((try? ARRIMXFColorEncoding.read(temp)) == nil)
        try file(Data([0, 0, 0, 0]), temp)
        precondition((try? ARRIMXFColorEncoding.read(temp)) == nil)

        // Sparse essence-like tail is excluded by the partition HeaderByteCount.
        try file(fixture(gamma: [logC4UL], gamut: [awg4UL]), temp)
        let handle = try FileHandle(forWritingTo: temp)
        try handle.seek(toOffset: 100 * 1024 * 1024)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        result = try ARRIMXFColorEncoding.read(temp)
        precondition(result.gammaValues == [hex(logC4UL)!] && result.bytesRead < 4096)

        let originals = Array(CommandLine.arguments.dropFirst())
        precondition(originals.count <= 1)
        if let path = originals.first {
            let original = URL(fileURLWithPath: path)
            let started = ContinuousClock.now
            let actual = try ARRIMXFColorEncoding.read(original)
            let elapsed = started.duration(to: .now)
            precondition(actual.gammaValues == [hex(logC4UL)!])
            precondition(actual.gamutValues == [hex(awg4UL)!])
            let video = await MediaExtractor.extractVideoMetadata(from: original)
            precondition(video?.colorMetadata?.presentationValue(.gamma) == "Log C4")
            precondition(video?.colorMetadata?.presentationValue(.captureGamut) == "ARRI Wide Gamut 4")
            guard case .arriMXF = video?.colorMetadata?.values(.gamma).first?.origin else {
                preconditionFailure("ARRI MXF source provenance missing")
            }
            precondition(video?.colorMetadata?.values(.gamma).first?.raw == hex(logC4UL))
            precondition(video?.colorMetadata?.values(.captureGamut).first?.raw == hex(awg4UL))
            print("ALEXA 35", actual.gammaValues, actual.gamutValues,
                  "bytes", actual.bytesRead, "KLV", actual.klvCount, "time", elapsed,
                  "tracks", video?.videoTracks as Any, "codec", video?.codec as Any)
        }
        print("ARRI MXF checks passed")
    }
}

private extension Data {
    init(hex: String) {
        var output = Data(capacity: hex.count / 2)
        var cursor = hex.startIndex
        while cursor < hex.endIndex {
            let next = hex.index(cursor, offsetBy: 2)
            output.append(UInt8(hex[cursor..<next], radix: 16)!)
            cursor = next
        }
        self = output
    }
}
