// Compile with the MediaExtractor sources. Optional originals in order: Mini, AMIRA C001/C002/C003.
import Foundation
import CoreMedia

@main struct ARRIGammaTests {
    static func u32(_ value: Int) -> Data {
        withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
    }
    static func box(_ name: String, _ payload: Data) -> Data {
        u32(payload.count + 8) + Data(name.utf8) + payload
    }
    static func movie(_ pairs: [(String,String)]) -> Data {
        let keys = pairs.map { box("mdta", Data($0.0.utf8)) }.reduce(Data(), +)
        var items = Data()
        for (index, pair) in pairs.enumerated() {
            let value = box("data", u32(1) + u32(0) + Data(pair.1.utf8))
            items += u32(value.count+8) + u32(index+1) + value
        }
        let handler = box("hdlr", u32(0) + u32(0) + Data("mdta".utf8))
        return box("moov", box("meta", handler + box("keys", u32(0) + u32(pairs.count) + keys) + box("ilst", items)))
    }
    static func testBRAW() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".braw")
        let sidecar = url.deletingPathExtension().appendingPathExtension("sidecar")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: sidecar)
        }
        let g = "viewing_gamma", c = "viewing_gamut"
        try movie([("viewing_bmdgen","4")]).write(to: url)
        let absent = await MediaExtractor.extractVideoMetadata(from: url)
        precondition(absent == nil)
        try movie([(g,"x"),(g,"x"),(g,"y")]).write(to: url)
        let conflict = await MediaExtractor.extractVideoMetadata(from: url)?.rawViewing
        precondition(conflict?.gamma == ["x","y"] && conflict?.gamut == [])
        let payload = movie([(g,"Blackmagic Design Film"),(c,"Blackmagic Design")])
        for invalid in [payload.dropLast(), u32(3) + Data("moov".utf8)] {
            try invalid.write(to: url)
            let invalidVideo = await MediaExtractor.extractVideoMetadata(from: url)
            precondition(invalidVideo == nil)
        }
        let gap = 1 << 30
        try (u32(gap) + Data("mdat".utf8)).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: UInt64(gap))
        try handle.write(contentsOf: payload)
        try handle.close()
        for sidecarText in [nil, "{}", "{", #"{"viewing_gamma":"Override"}"#] as [String?] {
            if let sidecarText { try Data(sidecarText.utf8).write(to: sidecar) }
            let model = await MediaExtractor.extractVideoMetadata(from: url)
            guard let raw = model?.rawViewing else { preconditionFailure("Missing embedded BRAW values") }
            precondition(raw.sidecarPresent == (sidecarText != nil))
            precondition(raw.display(raw.gamma) == "Blackmagic Design Film")
            precondition(raw.display(raw.gamut) == "Blackmagic Design" && model?.colorMetadata == nil)
        }
        if let directory = ProcessInfo.processInfo.environment["BRAW_SAMPLES"] {
            for name in ["A004_07112105_C037","A007_07120122_C009","A007_07120145_C027"] {
                let original = URL(fileURLWithPath: directory).appendingPathComponent(name + ".braw")
                let start = ContinuousClock.now
                let result = try QuickTimeMovieMetadata.read(original, keys: [g,c])
                let elapsed = start.duration(to: .now)
                let model = await MediaExtractor.extractVideoMetadata(from: original)
                guard let raw = model?.rawViewing else { preconditionFailure("Original BRAW missing") }
                precondition(raw.display(raw.gamma) == "Blackmagic Design Film")
                precondition(raw.display(raw.gamut) == "Blackmagic Design")
                print(name, result.bytesRead, elapsed)
            }
        }
    }
    static func main() async throws {
        try await testBRAW()
        let key = "com.arri.camera.ColorGammaSxS"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        for (pairs, expected) in [
            ([(key,"LOG-C"),(key,"LOG-C")], ["LOG-C"]),
            ([(key,"LOG-C"),(key,"REC-709")], ["LOG-C","REC-709"]),
            ([("com.arri.camera.LookName","LOG-C")], []),
            ([(key,"log-c")], ["log-c"]),
            ([], [])
        ] {
            try movie(pairs).write(to: url)
            let parsed = try ARRIRecordedGamma.read(url)
            precondition(parsed.values == expected)
            let video = await MediaExtractor.extractVideoMetadata(from: url)
            let color = video?.colorMetadata
            precondition(video?.codec == nil && video?.resolution == nil && video?.videoTracks == nil)
            if expected.count > 1 { precondition(color?.state(.gamma) == .conflict) }
            if expected == ["log-c"] { precondition(color?.state(.gamma) == .unrecognized) }
            if expected.isEmpty { precondition(color?.gamma == nil) }
            if expected == ["LOG-C"] { precondition(color?.presentationValue(.gamma) == "Log C") }
        }
        for bad in [movie([(key,"LOG-C")]).dropLast(), u32(1) + Data("moov".utf8), u32(4)+Data("moov".utf8)] {
            try bad.write(to: url)
            precondition((try? ARRIRecordedGamma.read(url)) == nil)
        }
        let gap = 1024*1024*1024
        try (u32(gap)+Data("mdat".utf8)).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seek(toOffset: UInt64(gap))
        try file.write(contentsOf: movie([(key,"LOG-C")]))
        try file.close()
        let sparse = try ARRIRecordedGamma.read(url)
        precondition(sparse.values == ["LOG-C"] && sparse.bytesRead < 512)
        let paths = Array(CommandLine.arguments.dropFirst())
        precondition(paths.isEmpty || paths.count == 4)
        for (index, path) in paths.enumerated() {
            let original = URL(fileURLWithPath: path)
            let start = ContinuousClock.now
            let parsed = try ARRIRecordedGamma.read(original)
            let elapsed = start.duration(to: .now)
            let video = await MediaExtractor.extractVideoMetadata(from: original)
            let color = video?.colorMetadata
            precondition(color?.presentationValue(.gamma) == (index == 0 ? "Log C" : "Rec.709"))
            precondition(color?.presentationValue(.captureGamut) == nil)
            print(original.lastPathComponent, parsed.values, parsed.bytesRead, elapsed,
                  "tracks", video?.videoTracks as Any, "primaries", color?.presentationValue(.primaries) as Any)
        }
        print("ARRI checks passed")
    }
}
