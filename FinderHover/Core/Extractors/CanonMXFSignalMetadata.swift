import Foundation
#if FINDERHOVER_TEST_READS
import os
#endif

/// Reads SMPTE signal color properties from MXF header metadata only.
/// Primer ULs identify properties; descriptor UL payloads are the values.
nonisolated enum CanonMXFSignalMetadata {
    #if FINDERHOVER_TEST_READS
    static let didRead = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    #endif
    enum Field: String, Hashable, Sendable { case transfer, primaries, matrix }
    struct Descriptor: Sendable {
        let offset: UInt64
        /// Standard encoded-signal declaration, never capture gamma/gamut or Custom Picture.
        let provenance = "MXF picture descriptor / Signal"
        let setKey: String
        let linkedTrackID: UInt32?
        let raw: [Field: [String]]
        let normalized: [Field: [String]]
    }
    struct Result: Sendable {
        let descriptors: [Descriptor]
        let bytesRead: UInt64
        let klvCount: Int
        var conflicts: [Field] {
            Field.allCases.filter { field in Set(descriptors.flatMap { $0.raw[field] ?? [] }).count > 1 }
        }
    }
    private enum Error: Swift.Error, CustomStringConvertible {
        case malformed(file: String, line: UInt, function: String, phase: String, offset: UInt64?, condition: String)
        case limit
        var description: String {
            switch self {
            case let .malformed(file, line, function, phase, offset, condition):
                return "\(file):\(line) \(function) [\(phase)] offset=\(offset.map { String(format: "0x%llX", $0) } ?? "n/a"): \(condition)"
            case .limit: return "limit"
            }
        }
    }
    private static func malformed(_ condition: String, phase: String, offset: UInt64? = nil,
                                  file: StaticString = #fileID, line: UInt = #line,
                                  function: String = #function) -> Error {
        .malformed(file: "\(file)", line: line, function: function, phase: phase, offset: offset, condition: condition)
    }
    private static let partitions = [Data(hex: "060e2b34020501010d01020101020100")!, Data(hex: "060e2b34020501010d01020101020400")!]
    private static let primer = Data(hex: "060e2b34020501010d01020101050100")!
    private static let pictureDescriptors: Set<Data> = [
        Data(hex: "060e2b34025301010d01010101012800")!, // CDCI (fixed 2+2)
        Data(hex: "060e2b34025301010d01010101012900")!, // RGBA (fixed 2+2)
        Data(hex: "060e2b34025301010d01010101015100")!, // MPEG Video (fixed 2+2)
        Data(hex: "060e2b34021301010d01010101012800")!, // CDCI (2-byte tag + BER length)
        Data(hex: "060e2b34021301010d01010101012900")!, // RGBA (2-byte tag + BER length)
        Data(hex: "060e2b34021301010d01010101015100")!  // MPEG Video (2-byte tag + BER length)
    ]
    private static let linkedTrackIDProperty = Data(hex: "060e2b34010101050601010305000000")!
    private static let propertyUL: [UInt16: Data] = [
        0x3210: Data(hex: "060e2b34010101020401020101010200")!,
        0x3219: Data(hex: "060e2b34010101090401020101060100")!,
        0x321a: Data(hex: "060e2b34010101020401020101030100")!
    ]
    // SMPTE registration ULs, matched in full; unlisted values remain raw only.
    private static let values: [Field: [String: String]] = [
        .transfer: ["060E2B34040101010401010101020000": "SDR", "060E2B340401010D04010101010B0000": "HLG"],
        .primaries: ["060E2B34040101060401010103030000": "BT.709", "060E2B340401010D0401010103040000": "BT.2020"],
        .matrix: ["060E2B34040101010401010102020000": "ITU_R_709_2", "060E2B340401010D0401010102060000": "ITU_R_2020"]
    ]
    static func normalize(_ field: Field, _ ul: String) -> String? { values[field]?[ul.uppercased()] }
    static func read(_ url: URL, shouldCancel: @escaping () -> Bool = { false }) throws -> Result {
        let h = try RegularMetadataFile.open(url); defer { try? h.close() }
        let size = try h.seekToEnd(); var r = Reader(h: h, size: size, cancel: shouldCancel)
        let p = try r.klv(0, size); guard partitions.contains(p.key), p.value.count >= 88 else { throw malformed("partition key=\(hex(p.key)) valueSize=\(p.value.count) expected header partition key minValue=88", phase: "partition", offset: 0) }
        let head = try r.read(p.value.lowerBound, 40, shouldCancel)
        let kag = UInt64(be(head, 4, 4)), meta = be(head, 32, 8)
        guard kag > 0, kag <= 1<<20, meta > 0, meta <= 32<<20, meta <= size-p.end else { throw Error.limit }
        // ST 377-1 §7.1: the first byte counted is the primer key, after optional Fill.
        var pos = p.end
        let first = try r.klv(pos, size)
        if MXFKLV.isFill(first.key) { pos = first.end }
        guard meta <= size - pos else { throw malformed("truncated header metadata", phase: "header", offset: pos) }
        let start = pos
        let end = pos + meta
        var primerMap: [UInt16: Data] = [:]
        var descriptors: [Descriptor] = []
        while pos < end {
            if shouldCancel() { throw CancellationError() }
            let k = try r.klv(pos, end)
            r.count += 1
            guard r.count <= 65536 else { throw Error.limit }
            if pos == start && k.key != primer { throw malformed("expected primer", phase: "header", offset: pos) }
            if k.key == primer {
                guard k.value.count >= 8, k.value.count <= 128*1024 else { throw malformed("primer payload size", phase: "primer", offset: pos) }
                let b = try r.read(k.value.lowerBound, Int(k.value.count), shouldCancel)
                let n = Int(be(b,0,4)), width = Int(be(b,4,4))
                guard width == 18, n <= (b.count-8)/18, 8+n*18 == b.count else { throw malformed("primer element width/count/size mismatch n=\(n) width=\(width) bytes=\(b.count)", phase: "primer", offset: k.value.lowerBound) }
                for i in 0..<n { let at=8+i*18; let tag=UInt16(be(b,at,2))
                    let ul=b.subdata(in:at+2..<at+18); if let old=primerMap[tag], old != ul { throw malformed("conflicting primer mapping tag=0x\(String(tag,radix:16))", phase: "primer", offset: k.value.lowerBound + UInt64(at)) }; primerMap[tag]=ul
                }
            } else if pictureDescriptors.contains(k.key) {
                guard k.value.count <= 1024*1024 else { throw Error.limit }
                let usesBERLength = k.key[5] == 0x13
                var linkedTrackID: UInt32?
                var raw: [Field:[String]] = [:]; var q=k.value.lowerBound
                while q < k.value.upperBound {
                    let tag: UInt16
                    let len: UInt64
                    if usesBERLength {
                        guard k.value.upperBound - q >= 3 else { throw malformed("truncated BER local item header remaining=\(k.value.upperBound-q)", phase: "local-set", offset: q) }
                        let th = try r.read(q, 3, shouldCancel)
                        tag = UInt16(be(th, 0, 2)); q += 3
                        let first = th[2]
                        if first & 0x80 == 0 {
                            len = UInt64(first)
                        } else {
                            let c = Int(first & 0x7f)
                            guard c > 0, c <= 8, k.value.upperBound - q >= UInt64(c) else { throw malformed("invalid BER local item length count=\(c)", phase: "local-set", offset: q - 3) }
                            len = be(try r.read(q, c, shouldCancel), 0, c); q += UInt64(c)
                        }
                    } else {
                        guard k.value.upperBound-q >= 4 else { throw malformed("truncated local item header remaining=\(k.value.upperBound-q)", phase: "local-set", offset: q) }
                        let th=try r.read(q,4,shouldCancel); tag=UInt16(be(th,0,2)); len=UInt64(be(th,2,2)); q += 4
                    }
                    guard len <= k.value.upperBound-q else { throw malformed("local item length=\(len) exceeds payload remaining=\(k.value.upperBound-q) tag=0x\(String(tag,radix:16))", phase: "local-set", offset: q) }
                    let property = primerMap[tag]
                    if property == linkedTrackIDProperty {
                        guard len == 4, linkedTrackID == nil else {
                            throw malformed("invalid LinkedTrackID", phase: "descriptor", offset: q)
                        }
                        let id = try r.read(q, 4, shouldCancel)
                        linkedTrackID = UInt32(be(id, 0, 4))
                    }
                    let field: Field? = property == propertyUL[0x3210] ? .transfer : property == propertyUL[0x3219] ? .primaries : property == propertyUL[0x321a] ? .matrix : nil
                    if let field {
                        guard len == 16 else { throw malformed("color UL must be 16 bytes", phase: "descriptor", offset: q) }
                        let v=try r.read(q,16,shouldCancel); raw[field,default:[]].append(hex(v))
                    }
                    q += len
                }
                let normalized=Dictionary(uniqueKeysWithValues: raw.compactMap { field, vals in
                    let found=Array(Set(vals.compactMap { normalize(field,$0) })).sorted(); return found.isEmpty ? nil : (field,found)
                })
                descriptors.append(Descriptor(offset:pos,setKey:hex(k.key),linkedTrackID:linkedTrackID,raw:raw.mapValues { Array(Set($0)).sorted() },normalized:normalized))
                guard descriptors.count <= 256 else { throw Error.limit }
            }
            pos=k.end
        }
        guard !primerMap.isEmpty else { throw malformed("required property UL absent/mismatched in primer", phase: "primer-validation", offset: p.end) }
        return Result(descriptors:descriptors,bytesRead:r.bytes,klvCount:r.count)
    }
    private struct K { let key:Data; let value:Range<UInt64>; let end:UInt64 }
    private struct Reader {
        let h:FileHandle; let size:UInt64; let cancel: () -> Bool; var bytes:UInt64=0; var count=0
        mutating func read(_ at:UInt64,_ n:Int,_ cancel:()->Bool)throws->Data {
            if cancel() || self.cancel(){throw CancellationError()}; guard n>=0, at<=size, UInt64(n)<=size-at, bytes<=1<<20, UInt64(n)<=(1<<20)-bytes else {throw Error.limit}
            try h.seek(toOffset:at); guard let d=try h.read(upToCount:n), d.count==n else {throw CanonMXFSignalMetadata.malformed("short read requested=\(n)", phase: "read", offset: at)}; bytes+=UInt64(n)
            #if FINDERHOVER_TEST_READS
            CanonMXFSignalMetadata.didRead.withLock { $0 }?()
            #endif
            return d
        }
        mutating func klv(_ at:UInt64,_ limit:UInt64)throws->K {
            guard at<=limit, limit-at>=17 else {throw CanonMXFSignalMetadata.malformed("KLV header shorter than 17 bytes limit=0x\(String(limit,radix:16))", phase: "KLV-header", offset: at)}; let key=try read(at,16,{false}), first=try read(at+16,1,{false})[0]
            var n=UInt64(first), hdr:UInt64=17
            if first&0x80 != 0 {let c=Int(first&0x7f); guard c>0,c<=8,limit-at>=UInt64(17+c) else {throw CanonMXFSignalMetadata.malformed("invalid BER length-of-length count=\(c)", phase: "KLV-length", offset: at)}; let b=try read(at+17,c,{false}); n=b.reduce(UInt64(0)){($0<<8)|UInt64($1)}; hdr+=UInt64(c)}
            let start=at+hdr; guard start<=limit, n<=limit-start else {throw CanonMXFSignalMetadata.malformed("BER value length=\(n) exceeds limit=0x\(String(limit,radix:16))", phase: "KLV-length", offset: at)}; return K(key:key,value:start..<start+n,end:start+n)
        }
    }
    private static func be(_ d:Data,_ i:Int,_ n:Int)->UInt64 { d[i..<i+n].reduce(0){($0<<8)|UInt64($1)} }
    private static func hex(_ d:Data)->String { d.map{String(format:"%02X",$0)}.joined() }
}
private extension Data { nonisolated init?(hex:String){var d=Data(); var i=hex.startIndex; while i<hex.endIndex {let j=hex.index(i,offsetBy:2); guard let b=UInt8(hex[i..<j],radix:16) else{return nil}; d.append(b); i=j}; self=d} }
private extension CanonMXFSignalMetadata.Field { nonisolated static var allCases:[Self]{[.transfer,.primaries,.matrix]} }
