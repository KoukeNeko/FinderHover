import Foundation

/// QuickTime movie-level metadata. The verified MOV layout uses meta without FullBox flags.
nonisolated enum ARRIRecordedGamma {
    struct Result {
        var values: [String] = []
        var bytesRead = 0
    }

    static func read(_ url: URL) throws -> Result {
        let key = "com.arri.camera.ColorGammaSxS"
        let result = try QuickTimeMovieMetadata.read(url, keys: [key])
        return Result(values: result.fields[key] ?? [], bytesRead: result.bytesRead)
    }
}

nonisolated enum QuickTimeMovieMetadata {
    struct Result {
        var fields: [String: [String]] = [:]
        var bytesRead = 0
    }

    static func read(_ url: URL, keys: Set<String>) throws -> Result {
        let handle = try RegularMetadataFile.open(url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        var reader = Reader(handle: handle, wanted: keys)
        // Recording media can have padding beyond moov. All relevant data is in moov.
        var p: UInt64 = 0
        while p < end {
            let box = try reader.box(at: p, end: end)
            if box.kind == 0x6d6f6f76 { // moov
                for meta in try reader.children(box.payload) where meta.kind == 0x6d657461 {
                    try reader.collect(meta.payload)
                }
                break
            }
            p = box.payload.upperBound
        }
        return reader.result
    }

    /// Verify QuickTime data references before AVFoundation receives the URL.
    /// Some local URL references remain readable even with forbidAll set.
    static func allowsLocalInspection(_ url: URL) throws -> Bool {
        guard url.isFileURL else { return false }
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        guard end >= 8 else { return false }
        var reader = Reader(handle: file, wanted: [])
        let movieExtensions = ["mov", "mp4", "m4v", "m4a", "qt", "3gp", "3g2"]
        if !movieExtensions.contains(url.pathExtension.lowercased()) {
            let type = try reader.bytes(4, 4)
            guard ["ftyp","moov","mdat","wide","free","skip"].contains(String(decoding: type, as: UTF8.self)) else {
                return true // Other container; AVFoundation still gets forbidAll.
            }
        }
        let movies = try reader.children(0..<end, allowTrailingBytes: true).filter { $0.kind == 0x6d6f6f76 }
        guard !movies.isEmpty else { return false }
        for movie in movies {
            let children = try reader.children(movie.payload)
            guard !children.contains(where: { $0.kind == 0x726d7261 }) else { return false } // rmra
            var parents = children.filter { $0.kind == 0x7472616b }
            for kind: UInt32 in [0x6d646961, 0x6d696e66, 0x64696e66, 0x64726566] { // mdia/minf/dinf/dref
                var matches: [Box] = []
                for parent in parents { matches += try reader.children(parent.payload).filter { $0.kind == kind } }
                parents = matches
            }
            for table in parents {
                guard table.payload.count >= 8 else { return false }
                let header = try reader.bytes(table.payload.lowerBound, 8)
                let entries = try reader.children(table.payload.lowerBound + 8..<table.payload.upperBound)
                guard header.prefix(4).allSatisfy({ $0 == 0 }),
                      header.suffix(4).reduce(0, { $0 << 8 | Int($1) }) == entries.count else { return false }
                for entry in entries {
                    guard [0x75726c20, 0x616c6973].contains(entry.kind), entry.payload.count == 4,
                          try reader.bytes(entry.payload.lowerBound, 4).elementsEqual([0,0,0,1]) else { return false }
                }
            }
        }
        return true
    }

    struct Box {
        let kind: UInt32
        let payload: Range<UInt64>
    }

    private enum Invalid: Error { case structure }

    struct Reader {
        let handle: FileHandle
        let wanted: Set<String>
        var readBudget = 256 * 1024
        var result = Result()
        var remainingBoxes = 4096

        mutating func bytes(_ p: UInt64, _ count: Int) throws -> Data {
            try Task.checkCancellation()
            guard count >= 0, count <= readBudget - result.bytesRead else { throw Invalid.structure }
            try handle.seek(toOffset: p)
            guard let data = try handle.read(upToCount: count), data.count == count else { throw Invalid.structure }
            result.bytesRead += count
            return data
        }

        mutating func box(at p: UInt64, end: UInt64) throws -> Box {
            guard remainingBoxes > 0, end - p >= 8 else { throw Invalid.structure }
            remainingBoxes -= 1
            let h = try bytes(p, 8)
            var size = h.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let kind = h.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            var header: UInt64 = 8
            if size == 1 {
                guard end-p >= 16 else { throw Invalid.structure }
                size = try bytes(p+8, 8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                header = 16
            } else if size == 0 { size = end-p }
            guard size >= header, size <= end-p else { throw Invalid.structure }
            return Box(kind: kind, payload: p+header..<p+size)
        }

        mutating func children(_ range: Range<UInt64>, allowTrailingBytes: Bool = false) throws -> [Box] {
            var boxes: [Box] = [], p = range.lowerBound
            while p < range.upperBound {
                if allowTrailingBytes, range.upperBound - p < 8 { break }
                let child = try box(at: p, end: range.upperBound)
                boxes.append(child)
                p = child.payload.upperBound
            }
            return boxes
        }

        mutating func collect(_ range: Range<UInt64>, maxTextBytes: Int = 128) throws {
            let boxes = try children(range)
            let handlers = boxes.filter { $0.kind == 0x68646c72 }
            let keys = boxes.filter { $0.kind == 0x6b657973 }
            let lists = boxes.filter { $0.kind == 0x696c7374 }
            guard handlers.count == 1, handlers[0].payload.count >= 12,
                  try bytes(handlers[0].payload.lowerBound+8, 4).elementsEqual("mdta".utf8),
                  keys.count == 1, lists.count == 1 else { return }
            let table = keys[0].payload
            guard table.count >= 8 else { throw Invalid.structure }
            let prefix = try bytes(table.lowerBound, 8)
            guard prefix.prefix(4).allSatisfy({ $0 == 0 }) else { return }
            let entries = try children(table.lowerBound+8..<table.upperBound)
            guard entries.count == prefix.suffix(4).reduce(0, { $0 << 8 | Int($1) }) else { throw Invalid.structure }
            var indexes = [UInt32: String]()
            for (index, entry) in entries.enumerated() where entry.kind == 0x6d647461 {
                guard wanted.contains(where: { $0.utf8.count == entry.payload.count }) else { continue }
                let name = try bytes(entry.payload.lowerBound, entry.payload.count)
                if let key = String(data: name, encoding: .utf8), wanted.contains(key) {
                    indexes[UInt32(index + 1)] = key
                }
            }
            guard !indexes.isEmpty else { return }
            for item in try children(lists[0].payload) {
                guard let key = indexes[item.kind] else { continue }
                for data in try children(item.payload) where data.kind == 0x64617461 {
                    guard (9...(8 + maxTextBytes)).contains(data.payload.count) else { throw Invalid.structure }
                    let value = try bytes(data.payload.lowerBound, data.payload.count)
                    guard value.prefix(4).elementsEqual([0,0,0,1]),
                          let raw = String(data: value.dropFirst(8), encoding: .utf8) else { throw Invalid.structure }
                    guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    if !(result.fields[key]?.contains(raw) ?? false) {
                        result.fields[key, default: []].append(raw)
                    }
                }
            }
        }
    }
}
