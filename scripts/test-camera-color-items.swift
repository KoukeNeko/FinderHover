import Foundation
import AVFoundation

// Optional positional originals: S5 II film5, film3, X-M5 film3, film8, film4.
@main struct CameraColorTests {
    // One little-endian TIFF IFD entry, followed by a null next-IFD offset.
    static func directory(tag: UInt16, type: UInt16, count: UInt32, value: UInt32) -> Data {
        func little<T: FixedWidthInteger>(_ number: T) -> Data {
            withUnsafeBytes(of: number.littleEndian) { Data($0) }
        }
        return little(UInt16(1)) + little(tag) + little(type) + little(count) + little(value) + little(UInt32(0))
    }

    static func box(_ kind: String, _ payload: Data) -> Data {
        withUnsafeBytes(of: UInt32(payload.count + 8).bigEndian) { Data($0) } + Data(kind.utf8) + payload
    }

    static func movie(mode: UInt32, itemSize: Int? = nil, copies: Int = 1) -> Data {
        let note = Data("FUJIFILM".utf8) + Data([12,0,0,0]) + directory(tag: 0x3803, type: 4, count: 1, value: mode)
        let header = Data([0,0,0,0, 0,0,0,1, 0x20,0x2c,0,0, 1,0,0,0])
        let root = directory(tag: 0x8769, type: 4, count: 1, value: 18)
        let exif = directory(tag: 0x927c, type: 7, count: UInt32(note.count), value: 36)
        // QuickTime movie header, with a 1000 Hz clock and an identity matrix.
        var mvhd = Data(repeating: 0, count: 100)
        mvhd[14] = 3
        mvhd[15] = 232
        mvhd[21] = 1
        mvhd[24] = 1
        mvhd[37] = 1
        mvhd[53] = 1
        mvhd[68] = 0x40
        mvhd[99] = 1
        let brand = Data("qt  ".utf8) + Data(repeating: 0, count: 4) + Data("qt  ".utf8)
        var payload = header + root + exif + note
        if let itemSize { payload += Data(repeating: 0, count: itemSize - payload.count) }
        let userData = box("udta", (0..<copies).reduce(into: Data()) { data, _ in data += box("MVTG", payload) })
        return box("ftyp", brand) + box("moov", box("mvhd", mvhd) + userData)
    }

