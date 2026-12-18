import Foundation

/// Bounded, metadata-only reader for the observed Cinema RAW Light CTMD layout.
/// It reads the movie tables and CTMD samples only; media essence is never scanned.
nonisolated enum CanonCRMCustomPicture {
    struct Result: Sendable {
        /// Raw hexadecimal CP_Gamma codes, with the documented 0xff unavailable
        /// sentinel omitted. Distinct values are retained to expose conflicts.
        let gamma: [String]
        /// Raw hexadecimal CP_Color_Space codes, with 0xff omitted.
        let colorSpace: [String]
        /// Non-nil only when all observed MenuSettingPack records use one version.
        let menuVersion: String?
        let gammaComplete: Bool
        let colorSpaceComplete: Bool
        /// Versions seen but deliberately not decoded by this implementation.
        let unsupportedMenuVersions: [String]
        let trackIndices: [Int]
        let samplesRead: Int
        let bytesRead: Int
    }

    private enum Failure: Error { case malformed, budget }
    private struct Box { let type: UInt32; let start: UInt64; let end: UInt64 }
    private struct ParsedSample {
        var gammaUnavailable = false
        var spaceUnavailable = false
        var gamma = Set<UInt8>()
        var colorSpace = Set<UInt8>()
        var versions = Set<UInt16>()
        var unsupportedVersions = Set<UInt16>()
    }
    private struct Reader {
        let file: FileHandle
        let size: UInt64
        var bytesRead = 0
        var boxCount = 0

        mutating func read(_ at: UInt64, _ count: Int, _ cancel: () -> Bool) throws -> Data {
            if cancel() { throw CancellationError() }
            guard count >= 0, at <= size, UInt64(count) <= size - at else { throw Failure.malformed }
            guard bytesRead <= 4 * 1024 * 1024, count <= 4 * 1024 * 1024 - bytesRead else { throw Failure.budget }
            try file.seek(toOffset: at)
            guard let data = try file.read(upToCount: count), data.count == count else { throw Failure.malformed }
            bytesRead += count
            return data
        }

        mutating func boxes(_ range: Range<UInt64>, _ cancel: () -> Bool) throws -> [Box] {
            var result: [Box] = []
            var position = range.lowerBound
            while position < range.upperBound {
                if cancel() { throw CancellationError() }
                guard range.upperBound - position >= 8, boxCount < 10_000 else { throw Failure.budget }
                boxCount += 1
                let header = try read(position, 8, cancel)
                var length = Self.number(header, 0, 4)
                let type = UInt32(Self.number(header, 4, 4))
                var headerLength: UInt64 = 8
                if length == 1 {
                    guard range.upperBound - position >= 16 else { throw Failure.malformed }
                    length = Self.number(try read(position + 8, 8, cancel), 0, 8)
                    headerLength = 16
                } else if length == 0 {
                    length = range.upperBound - position
                }
                guard length >= headerLength, length <= range.upperBound - position else { throw Failure.malformed }
                let payloadStart = position + headerLength
                let end = position + length
                result.append(Box(type: type, start: payloadStart, end: end))
                position = end
            }
            return result
        }

        static func number(_ data: Data, _ index: Int, _ count: Int) -> UInt64 {
            data[index..<index + count].reduce(0) { ($0 << 8) | UInt64($1) }
        }
    }

    private static let moov = fourCC("moov")
    private static let trak = fourCC("trak")
    private static let mdia = fourCC("mdia")
    private static let minf = fourCC("minf")
    private static let stbl = fourCC("stbl")
    private static let stsd = fourCC("stsd")
    private static let stsz = fourCC("stsz")
    private static let stsc = fourCC("stsc")
    private static let stco = fourCC("stco")
    private static let co64 = fourCC("co64")
    private static let mdat = fourCC("mdat")
    private static let ctmd = fourCC("ctmd")
    private static let CTMD = fourCC("CTMD")

    private static func fourCC(_ value: String) -> UInt32 {
        value.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
    private static func u(_ data: Data, _ index: Int, _ count: Int) -> UInt64 {
        Reader.number(data, index, count)
    }
    private static func le16(_ data: Data, _ index: Int) -> UInt16 {
        UInt16(data[index]) | UInt16(data[index + 1]) << 8
    }
    private static func le32(_ data: Data, _ index: Int) -> UInt32 {
        UInt32(data[index]) | UInt32(data[index + 1]) << 8 | UInt32(data[index + 2]) << 16 | UInt32(data[index + 3]) << 24
    }

    static func read(_ url: URL, shouldCancel: @escaping () -> Bool = { false }) throws -> Result {
        if shouldCancel() { throw CancellationError() }
        let file = try RegularMetadataFile.open(url)
        defer { try? file.close() }
        var reader = Reader(file: file, size: try file.seekToEnd())
        guard reader.size >= 8 else { throw Failure.malformed }
        let topLevel = try reader.boxes(0..<reader.size, shouldCancel)
        guard let movie = topLevel.first(where: { $0.type == moov }) else { throw Failure.malformed }
        let mediaRanges = topLevel.filter { $0.type == mdat }.map { $0.start..<$0.end }
        let movieChildren = try reader.boxes(movie.start..<movie.end, shouldCancel)
        var gammas = Set<UInt8>()
        var colorSpaces = Set<UInt8>()
        var menuVersions = Set<UInt16>()
        var unsupportedVersions = Set<UInt16>()
        var trackIndices: [Int] = []
        var totalSamples = 0
        var totalRecords = 0
        let fragmented = topLevel.contains { $0.type == 0x6d6f6f66 } || movieChildren.contains { $0.type == 0x6d766578 }
        var gammaComplete = !fragmented
        var colorSpaceComplete = !fragmented

        for (trackIndex, track) in movieChildren.filter({ $0.type == trak }).enumerated() {
            if shouldCancel() { throw CancellationError() }
            let trackChildren = try reader.boxes(track.start..<track.end, shouldCancel)
            guard let media = trackChildren.first(where: { $0.type == mdia }) else { continue }
            let mediaChildren = try reader.boxes(media.start..<media.end, shouldCancel)
            guard let information = mediaChildren.first(where: { $0.type == minf }) else { continue }
            let infoChildren = try reader.boxes(information.start..<information.end, shouldCancel)
            guard let sampleTable = infoChildren.first(where: { $0.type == stbl }) else { continue }
            let tableChildren = try reader.boxes(sampleTable.start..<sampleTable.end, shouldCancel)
            guard let descriptionBox = tableChildren.first(where: { $0.type == stsd }) else { continue }

            // stsd is FullBox header + entry_count followed by sample-entry boxes.
            guard descriptionBox.end - descriptionBox.start >= 8 else { throw Failure.malformed }
            let descriptionHeader = try reader.read(descriptionBox.start, 8, shouldCancel)
            let descriptionCount = Int(u(descriptionHeader, 4, 4))
            guard descriptionCount > 0, descriptionCount <= 4096 else { throw Failure.budget }
            let descriptions = try reader.boxes(descriptionBox.start + 8..<descriptionBox.end, shouldCancel)
            guard descriptions.count == descriptionCount else { throw Failure.malformed }
            let isCTMD = [false] + descriptions.map { $0.type == ctmd || $0.type == CTMD }
            guard isCTMD.contains(true) else { continue }
            trackIndices.append(trackIndex + 1)

            guard let sizeBox = tableChildren.first(where: { $0.type == stsz }),
                  let sampleToChunkBox = tableChildren.first(where: { $0.type == stsc }),
                  let offsetBox = tableChildren.first(where: { $0.type == stco || $0.type == co64 }) else {
                throw Failure.malformed
            }

            guard sizeBox.end - sizeBox.start >= 12 else { throw Failure.malformed }
            let sizeHeader = try reader.read(sizeBox.start, 12, shouldCancel)
            let fixedSize = Int(u(sizeHeader, 4, 4))
            let sampleCount = Int(u(sizeHeader, 8, 4))
            guard sampleCount > 0, sampleCount <= 4096 - totalSamples else { throw Failure.budget }
            let sizeTableBytes = fixedSize == 0 ? sampleCount * 4 : 0
            guard UInt64(12 + sizeTableBytes) == sizeBox.end - sizeBox.start else { throw Failure.malformed }
            let variableSizes = fixedSize == 0 ? try reader.read(sizeBox.start + 12, sizeTableBytes, shouldCancel) : Data()

            guard offsetBox.end - offsetBox.start >= 8 else { throw Failure.malformed }
            let offsetHeader = try reader.read(offsetBox.start, 8, shouldCancel)
            let chunkCount = Int(u(offsetHeader, 4, 4))
            guard chunkCount > 0, chunkCount <= 4096 else { throw Failure.budget }
            let offsetWidth = offsetBox.type == stco ? 4 : 8
            guard UInt64(8 + chunkCount * offsetWidth) == offsetBox.end - offsetBox.start else { throw Failure.malformed }
            let chunkOffsets = try reader.read(offsetBox.start + 8, chunkCount * offsetWidth, shouldCancel)

            guard sampleToChunkBox.end - sampleToChunkBox.start >= 8 else { throw Failure.malformed }
            let mappingHeader = try reader.read(sampleToChunkBox.start, 8, shouldCancel)
            let mappingCount = Int(u(mappingHeader, 4, 4))
            guard mappingCount > 0, mappingCount <= 4096,
                  UInt64(8 + mappingCount * 12) == sampleToChunkBox.end - sampleToChunkBox.start else { throw Failure.malformed }
            let mappings = try reader.read(sampleToChunkBox.start + 8, mappingCount * 12, shouldCancel)

            var previousFirstChunk = 0
            var firstChunks: [Int] = []
            var samplesPerChunk: [Int] = []
            var descriptionIndices: [Int] = []
            for index in 0..<mappingCount {
                let base = index * 12
                let first = Int(u(mappings, base, 4))
                let perChunk = Int(u(mappings, base + 4, 4))
                let descriptionIndex = Int(u(mappings, base + 8, 4))
                guard first > previousFirstChunk, first >= 1, first <= chunkCount,
                      perChunk > 0, descriptionIndex >= 1, descriptionIndex < isCTMD.count else { throw Failure.malformed }
                firstChunks.append(first)
                samplesPerChunk.append(perChunk)
                descriptionIndices.append(descriptionIndex)
                previousFirstChunk = first
            }
            guard firstChunks.first == 1 else { throw Failure.malformed }

            var sampleIndex = 0
            var mapIndex = 0
            var parsedSamples = 0
            for chunkIndex in 1...chunkCount {
                if shouldCancel() { throw CancellationError() }
                while mapIndex + 1 < mappingCount, firstChunks[mapIndex + 1] <= chunkIndex { mapIndex += 1 }
                var offset = u(chunkOffsets, (chunkIndex - 1) * offsetWidth, offsetWidth)
                let parseThisChunk = isCTMD[descriptionIndices[mapIndex]]
                for _ in 0..<samplesPerChunk[mapIndex] {
                    guard sampleIndex < sampleCount else { throw Failure.malformed }
                    let length = fixedSize == 0 ? Int(u(variableSizes, sampleIndex * 4, 4)) : fixedSize
                    guard length >= 8, length <= 65_536 else { throw Failure.malformed }
                    if parseThisChunk {
                        guard mediaRanges.contains(where: { offset >= $0.lowerBound && offset <= $0.upperBound && UInt64(length) <= $0.upperBound - offset }) else {
                            throw Failure.malformed
                        }
                        let parsed = try parseSample(at: offset, length: length, reader: &reader,
                                                     shouldCancel: shouldCancel, totalRecords: &totalRecords)
                        parsedSamples += 1
                        let oneKnownVersion = parsed.versions.count == 1 && parsed.unsupportedVersions.isEmpty
                        gammas.formUnion(parsed.gamma)
                        colorSpaces.formUnion(parsed.colorSpace)
                        if parsed.gammaUnavailable || parsed.gamma.isEmpty || !oneKnownVersion { gammaComplete = false }
                        if parsed.spaceUnavailable || parsed.colorSpace.isEmpty || !oneKnownVersion { colorSpaceComplete = false }
                        menuVersions.formUnion(parsed.versions)
                        unsupportedVersions.formUnion(parsed.unsupportedVersions)
                    }
                    guard offset <= UInt64.max - UInt64(length) else { throw Failure.malformed }
                    offset += UInt64(length)
                    sampleIndex += 1
                }
            }
            guard sampleIndex == sampleCount else { throw Failure.malformed }
            totalSamples += parsedSamples
        }

        return Result(gamma: gammas.sorted().map { String(format: "%02x", $0) },
                      colorSpace: colorSpaces.sorted().map { String(format: "%02x", $0) },
                      menuVersion: menuVersions.count == 1 ? menuVersions.first.map { String(format: "%04x", $0) } : nil,
                      gammaComplete: gammaComplete, colorSpaceComplete: colorSpaceComplete,
                      unsupportedMenuVersions: unsupportedVersions.sorted().map { String(format: "%04x", $0) },
                      trackIndices: trackIndices, samplesRead: totalSamples, bytesRead: reader.bytesRead)
    }

    private static func parseSample(at sampleOffset: UInt64, length sampleLength: Int, reader: inout Reader,
                                    shouldCancel: () -> Bool, totalRecords: inout Int) throws -> ParsedSample {
        var position = 0
        var recordCount = 0
        var parsed = ParsedSample()
        while position < sampleLength {
            if shouldCancel() { throw CancellationError() }
            guard sampleLength - position >= 8 else { throw Failure.malformed }
            guard recordCount < 256, totalRecords < 65_536 else { throw Failure.budget }
            recordCount += 1
            totalRecords += 1
            let recordHeader = try reader.read(sampleOffset + UInt64(position), 8, shouldCancel)
            let length = Int(le32(recordHeader, 0))
            let identifier = le32(recordHeader, 4)
            guard length >= 8, length <= sampleLength - position else { throw Failure.malformed }

            // MenuSettingPack (0x04000007), as identified by the public CRM pack
            // layout. Only the observed 1.3 and 1.6 record layouts are read.
            if identifier == 0x04000007 {
                guard length >= 10 else { throw Failure.malformed }
                let versionBytes = try reader.read(sampleOffset + UInt64(position + 8), 2, shouldCancel)
                let version = le16(versionBytes, 0)
                parsed.versions.insert(version)
                let expectedLength: Int
                switch version {
                case 0x0103: expectedLength = 108
                case 0x0106: expectedLength = 128
                default:
                    parsed.unsupportedVersions.insert(version)
                    position += length
                    continue
                }
                guard length == expectedLength else { throw Failure.malformed }
                // Both observed versions and the public pack layout place these
                // menu items at payload offsets 21 and 22. Read only through them.
                let fields = try reader.read(sampleOffset + UInt64(position + 8), 23, shouldCancel)
                let gammaCode = fields[21]
                let spaceCode = fields[22]
                if gammaCode == 0xff { parsed.gammaUnavailable = true } else { parsed.gamma.insert(gammaCode) }
                if spaceCode == 0xff { parsed.spaceUnavailable = true } else { parsed.colorSpace.insert(spaceCode) }
            }
            position += length
        }
        return parsed
    }
}
