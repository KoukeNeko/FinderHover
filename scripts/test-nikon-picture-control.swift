// Compile with RegularMetadataFile.swift, MediaMetadata.swift, ARRIMXFColorEncoding.swift,
// CanonMXFSignalMetadata.swift, CoreMediaLogMetadata.swift, DJIColorMetadata.swift,
// GoProGPMFColorMetadata.swift, Insta360ColorMetadata.swift and NikonPictureControl.swift.
// Optional arguments: paths to original Z8 N-Log and Flat clips, in that order.
import Foundation
import AVFoundation

@main
struct NikonTests {
    static func main() async throws {
        func fixture(_ name: String, _ base: String) -> Data {
            var d = Data([2,0,0,35,0,7,0,108])
            d.append(contentsOf: "03020302".utf8)
            for value in [name, base] {
                d.append(contentsOf: value.utf8)
                d.append(Data(repeating: 0, count: 20-value.utf8.count))
            }
            d.append(Data(repeating: 0, count: 60))
            return d
        }
        let good = fixture("N-LOG", "N-LOG")
        precondition(NikonPictureControl.decode(good)?.observations.last?.normalized == "nikonNLog")
        for pair in [("FLAT","FLAT"), ("N-LOG","FLAT"), ("Custom","N-LOG")] {
            precondition(NikonPictureControl.decode(fixture(pair.0,pair.1))?.observations.count == 2)
        }
        for invalid in [good.dropLast(), good + good, good + Data([1])] {
            precondition(NikonPictureControl.decode(invalid) == nil)
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: temporary) }
        for name in ["N-LOG", "FLAT"] {
            var bytes = fixture(name, name)
            for kind in ["NCTG", "NCDT", "udta", "moov"] {
                let size = UInt32(bytes.count + 8).bigEndian
                bytes = withUnsafeBytes(of: size) { Data($0) } + Data(kind.utf8) + bytes
            }
            try bytes.write(to: temporary)
            let record = NikonPictureControl.read(temporary)
            precondition(record?.name == name && record?.base == name)
            let gamma = record?.observations.first { $0.field == .gamma }
            precondition(gamma?.normalized == (name == "N-LOG" ? "nikonNLog" : nil))
        }
        let paths = Array(CommandLine.arguments.dropFirst())
        precondition(paths.isEmpty || paths.count == 2)
        for (index, path) in paths.enumerated() {
            let url = URL(fileURLWithPath: path)
            let record = NikonPictureControl.read(url)
            let expected = index == 0 ? "N-LOG" : "FLAT"
            precondition(record?.name == expected && record?.base == expected)
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            var descriptions: [[CMFormatDescription]] = []
            for track in tracks { descriptions.append(try await track.load(.formatDescriptions)) }
            let color = CoreMediaLogMetadata.extract(tracks: descriptions, nikon: record!.observations)
            precondition(color?.gammaDisplayName == (index == 0 ? "N-Log" : nil))
            precondition(color?.presentationValue(.primaries) == "BT.709")
            precondition(color?.presentationValue(.transfer) == "BT.709")
            precondition(color?.presentationValue(.captureGamut) == nil)
            print("Original verified:", expected)
        }
        print("Nikon checks passed")
    }
}
