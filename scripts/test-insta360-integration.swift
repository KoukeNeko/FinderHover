import Foundation

@main
struct Insta360IntegrationTests {
    static func le(_ value: UInt64) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
    static func vi(_ value: UInt64) -> Data {
        var value = value
        var data = Data()
        repeat {
            let byte = UInt8(value & 127)
            value >>= 7
            data.append(byte | (value == 0 ? 0 : 128))
        } while value != 0
        return data
    }
    static func text(_ tag: Int, _ value: String) -> Data {
        let raw = Data(value.utf8)
        return vi(UInt64(tag * 8 + 2)) + vi(UInt64(raw.count)) + raw
    }
    static func scalar(_ tag: Int, _ value: UInt64) -> Data { vi(UInt64(tag * 8)) + vi(value) }
    static func blob(_ tag: Int, _ value: Data) -> Data {
        vi(UInt64(tag * 8 + 2)) + vi(UInt64(value.count)) + value
    }
    static func trailer(_ payload: Data, version: UInt32 = 3) -> Data {
        let descriptor = Data([1, 1]) + le(UInt64(payload.count))
        let body = payload + descriptor
        return body + Data(repeating: 0, count: 32) + le(UInt64(body.count + 72)) + le(UInt64(version))
            + Data("8db42d694ccc418790edff439fe026bf".utf8)
    }
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            checks += 1
        }
        func write(_ name: String, _ data: Data) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }

        // This intentionally is not an AVFoundation-readable movie. It proves
        // the .insv branch obtains its values from the trailer alone.
        let insv = try write("metadata-only.insv", trailer(text(22, "standard") + scalar(205, 3)))
        guard let insvMetadata = await MediaExtractor.extractVideoMetadata(from: insv) else {
            preconditionFailure("metadata-only INSV extraction returned nil")
        }
        check(insvMetadata.containerFormat == "Insta360 INSV", "INSV container label")
        check(insvMetadata.duration == nil && insvMetadata.resolution == nil && insvMetadata.codec == nil
              && insvMetadata.videoTracks == nil, "INSV does not claim AVFoundation media fields")
        check(insvMetadata.insta360?.complete == true && insvMetadata.insta360?.consensusMode == "Standard",
              "INSV trailer mode reaches VideoMetadata")
        check(insvMetadata.colorMetadata?.gammaPresentation?.labelKey == "hover.video.insta360ColorMode"
              && insvMetadata.colorMetadata?.gammaPresentation?.value == "Standard",
              "Insta360 Standard uses its own hover provenance label")
        check(insvMetadata.colorMetadata?.gamutPresentation == nil
              && insvMetadata.colorMetadata?.values(.videoColorSpace).first?.raw == "3",
              "VideoColorSpace retained without gamut inference")

        let dolby = try write("dolby.insv", trailer(blob(212, scalar(8, 3))))
        let dolbyMetadata = await MediaExtractor.extractVideoMetadata(from: dolby)
        check(dolbyMetadata?.insta360?.consensusMode == "Dolby", "Insta360 Dolby ColorMode is retained")
        check(dolbyMetadata?.colorMetadata?.gammaPresentation?.labelKey == "hover.video.insta360ColorMode"
              && dolbyMetadata?.colorMetadata?.gammaPresentation?.value == "Dolby",
              "Insta360 Dolby uses its own hover provenance label")
        check(dolbyMetadata?.hdrFormat == nil, "Insta360 Dolby mode does not imply HDR/Dolby Vision")

        let goProColor = VideoColorMetadata(observations: [
            .init(origin: .goProGlobal, field: .colorMode, raw: "FLAT")
        ], summaryOrigins: [.goProGlobal])
        check(goProColor?.gammaPresentation?.labelKey == "hover.video.colorMode"
              && goProColor?.gammaPresentation?.value == "Flat",
              "GoPro keeps its existing color-mode label")

        let ilog = try write("ilog.insv", trailer(text(22, "I_Log\0") + blob(212, scalar(8, 2))))
        let ilogMetadata = await MediaExtractor.extractVideoMetadata(from: ilog)
        check(ilogMetadata?.insta360?.consensusMode == "I-Log", "NUL-padded I-Log Capture consensus")
        check(ilogMetadata?.colorMetadata?.gammaPresentation?.value == "I-Log", "I-Log reaches hover model")
        check(ilogMetadata?.colorMetadata?.gamutPresentation == nil, "I-Log does not infer gamut")

        let noTrailer = try write("missing.insv", Data(repeating: 0, count: 128))
        let missingMetadata = await MediaExtractor.extractVideoMetadata(from: noTrailer)
        check(missingMetadata == nil, "missing INSV trailer has no result")
        let malformed = try write("malformed.insv", trailer(text(22, "I_Log") + Data([0x80])))
        let malformedMetadata = await MediaExtractor.extractVideoMetadata(from: malformed)
        check(malformedMetadata?.insta360?.complete == false && malformedMetadata?.insta360?.consensusMode == nil,
              "incomplete INSV trailer exposes no Capture consensus")
        check(malformedMetadata?.colorMetadata?.gammaPresentation == nil, "incomplete trailer shows no profile")

        // A trailer-only MP4 has no moov, so the normal safe AVFoundation gate
        // declines it. Insta360 still returns the metadata-only fallback.
        let mp4 = try write("fallback.mp4", trailer(text(22, "standard")))
        let fallback = await MediaExtractor.extractVideoMetadata(from: mp4)
        check(fallback?.containerFormat == "MPEG-4" && fallback?.duration == nil,
              "MP4 trailer is read before AVFoundation fallback")
        check(fallback?.insta360?.consensusMode == "Standard", "MP4 fallback retains Insta360 mode")

        for path in CommandLine.arguments.dropFirst() {
            let url = URL(fileURLWithPath: path)
            let start = Date()
            let metadata = await MediaExtractor.extractVideoMetadata(from: url)
            let elapsed = Date().timeIntervalSince(start) * 1000
            guard let result = metadata?.insta360, result.recognized else {
                preconditionFailure("Insta360 original was not recognized: \(url.lastPathComponent)")
            }
            let mode = result.consensusMode ?? "unknown"
            print("REAL \(url.lastPathComponent): complete=\(result.complete) mode=\(mode) bytes=\(result.bytesRead) ms=\(elapsed)")
        }
        print("PASS Insta360 integration: \(checks) synthetic checks")
    }
}
