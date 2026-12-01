// Read-only ISO BMFF/MP4 parser for Sony non-real-time metadata XML.

import Foundation

nonisolated private let maximumDepth = 32
nonisolated private let maximumBoxes = 50_000
nonisolated private let maximumXMLBytes: UInt64 = 1 * 1024 * 1024
nonisolated private let maximumTotalXMLBytes: UInt64 = 4 * 1024 * 1024
nonisolated private let maximumXMLBoxes = 32

nonisolated private struct MP4Box {
    let type: String
    let start: UInt64
    let size: UInt64
    let headerSize: UInt64
    let children: [MP4Box]

    var end: UInt64 { start + size }
    var payloadStart: UInt64 { start + headerSize }
}

nonisolated private enum ParseFailure: Error, CustomStringConvertible {
    case invalid(String)

    var description: String {
        switch self { case .invalid(let message): return message }
    }
}

nonisolated private final class MP4Reader {
    private let handle: FileHandle
    let fileSize: UInt64
    private(set) var boxCount = 0
    private(set) var bytesRead: UInt64 = 0

    init(url: URL) throws {
        handle = try RegularMetadataFile.open(url)
        fileSize = try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    func bytes(at offset: UInt64, count: Int) throws -> Data {
        try Task.checkCancellation()
        guard count >= 0,
              offset <= fileSize,
              UInt64(count) <= fileSize - offset else {
            throw ParseFailure.invalid("Read outside file bounds at offset 0x\(String(offset, radix: 16))")
        }
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else {
            throw ParseFailure.invalid("Short read at offset 0x\(String(offset, radix: 16))")
        }
        bytesRead += UInt64(data.count)
        return data
    }

    func uint32(at offset: UInt64) throws -> UInt32 {
        let data = try bytes(at: offset, count: 4)
        return data.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    func uint64(at offset: UInt64) throws -> UInt64 {
        let data = try bytes(at: offset, count: 8)
        return data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    func fourCC(at offset: UInt64) throws -> String {
        let data = try bytes(at: offset, count: 4)
        guard data.allSatisfy({ (0x20...0x7e).contains($0) }),
              let text = String(bytes: data, encoding: .ascii) else {
            return "0x" + data.map { String(format: "%02X", $0) }.joined()
        }
        return text
    }

    func parseBoxes(from start: UInt64, to limit: UInt64, depth: Int = 0) throws -> [MP4Box] {
        guard depth <= maximumDepth else {
            throw ParseFailure.invalid("Box nesting exceeds safety limit (\(maximumDepth))")
        }
        guard start <= limit, limit <= fileSize else {
            throw ParseFailure.invalid("Invalid parent range [0x\(String(start, radix: 16)), 0x\(String(limit, radix: 16)))")
        }

        var result: [MP4Box] = []
        var cursor = start
        while cursor < limit {
            guard limit - cursor >= 8 else {
                throw ParseFailure.invalid("Trailing \(limit - cursor) byte(s) cannot form a box header at 0x\(String(cursor, radix: 16))")
            }
            boxCount += 1
            guard boxCount <= maximumBoxes else {
                throw ParseFailure.invalid("Box count exceeds safety limit (\(maximumBoxes))")
            }

            let baseHeader = try bytes(at: cursor, count: 8)
            let size32 = baseHeader.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let typeBytes = Data(baseHeader.suffix(4))
            let type = Self.safeFourCC(typeBytes)
            var headerSize: UInt64 = 8
            var boxSize = UInt64(size32)

            if size32 == 1 {
                guard limit - cursor >= 16 else {
                    throw ParseFailure.invalid("Truncated extended-size header for '\(type)' at 0x\(String(cursor, radix: 16))")
                }
                boxSize = try uint64(at: cursor + 8)
                headerSize = 16
            } else if size32 == 0 {
                boxSize = limit - cursor
            }
            if type == "uuid" { headerSize += 16 }

            guard boxSize >= headerSize else {
                throw ParseFailure.invalid("Box '\(type)' size \(boxSize) is smaller than header \(headerSize) at 0x\(String(cursor, radix: 16))")
            }
            let (boxEnd, overflow) = cursor.addingReportingOverflow(boxSize)
            guard !overflow, boxEnd <= limit else {
                throw ParseFailure.invalid("Box '\(type)' at 0x\(String(cursor, radix: 16)) exceeds its parent/file bounds")
            }

            let boxChildren = try children(of: type, payloadStart: cursor + headerSize, end: boxEnd, depth: depth + 1)
            result.append(MP4Box(type: type, start: cursor, size: boxSize, headerSize: headerSize, children: boxChildren))
            cursor = boxEnd
        }
        return result
    }

    private func children(of type: String, payloadStart: UInt64, end: UInt64, depth: Int) throws -> [MP4Box] {
        let childStart: UInt64
        switch type {
        case "meta":
            // ISO BMFF FullBox version/flags prefix.
            guard end - payloadStart >= 4 else { throw ParseFailure.invalid("Truncated FullBox prefix in meta") }
            childStart = payloadStart + 4
        case "stsd", "dref":
            // FullBox prefix plus entry_count.
            guard end - payloadStart >= 8 else { throw ParseFailure.invalid("Truncated entry table in \(type)") }
            childStart = payloadStart + 8
        case "iinf":
            guard end - payloadStart >= 6 else { throw ParseFailure.invalid("Truncated item-info header") }
            let version = try bytes(at: payloadStart, count: 1)[0]
            childStart = payloadStart + (version == 0 ? 6 : 8)
            guard childStart <= end else { throw ParseFailure.invalid("Truncated item-info entry count") }
        case "moov", "trak", "mdia", "minf", "stbl", "edts", "dinf", "udta", "ilst":
            childStart = payloadStart
        default:
            return [] // Unknown and media-data boxes remain opaque.
        }
        return try parseBoxes(from: childStart, to: end, depth: depth)
    }

    private static func safeFourCC(_ data: Data) -> String {
        guard data.count == 4, data.allSatisfy({ (0x20...0x7e).contains($0) }),
              let text = String(bytes: data, encoding: .ascii) else {
            return "0x" + data.map { String(format: "%02X", $0) }.joined()
        }
        return text
    }
}

nonisolated private func descendants(of boxes: [MP4Box], matching type: String) -> [MP4Box] {
    boxes.flatMap { box in
        (box.type == type ? [box] : []) + descendants(of: box.children, matching: type)
    }
}

nonisolated private func firstDescendant(of boxes: [MP4Box], type: String) -> MP4Box? {
    boxes.first(where: { $0.type == type }) ?? boxes.lazy.compactMap { firstDescendant(of: $0.children, type: type) }.first
}

nonisolated private func handlerType(of handler: MP4Box, reader: MP4Reader) throws -> String? {
    guard handler.type == "hdlr", handler.size >= handler.headerSize + 12 else {
        return nil
    }
    return try reader.fourCC(at: handler.payloadStart + 8)
}

nonisolated private func handlerType(in metadataBox: MP4Box, reader: MP4Reader) throws -> String? {
    guard let handler = metadataBox.children.first(where: { $0.type == "hdlr" }) else { return nil }
    return try handlerType(of: handler, reader: reader)
}

nonisolated private func trackID(in track: MP4Box, reader: MP4Reader) throws -> UInt32? {
    guard let header = track.children.first(where: { $0.type == "tkhd" }), header.size >= header.headerSize + 16 else {
        return nil
    }
    let version = try reader.bytes(at: header.payloadStart, count: 1)[0]
    let idOffset: UInt64 = version == 1 ? 20 : 12
    guard header.size >= header.headerSize + idOffset + 4 else { return nil }
    return try reader.uint32(at: header.payloadStart + idOffset)
}

nonisolated private func sampleEntryTypes(in track: MP4Box) -> [String] {
    descendants(of: track.children, matching: "stsd").flatMap { $0.children.map(\.type) }
}

nonisolated private final class XMLNode {
    let name: String
    let attributes: [String: String]
    var text = ""
    var children: [XMLNode] = []
    init(_ name: String, attributes: [String: String]) {
        self.name = name.split(separator: ":").last.map(String.init) ?? name
        var normalized: [String: String] = [:]
        for (key, value) in attributes {
            let localName = key.split(separator: ":").last.map(String.init) ?? key
            if normalized[localName] == nil { normalized[localName] = value }
        }
        self.attributes = normalized
    }
}

nonisolated private final class SonyXMLTreeBuilder: NSObject, XMLParserDelegate {
    private var stack: [XMLNode] = []
    private(set) var root: XMLNode?
    private(set) var failure: String?
    private var nodeCount = 0
    private let maximumXMLDepth = 64
    private let maximumNodeCount = 20_000

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        nodeCount += 1
        guard stack.count < maximumXMLDepth, nodeCount <= maximumNodeCount else {
            failure = "XML exceeds structural safety limits (depth \(maximumXMLDepth), nodes \(maximumNodeCount))"
            parser.abortParsing()
            return
        }
        let localAttributeNames = attributeDict.keys.map { $0.split(separator: ":").last.map(String.init) ?? $0 }
        guard Set(localAttributeNames).count == localAttributeNames.count else {
            failure = "XML contains ambiguous duplicate attribute local names"
            parser.abortParsing()
            return
        }
        let node = XMLNode(qName ?? elementName, attributes: attributeDict)
        if let parent = stack.last { parent.children.append(node) }
        else { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let string = String(data: CDATABlock, encoding: .utf8) { stack.last?.text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        if !stack.isEmpty { stack.removeLast() }
    }
}

nonisolated struct SonyNRTMColorValues: Sendable, Equatable {
    var gamma: [String] = []
    var gamut: [String] = []
    var codingEquations: [String] = []
    var nrtmMetadataFound = false
    var xmlBoxCount = 0
    var boxCount = 0
    var bytesRead: UInt64 = 0
    var topLevelBoxTypes: [String] = []
}

nonisolated private func childText(_ name: String, in node: XMLNode) -> String? {
    guard let child = node.children.first(where: { $0.name == name }) else { return nil }
    let value = child.text.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
}

nonisolated private func collectColorValues(from root: XMLNode) -> SonyNRTMColorValues {
    var result = SonyNRTMColorValues()
    func visit(_ node: XMLNode, insideAcquisitionRecord: Bool) {
        let inRecord = insideAcquisitionRecord || node.name == "AcquisitionRecord"
        if inRecord && node.name == "Item",
           let key = node.attributes["name"] ?? childText("name", in: node),
           let value = node.attributes["value"] ?? childText("value", in: node) {
            switch key {
            case "CaptureGammaEquation": result.gamma.append(value)
            case "CaptureColorPrimaries": result.gamut.append(value)
            case "CodingEquations": result.codingEquations.append(value)
            default: break
            }
        }
        node.children.forEach { visit($0, insideAcquisitionRecord: inRecord) }
    }
    visit(root, insideAcquisitionRecord: false)
    return result
}

nonisolated private func xmlDocumentData(from box: MP4Box, reader: MP4Reader) throws -> Data {
    let payloadSize = box.size - box.headerSize
    guard payloadSize <= maximumXMLBytes else {
        throw ParseFailure.invalid("xml box payload (\(payloadSize) bytes) exceeds XML safety limit (\(maximumXMLBytes))")
    }
    var data = try reader.bytes(at: box.payloadStart, count: Int(payloadSize))
    // ISO BMFF 'xml ' is a FullBox: its first four payload bytes are version/flags.
    if data.count >= 5, data.prefix(4).allSatisfy({ $0 == 0 }), data.dropFirst(4).starts(with: [0x3c]) {
        data.removeFirst(4)
    }
    // This Sony box has zero-byte alignment padding after the XML document.
    // UTF-8 XML cannot contain NUL bytes, so remove only trailing NUL padding.
    while data.last == 0 { data.removeLast() }
    guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
        throw ParseFailure.invalid("Sony XML payload is not valid UTF-8 or contains an embedded NUL byte")
    }
    if data.range(of: Data("<!DOCTYPE".utf8)) != nil {
        throw ParseFailure.invalid("DTD declarations are not accepted in Sony metadata XML")
    }
    return data
}

nonisolated enum SonyNRTMParser {
    nonisolated private struct CacheKey: Hashable, Sendable {
        let path: String
        let size: UInt64
        let modificationTime: TimeInterval
    }

    private actor Cache {
        enum Entry { case parsed(SonyNRTMColorValues?) }
        private var entries: [CacheKey: Entry] = [:]
        private var insertionOrder: [CacheKey] = []
        private let capacity = 128

        func value(for key: CacheKey, url: URL) -> SonyNRTMColorValues? {
            guard !Task.isCancelled else { return nil }
            if case .parsed(let value) = entries[key] { return value }
            // Serialize bounded cache misses on this actor. The read belongs to
            // its caller; a cancelled miss must not poison the next lookup.
            let value = try? SonyNRTMParser.parse(url: url)
            guard !Task.isCancelled else { return nil }
            entries[key] = .parsed(value)
            insertionOrder.append(key)
            while insertionOrder.count > capacity {
                entries[insertionOrder.removeFirst()] = nil
            }
            return value
        }
    }

    private static let cache = Cache()

    /// Cached extraction for the application path. Cache entries are invalidated
    /// when file size or modification time changes; the actual parser always runs
    /// on the cache actor and never reads `mdat` payloads.
    static func extract(from url: URL) async -> SonyNRTMColorValues? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let key = CacheKey(path: url.standardizedFileURL.path, size: size,
                           modificationTime: modified.timeIntervalSince1970)
        return await cache.value(for: key, url: url)
    }

    /// Uncached parser entry point, also used by the synthetic fixture tests.
    static func parse(url: URL) throws -> SonyNRTMColorValues {
        let reader = try MP4Reader(url: url)
        guard reader.fileSize >= 8 else { throw ParseFailure.invalid("File is too small to contain an MP4 box") }
        let topLevel = try reader.parseBoxes(from: 0, to: reader.fileSize)
        guard topLevel.contains(where: { $0.type == "ftyp" || $0.type == "moov" }) else {
            throw ParseFailure.invalid("No ISO BMFF ftyp or moov box found")
        }

        let metadataBoxes = descendants(of: topLevel, matching: "meta")
        let nrtmBoxes = try metadataBoxes.filter { try handlerType(in: $0, reader: reader) == "nrtm" }
        var result = SonyNRTMColorValues(nrtmMetadataFound: !nrtmBoxes.isEmpty)
        result.topLevelBoxTypes = topLevel.map(\.type)
        var totalXMLBytes: UInt64 = 0

        for metaBox in nrtmBoxes {
            for xmlBox in metaBox.children where xmlBox.type == "xml " {
                result.xmlBoxCount += 1
                guard result.xmlBoxCount <= maximumXMLBoxes else {
                    throw ParseFailure.invalid("XML box count exceeds safety limit (\(maximumXMLBoxes))")
                }
                let payloadSize = xmlBox.size - xmlBox.headerSize
                let (newTotal, overflow) = totalXMLBytes.addingReportingOverflow(payloadSize)
                guard !overflow, newTotal <= maximumTotalXMLBytes else {
                    throw ParseFailure.invalid("Total XML payload exceeds safety limit (\(maximumTotalXMLBytes) bytes)")
                }
                totalXMLBytes = newTotal

                let data = try xmlDocumentData(from: xmlBox, reader: reader)
                let builder = SonyXMLTreeBuilder()
                let xmlParser = XMLParser(data: data)
                xmlParser.delegate = builder
                xmlParser.shouldResolveExternalEntities = false
                guard xmlParser.parse(), let root = builder.root else {
                    throw ParseFailure.invalid(builder.failure ?? "XML parse failed in box at 0x\(String(xmlBox.start, radix: 16)): \(xmlParser.parserError?.localizedDescription ?? "unknown XML error")")
                }
                let fields = collectColorValues(from: root)
                result.gamma.append(contentsOf: fields.gamma)
                result.gamut.append(contentsOf: fields.gamut)
                result.codingEquations.append(contentsOf: fields.codingEquations)
            }
        }

        result.boxCount = reader.boxCount
        result.bytesRead = reader.bytesRead
        return result
    }
}