    // A native reference movie whose PCM samples live in a separate temporary WAV.
    static func referenceRestrictions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("samples.wav")
        let mov = dir.appendingPathComponent("reference.mov")
        func little<T: FixedWidthInteger>(_ value: T) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        let pcm = Data(repeating: 0x42, count: 16000)
        var header = Data("RIFF".utf8) + little(UInt32(36 + pcm.count)) + Data("WAVEfmt ".utf8)
        header += little(UInt32(16)) + little(UInt16(1)) + little(UInt16(1)) + little(UInt32(8000))
        header += little(UInt32(16000)) + little(UInt16(2)) + little(UInt16(16))
        try (header + Data("data".utf8) + little(UInt32(pcm.count)) + pcm).write(to: wav)
        let source = AVURLAsset(url: wav)
        let movie = AVMutableMovie()
        let duration = try await source.load(.duration)
        try movie.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source,
                                  at: .zero, copySampleData: false)
        try movie.writeHeader(to: mov, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
        func canReadSample(_ asset: AVURLAsset) async -> Bool {
            do {
                guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return false }
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                reader.add(output)
                guard reader.startReading(), let sample = output.copyNextSampleBuffer(),
                      let block = CMSampleBufferGetDataBuffer(sample) else { return false }
                var byte: UInt8 = 0
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 1, destination: &byte) == noErr && byte == 0x42
            } catch { return false }
        }
        let control = await canReadSample(AVURLAsset(url: mov, options: [AVURLAssetReferenceRestrictionsKey: 0]))
        precondition(control, "reference MOV must read its external sample in the control")
        precondition(MediaExtractor.inspectionAsset(for: mov) == nil)
        let result = await MediaExtractor.extractVideoMetadata(from: mov)
        precondition(result == nil)
        guard let standalone = MediaExtractor.inspectionAsset(for: wav) else { fatalError("standalone PCM rejected") }
        precondition(standalone.referenceRestrictions == .forbidAll)
        let containedURL = dir.appendingPathComponent("contained.mov")
        let containedMovie = AVMutableMovie()
        containedMovie.defaultMediaDataStorage = AVMediaDataStorage(url: containedURL, options: nil)
        try containedMovie.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source,
                                           at: .zero, copySampleData: true)
        try containedMovie.writeHeader(to: containedURL, fileType: .mov, options: .addMovieHeaderToDestination)
        guard let contained = MediaExtractor.inspectionAsset(for: containedURL) else { fatalError("self-contained MOV rejected") }
        let containedReadable = await canReadSample(contained)
        precondition(containedReadable && contained.referenceRestrictions == .forbidAll)
        let local = await canReadSample(standalone)
        precondition(local)
        print("Reference MOV: external PCM readable in control, refused before AVFoundation in FinderHover")

    }

    static func main() async throws {
        try await referenceRestrictions()
        for (gamma, gamut, display) in [("V-Log", "V-Gamut", "V-Log"), ("CINELIKE_D2", "BT.709", "Cinelike D2")] {
            let xml = """
            <ClipMain xmlns="urn:schemas-Professional-Plug-in:Semi-Pro:ClipMetadata:v1.0"><UserArea>
            <AcquisitionMetadata xmlns="urn:schemas-Professional-Plug-in:P2:CameraMetadata:v1.2"><CameraUnitMetadata>
            <Gamma><CaptureGamma>\(gamma)</CaptureGamma></Gamma><Gamut><CaptureGamut>\(gamut)</CaptureGamut></Gamut>
            </CameraUnitMetadata></AcquisitionMetadata></UserArea></ClipMain>
            """
            let model = VideoColorMetadata(observations: CameraColorItems.panasonic(xml), summaryOrigins: [.panasonicXML])
            precondition(model?.presentationValue(.gamma) == display && model?.presentationValue(.captureGamut) == gamut)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        for (mode, display) in [(UInt32(16), "F-Log"), (48, "F-Log2")] {
            try movie(mode: mode).write(to: url)
            let observations = try CameraColorItems.read(url).observations
            let model = VideoColorMetadata(observations: observations, summaryOrigins: [.fujiMVTG])
            precondition(model?.presentationValue(.gamma) == display)
            precondition(model?.presentationValue(.captureGamut) == nil && model?.presentationValue(.primaries) == nil)
        }
        func rejects(_ data: Data) throws {
            try data.write(to: url)
            do { _ = try CameraColorItems.read(url); preconditionFailure("accepted invalid camera metadata") }
            catch { }
        }
        try movie(mode: 16, itemSize: 262144).write(to: url)
        let boundary = try CameraColorItems.read(url)
        precondition(boundary.observations.contains { $0.field == .gamma && $0.raw == "16" })
        try rejects(movie(mode: 16, itemSize: 262145))
        try rejects(movie(mode: 16, itemSize: 180000, copies: 3))
        try rejects(Data(movie(mode: 16).dropLast()))
        func xmlMovie(_ size: Int) -> Data {
            let name = box("mdta", Data("com.panasonic.Semi-Pro.metadata.xml".utf8))
            let keys = box("keys", Data([0,0,0,0,0,0,0,1]) + name)
            let hdlr = box("hdlr", Data(repeating: 0, count: 8) + Data("mdta".utf8))
            let body = #"<ClipMain xmlns="urn:schemas-Professional-Plug-in:Semi-Pro:ClipMetadata:v1.0"><UserArea><AcquisitionMetadata xmlns="urn:schemas-Professional-Plug-in:P2:CameraMetadata:v1.2"><CameraUnitMetadata><Gamma><CaptureGamma>V-Log</CaptureGamma></Gamma></CameraUnitMetadata></AcquisitionMetadata></UserArea></ClipMain>"#
            let xml = Data(body.utf8) + Data(repeating: 32, count: size-body.utf8.count)
            let item = box("data", Data([0,0,0,1,0,0,0,0]) + xml)
            return box("moov", box("meta", hdlr + keys + box("ilst", box("\0\0\0\u{1}", item))))
        }
        try xmlMovie(65536).write(to: url)
        let boundaryXML = try CameraColorItems.read(url)
        precondition(boundaryXML.observations.contains { $0.raw == "V-Log" })
        try rejects(xmlMovie(65537))
        print("Boundary reads: MVTG", boundary.bytesRead, "XML", boundaryXML.bytesRead)
        for size in [0, 17, 18, 4096, 262145] {
            precondition(CameraColorItems.fujiMode(Data(repeating: 255, count: size)) == nil)
        }
        for xml in ["<Gamma>V-Log</Gamma>", "<!DOCTYPE x><x/>", "<ClipMain/>"] {
            precondition(CameraColorItems.panasonic(xml).isEmpty)
        }
        let cases = [("V-Log","V-Gamut",true), ("Cinelike D2","BT.709",true),
                     ("F-Log","BT.709",false), ("F-Log2","BT.709",false), ("BT.709","BT.709",false)]
        let paths = Array(CommandLine.arguments.dropFirst())
        precondition(paths.isEmpty || paths.count == cases.count)
        for (path, expected) in zip(paths, cases) {
            let video = await MediaExtractor.extractVideoMetadata(from: URL(fileURLWithPath: path))
            let color = video?.colorMetadata
            let gamma = color?.presentationValue(.gamma) ?? color?.presentationValue(.transfer)
            let gamut = color?.presentationValue(.captureGamut)
            precondition(gamma == expected.0 && (gamut ?? color?.presentationValue(.primaries)) == expected.1)
            precondition((gamut != nil) == expected.2)
            print(expected.0, expected.1)
        }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 { print("Camera suite process peak RSS:", usage.ru_maxrss, "bytes") }
        print("Camera color checks passed")
    }
}
