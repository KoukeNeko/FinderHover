// Synthetic ISO BMFF/CTMD fixtures exercise the production CRM reader.
// Optional arguments are original CRM files used for separate real-file checks.
import Foundation

@main struct CanonCRMTests {
    static func be(_ value: UInt64, _ count: Int = 4) -> Data {
        Data((0..<count).reversed().map { UInt8((value >> ($0 * 8)) & 0xff) })
    }
    static func le(_ value: UInt64, _ count: Int = 4) -> Data {
        Data((0..<count).map { UInt8((value >> ($0 * 8)) & 0xff) })
    }
    static func box(_ type: String, _ payload: Data) -> Data {
        be(UInt64(payload.count + 8)) + Data(type.utf8) + payload
    }
    static func pack(_ gamma: UInt8 = 0xff, _ space: UInt8 = 0xff,
                     version: UInt16 = 0x0103, length: Int = 108) -> Data {
        precondition(length >= 31)
        var result = Data(repeating: 0, count: length)
        result.replaceSubrange(0..<4, with: le(UInt64(length)))
        result.replaceSubrange(4..<8, with: le(0x04000007))
        result.replaceSubrange(8..<10, with: le(UInt64(version), 2))
        result[28] = 0xff // CP_Preset unavailable, while gamma/space remain present.
        result[29] = gamma
        result[30] = space
        return result
    }
    static func sample(_ records: [Data]) -> Data { records.reduce(into: Data()) { $0 += $1 } }

    static func movie(_ samples: [Data], descriptionTypes: [String] = ["ctmd"],
                      descriptionIndex: Int = 1, offsetAdjustment: Int = 0,
                      corruptStsdCount: UInt32? = nil) -> Data {
        func makeMovie(_ chunkOffset: UInt64) -> Data {
            let descriptions = descriptionTypes.map { box($0, Data(repeating: 0, count: 8)) }.reduce(into: Data()) { $0 += $1 }
            let stsd = box("stsd", be(0) + be(UInt64(corruptStsdCount ?? UInt32(descriptionTypes.count))) + descriptions)
            let stsz = box("stsz", be(0) + be(0) + be(UInt64(samples.count)) + samples.map { be(UInt64($0.count)) }.reduce(into: Data()) { $0 += $1 })
            let stsc = box("stsc", be(0) + be(1) + be(1) + be(UInt64(samples.count)) + be(UInt64(descriptionIndex)))
            let stco = box("stco", be(0) + be(1) + be(chunkOffset))
            return box("moov", box("trak", box("mdia", box("minf", box("stbl", stsd + stsz + stsc + stco)))))
        }
        let firstMovie = makeMovie(0)
        let mdatHeaderBytes = 8
        let signedOffset = firstMovie.count + mdatHeaderBytes + offsetAdjustment
        let offset = UInt64(max(0, signedOffset))
        return makeMovie(offset) + box("mdat", samples.reduce(into: Data()) { $0 += $1 })
    }

