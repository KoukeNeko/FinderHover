import Foundation

/// Asset-level QuickTime items. The summary only uses them for a single representation.
nonisolated enum CameraColorItems {
    typealias Observation = VideoColorMetadata.Observation
    private static let xmlKey = "com.panasonic.Semi-Pro.metadata.xml"

    /// AVMetadataItem has no preflight payload length. Read the local box sizes
    /// before requesting a value. A budget failure invalidates the whole result.
    static func read(_ url: URL) throws -> (observations: [Observation], bytesRead: Int) {
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        var reader = QuickTimeMovieMetadata.Reader(handle: file, wanted: [xmlKey], readBudget: 512 * 1024)
        var observations: [Observation] = []
        var offset: UInt64 = 0
        while offset < end {
            let box = try reader.box(at: offset, end: end)
            offset = box.payload.upperBound
            guard box.kind == 0x6d6f6f76 else { continue } // moov
            for child in try reader.children(box.payload) {
                switch child.kind {
                case 0x6d657461: // meta/keys + ilst/data
                    try reader.collect(child.payload, maxTextBytes: 65536)
                case 0x75647461: // udta/MVTG
                    for item in try reader.children(child.payload) where item.kind == 0x4d565447 {
                        guard item.payload.count <= 262144 else { throw CocoaError(.fileReadTooLarge) }
                        let bytes = try reader.bytes(item.payload.lowerBound, item.payload.count)
                        if let mode = fujiMode(bytes) {
                            let raw = String(mode)
                            observations.append(.init(origin: .fujiMVTG, field: .recordingMode, raw: raw))
                            if mode == 16 || mode == 48 { observations.append(.init(origin: .fujiMVTG, field: .gamma, raw: raw)) }
                        }
                    }
                default: break
                }
            }
            break
        }
        for xml in reader.result.fields[xmlKey] ?? [] {
            try Task.checkCancellation()
            observations += panasonic(xml)
        }
        return (observations, reader.result.bytesRead)
    }

    static func panasonic(_ xml: String) -> [Observation] {
        guard xml.utf8.count <= 65536, !xml.contains("<!"), !xml.utf8.contains(0),
              let document = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]),
              let root = document.rootElement() else { return [] }
        let clip = "urn:schemas-Professional-Plug-in:Semi-Pro:ClipMetadata:v1.0"
        let camera = "urn:schemas-Professional-Plug-in:P2:CameraMetadata:v1.2"
        guard root.localName == "ClipMain", root.uri == clip else { return [] }
        func children(_ nodes: [XMLElement], _ name: String, _ uri: String) -> [XMLElement] {
            nodes.flatMap { $0.children ?? [] }.compactMap { $0 as? XMLElement }
                .filter { $0.localName == name && $0.uri == uri }
        }
        let area = children([root], "UserArea", clip)
        let acquisition = children(area, "AcquisitionMetadata", camera)
        let units = children(acquisition, "CameraUnitMetadata", camera)
        let fields: [(String, String, VideoColorMetadata.Field)] =
            [("Gamma","CaptureGamma",.gamma), ("Gamut","CaptureGamut",.captureGamut)]
        return fields.flatMap { group, key, field in
            children(children(units, group, camera), key, camera).compactMap { node in
                guard let raw = node.stringValue, !raw.isEmpty, raw.utf8.count <= 128,
                      !(node.children ?? []).contains(where: { $0.kind == .element }) else { return nil }
                return Observation(origin: .panasonicXML, field: field, raw: raw)
            }
        }
    }

    // ExifTool QuickTime.pm: MVTG IFD offsets are relative to byte 16.
    // The FUJIFILM MakerNote then has its own base and little-endian IFD pointer.
    static func fujiMode(_ data: Data) -> Int? {
        guard data.count >= 18, data.count <= 262144 else { return nil }
        let bytes = Array(data)
        func le(_ at: Int, _ count: Int) -> Int {
            bytes[at..<at+count].reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        func entry(_ dir: Int, limit: Int, tag: Int) -> (type: Int, count: Int, value: Int)? {
            guard dir <= limit-2 else { return nil }
            let count = le(dir,2)
            guard count <= (limit-dir-2)/12 else { return nil }
            var result: (Int,Int,Int)?
            for index in 0..<count {
                let p = dir+2+index*12
                if le(p,2) == tag {
                    guard result == nil else { return nil }
                    result = (le(p+2,2), le(p+4,4), le(p+8,4))
                }
            }
            return result
        }
        guard let exif = entry(16, limit: bytes.count, tag: 0x8769), exif.type == 4, exif.count == 1,
              let note = entry(16+exif.value, limit: bytes.count, tag: 0x927c), note.type == 7 else { return nil }
        let base = 16+note.value, end = base+note.count
        guard end <= bytes.count, note.count >= 14,
              bytes[base..<base+8].elementsEqual("FUJIFILM".utf8) else { return nil }
        let offset = le(base+8,4)
        guard offset >= 12, let mode = entry(base+offset, limit: end, tag: 0x3803),
              mode.type == 4, mode.count == 1 else { return nil }
        return mode.value
    }
}