    static func expectMalformed(_ data: Data, _ url: URL) throws {
        try data.write(to: url)
        do {
            _ = try CanonCRMCustomPicture.read(url)
            preconditionFailure("Malformed CRM fixture was accepted")
        } catch is CancellationError { preconditionFailure("Unexpected cancellation") }
        catch { }
    }

    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("finderhover-crm-\(UUID().uuidString).crm")
        defer { try? FileManager.default.removeItem(at: temp) }
        let fifo = temp.deletingPathExtension().appendingPathExtension("fifo.crm")
        precondition(mkfifo(fifo.path, 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: fifo) }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            precondition((try? CanonCRMCustomPicture.read(fifo)) == nil)
            done.signal()
        }
        precondition(done.wait(timeout: .now() + 2) == .success, "CRM blocked opening FIFO")
        func parse(_ bytes: Data) throws -> CanonCRMCustomPicture.Result {
            try bytes.write(to: temp)
            return try CanonCRMCustomPicture.read(temp)
        }

        let log3Cinema = pack(9, 3)
        let expected = try parse(movie([sample([log3Cinema])]))
        precondition(expected.gamma == ["09"] && expected.colorSpace == ["03"] && expected.samplesRead == 1)
        precondition(expected.menuVersion == "0103")
        precondition(expected.bytesRead < 4096)

        let log2BT2020 = try parse(movie([sample([pack(0, 1)])]))
        precondition(log2BT2020.gamma == ["00"] && log2BT2020.colorSpace == ["01"])
        let log2Model = CanonCRMCustomPictureMetadata(gamma: log2BT2020.gamma,
            colorSpace: log2BT2020.colorSpace, menuVersion: log2BT2020.menuVersion)
        precondition(log2Model.display(log2Model.gamma) == "Canon Log 2")

        let v16 = try parse(movie([sample([pack(0, 3, version: 0x0106, length: 128)])]))
        precondition(v16.gamma == ["00"] && v16.colorSpace == ["03"] && v16.menuVersion == "0106")
        precondition(v16.unsupportedMenuVersions.isEmpty)
        let v16Model = CanonCRMCustomPictureMetadata(gamma: v16.gamma,
            colorSpace: v16.colorSpace, menuVersion: v16.menuVersion)
        precondition(v16Model.display(v16Model.gamma) == "0x00")
        precondition(v16Model.display(v16Model.colorSpace, colorSpace: true) == "0x03")

        precondition(v16Model.presentation(v16Model.gamma) == nil)
        precondition(v16Model.presentation(v16Model.colorSpace, colorSpace: true) == nil)
        precondition(v16Model.gamma == ["00"] && v16Model.colorSpace == ["03"])
        let v13Model = CanonCRMCustomPictureMetadata(gamma: expected.gamma,
            colorSpace: expected.colorSpace, menuVersion: expected.menuVersion)
        precondition(v13Model.presentation(v13Model.gamma) == "Canon Log 3")
        precondition(v13Model.presentation(v13Model.colorSpace, colorSpace: true) == "Cinema Gamut")
        for code in ["00", "03", "7e", "ff"] {
            precondition(v16Model.presentation([code]) == nil)
            precondition(v16Model.presentation([code], colorSpace: true) == nil)
        }

        let missingPreset = try parse(movie([sample([pack(9, 3)])]))
        precondition(missingPreset.gamma == ["09"] && missingPreset.colorSpace == ["03"])
        let missingGamma = try parse(movie([sample([pack(0xff, 3)])]))
        precondition(missingGamma.gamma.isEmpty && !missingGamma.gammaComplete && missingGamma.colorSpace == ["03"])
        let missingColorSpace = try parse(movie([sample([pack(9, 0xff)])]))
        precondition(missingColorSpace.gamma == ["09"] && missingColorSpace.colorSpace.isEmpty)
        let unavailable = try parse(movie([sample([pack()])]))
        precondition(unavailable.gamma.isEmpty && unavailable.colorSpace.isEmpty)

        let unknownCodes = try parse(movie([sample([pack(0x7e, 0x7d)])]))
        precondition(unknownCodes.gamma == ["7e"] && unknownCodes.colorSpace == ["7d"])
        let v16UnknownCodes = try parse(movie([sample([pack(0x7e, 0x7d, version: 0x0106, length: 128)])]))
        let v16UnknownModel = CanonCRMCustomPictureMetadata(gamma: v16UnknownCodes.gamma,
            colorSpace: v16UnknownCodes.colorSpace, menuVersion: v16UnknownCodes.menuVersion)
        precondition(v16UnknownModel.display(v16UnknownModel.gamma) == "0x7e")
        precondition(v16UnknownModel.display(v16UnknownModel.colorSpace, colorSpace: true) == "0x7d")
        let unknownVersion = try parse(movie([sample([pack(9, 3, version: 0x0104)])]))
        precondition(unknownVersion.gamma.isEmpty && unknownVersion.colorSpace.isEmpty)
        precondition(!unknownVersion.gammaComplete && !unknownVersion.colorSpaceComplete)
        precondition(unknownVersion.unsupportedMenuVersions == ["0104"])
        let mixedVersions = try parse(movie([sample([pack(9, 3), pack(0, 3, version: 0x0104, length: 128)])]))
        let mixedVersionModel = CanonCRMCustomPictureMetadata(gamma: mixedVersions.gamma,
            colorSpace: mixedVersions.colorSpace, menuVersion: mixedVersions.menuVersion,
            gammaComplete: mixedVersions.gammaComplete, colorSpaceComplete: mixedVersions.colorSpaceComplete)
        precondition(mixedVersions.gamma == ["09"] && mixedVersions.menuVersion == nil)
        precondition(mixedVersionModel.display(mixedVersionModel.gamma) == nil)
        precondition(mixedVersionModel.display(mixedVersionModel.colorSpace, colorSpace: true) == nil)
        let duplicate = try parse(movie([sample([pack(9, 3), pack(9, 3)])]))
        precondition(duplicate.gamma == ["09"] && duplicate.colorSpace == ["03"])
        let conflicting = try parse(movie([sample([pack(9, 3)]), sample([pack(9, 2)])]))
        precondition(conflicting.gamma == ["09"] && conflicting.colorSpace == ["02", "03"])
        let versionConflict = try parse(movie([sample([pack(9, 3)]),
            sample([pack(0, 3, version: 0x0106, length: 128)])]))
        precondition(versionConflict.menuVersion == nil && versionConflict.gamma == ["00", "09"])
        let versionConflictModel = CanonCRMCustomPictureMetadata(gamma: versionConflict.gamma,
            colorSpace: versionConflict.colorSpace, menuVersion: versionConflict.menuVersion)
        precondition(versionConflictModel.display(versionConflictModel.gamma) == "0x00, 0x09")
        let noCPRecord = try parse(movie([sample([le(8) + le(0x12345678)])]))
        precondition(noCPRecord.gamma.isEmpty && noCPRecord.colorSpace.isEmpty)
        precondition(!noCPRecord.gammaComplete && !noCPRecord.colorSpaceComplete)
        for packs in [[pack(9, 3), pack(0xff, 3)], [pack(0xff, 3), pack(9, 3)],
                      [pack(9, 3), pack(9, 0xff)]] {
            let together = try parse(movie([sample(packs)]))
            let separate = try parse(movie(packs.map { sample([$0]) }))
            precondition(together.gamma == separate.gamma && together.colorSpace == separate.colorSpace)
            precondition(together.gammaComplete == separate.gammaComplete && together.colorSpaceComplete == separate.colorSpaceComplete)
            try movie([sample(packs)]).write(to: temp)
            let partial = await MediaExtractor.extractVideoMetadata(from: temp)
            let picture = partial?.canonCRMCustomPicture
            precondition(picture?.presentation(together.gamma) == (together.gammaComplete ? "Canon Log 3" : nil))
            precondition(picture?.presentation(together.colorSpace, colorSpace: true) == (together.colorSpaceComplete ? "Cinema Gamut" : nil))
        }
        let partialTemporal = try parse(movie([sample([pack(9, 3)]), sample([pack(0xff, 3)])]))
        let partialTemporalModel = CanonCRMCustomPictureMetadata(gamma: partialTemporal.gamma,
            colorSpace: partialTemporal.colorSpace, menuVersion: partialTemporal.menuVersion,
            gammaComplete: partialTemporal.gammaComplete, colorSpaceComplete: partialTemporal.colorSpaceComplete)
        precondition(partialTemporal.gamma == ["09"] && !partialTemporal.gammaComplete)
        precondition(partialTemporalModel.display(partialTemporalModel.gamma) == nil)
        precondition(partialTemporalModel.display(partialTemporalModel.colorSpace, colorSpace: true) == "Cinema Gamut")

        // The sample-description index must select the CTMD description.
        let secondDescription = try parse(movie([sample([pack(9, 3)])], descriptionTypes: ["zzzz", "CTMD"], descriptionIndex: 2))
        precondition(secondDescription.gamma == ["09"] && secondDescription.colorSpace == ["03"])
        let wrongDescription = try parse(movie([sample([pack(9, 3)])], descriptionTypes: ["zzzz", "ctmd"], descriptionIndex: 1))
        precondition(wrongDescription.gamma.isEmpty && wrongDescription.colorSpace.isEmpty)

        var checks = 0
        try movie([sample([pack(9, 3)])]).write(to: temp)
        do {
            _ = try CanonCRMCustomPicture.read(temp, shouldCancel: { checks += 1; return checks > 3 })
            preconditionFailure("Cancellation was not honored")
        } catch is CancellationError { precondition(checks > 3) }

        // Synthetic sparse 1 GiB mdat: metadata stays near EOF and the parser must
        // follow stco directly rather than reading the intervening media payload.
        let sparseURL = FileManager.default.temporaryDirectory.appendingPathComponent("finderhover-crm-sparse-\(UUID().uuidString).crm")
        defer { try? FileManager.default.removeItem(at: sparseURL) }
        let sparsePayload = sample([pack(9, 3)])
        let gap = UInt64(1) << 30
        let emptyMovie = movie([sparsePayload], offsetAdjustment: 0)
        let moovLength = Int(emptyMovie.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        let sparseOffset = UInt64(moovLength + 8) + gap
        let sparseMovie = movie([sparsePayload], offsetAdjustment: Int(gap))
        precondition(FileManager.default.createFile(atPath: sparseURL.path, contents: nil))
        let handle = try FileHandle(forWritingTo: sparseURL)
        try handle.write(contentsOf: Data(sparseMovie.prefix(moovLength)))
        try handle.write(contentsOf: be(0) + Data("mdat".utf8)) // size 0 extends to EOF
        try handle.seek(toOffset: sparseOffset)
        try handle.write(contentsOf: sparsePayload)
        try handle.close()
        let sparseResult = try CanonCRMCustomPicture.read(sparseURL)
        precondition(sparseResult.gamma == ["09"] && sparseResult.bytesRead < 4096)
        print("CRM sparse metadata: \(sparseResult.bytesRead) bytes read; 1 GiB mdat not scanned")

        let tinyUnknownRecord = le(8) + le(0x12345678)
        let fullSample = sample(Array(repeating: tinyUnknownRecord, count: 256))
        let recordBudgetFixture = movie(Array(repeating: fullSample, count: 257))
        do {
            _ = try parse(recordBudgetFixture)
            preconditionFailure("Global record budget was not enforced")
        } catch {
            precondition(String(describing: error) == "budget", "Expected budget error, got \(error)")
        }
        let sampleBudgetFixture = movie(Array(repeating: sample([pack(9, 3)]), count: 4097))
        do {
            _ = try parse(sampleBudgetFixture)
            preconditionFailure("Sample-count budget was not enforced")
        } catch {
            precondition(String(describing: error) == "budget", "Expected budget error, got \(error)")
        }

        try expectMalformed(Data([0, 0, 0, 4]) + Data("moov".utf8), temp)
        try expectMalformed(movie([sample([pack(9, 3)])]).dropLast(), temp)
        try expectMalformed(movie([sample([pack(9, 3)])], offsetAdjustment: -16), temp)
        try expectMalformed(movie([sample([pack(9, 3)])], corruptStsdCount: 2), temp)
        try expectMalformed(movie([sample([pack(9, 3, length: 107)])]), temp)
        try expectMalformed(movie([sample([pack(0, 3, version: 0x0106, length: 120)])]), temp)
        try expectMalformed(movie([sample([pack(9, 3)])]).prefix(32), temp)

        // Verify the production extraction route and model provenance on a fixture.
        try movie([sample([pack(9, 3)])]).write(to: temp)
        let extracted = await MediaExtractor.extractVideoMetadata(from: temp)
        precondition(extracted?.canonCRMCustomPicture?.display(extracted!.canonCRMCustomPicture!.gamma) == "Canon Log 3")
        precondition(extracted?.canonCRMCustomPicture?.display(extracted!.canonCRMCustomPicture!.colorSpace, colorSpace: true) == "Cinema Gamut")
        precondition(extracted?.containerFormat == "Cinema RAW Light")

        let originalPaths = Array(CommandLine.arguments.dropFirst())
        if originalPaths.isEmpty {
            print("CRM originals not supplied; synthetic container tests only")
        }
        for path in originalPaths {
            let url = URL(fileURLWithPath: path)
            let start = ContinuousClock.now
            let result = try CanonCRMCustomPicture.read(url)
            let elapsed = start.duration(to: .now)
            let customPicture = CanonCRMCustomPictureMetadata(gamma: result.gamma, colorSpace: result.colorSpace, menuVersion: result.menuVersion)
            let gammaNames = customPicture.display(result.gamma) ?? "<missing>"
            let colorNames = customPicture.display(result.colorSpace, colorSpace: true) ?? "<missing>"
            let app = await MediaExtractor.extractVideoMetadata(from: url)
            precondition(result.samplesRead > 0 && result.bytesRead > 0)
            precondition(app?.canonCRMCustomPicture != nil)
            if result.menuVersion == "0106" {
                precondition(app?.canonCRMCustomPicture?.presentation(result.gamma) == nil)
                precondition(app?.canonCRMCustomPicture?.presentation(result.colorSpace, colorSpace: true) == nil)
            }
            print("Original \(url.lastPathComponent): samples=\(result.samplesRead), bytes=\(result.bytesRead), time=\(elapsed), gamma=\(gammaNames), colorSpace=\(colorNames), unsupportedMenuVersions=\(result.unsupportedMenuVersions), MediaExtractor=\(app?.canonCRMCustomPicture != nil ? "present" : "absent")")
        }
        print("Canon CRM: synthetic parser, malformed-input, cancellation, sparse-file, and MediaExtractor tests passed")
    }
}
