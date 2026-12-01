import CoreMedia
import Foundation

nonisolated enum CoreMediaLogMetadata {
    /// Formats present in the asset. Each classification uses evidence from
    /// one description; mastering data on another track cannot promote PQ.
    static func hdrFormat(tracks: [[CMFormatDescription]], color: VideoColorMetadata?) -> String? {
        var formats: [String] = []
        var allSDR = !tracks.isEmpty && tracks.allSatisfy { !$0.isEmpty }
        let disputedTransfer = color?.state(.transfer) == .conflict
        for track in tracks {
            for desc in track {
                let codec = CMFormatDescriptionGetMediaSubType(desc)
                func item(_ key: CFString) -> Any? { CMFormatDescriptionGetExtension(desc, extensionKey: key) }
                let transfer = item(kCMFormatDescriptionExtension_TransferFunction) as? String
                if transfer != "ITU_R_709_2" && transfer != "ITU_R_601_4" { allSDR = false }
                let atoms = item(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
                let hasDolbyConfig = ["dvcC", "dvvC"].contains { key in
                    guard let record = atoms?[key] as? Data, record.count == 24 else { return false }
                    // Version 1.0 configuration record with an RPU declared.
                    return record[0] == 1 && record[1] == 0 && record[3] & 4 != 0
                }
                let label: String
                if hasDolbyConfig || [0x64766831, 0x64766865, 0x64766131, 0x64766176].contains(codec) { // dvh1, dvhe, dva1, dvav
                    label = "Dolby Vision"
                } else {
                    guard !disputedTransfer else { continue }
                    switch transfer {
                    case "ITU_R_2100_HLG", "ARIB_STD_B67":
                        label = "HLG"
                    case "SMPTE_ST_2084_PQ":
                        guard color?.state(.primaries) != .conflict, color?.state(.matrix) != .conflict,
                              item(kCMFormatDescriptionExtension_ColorPrimaries) as? String == "ITU_R_2020",
                              item(kCMFormatDescriptionExtension_YCbCrMatrix) as? String == "ITU_R_2020",
                              item(kCMFormatDescriptionExtension_BitsPerComponent) as? Int == 10,
                              let mastering = item(kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data,
                              mastering.count == 24,
                              mastering[20..<24].lexicographicallyPrecedes(mastering[16..<20]) else { continue }
                        label = "HDR10"
                    default: continue
                    }
                }
                if !formats.contains(label) { formats.append(label) }
            }
        }
        if !formats.isEmpty { return formats.joined(separator: " / ") }
        // A signal descriptor can stand alone when AVFoundation cannot open MXF.
        if color?.state(.transfer) == .recognized("HLG") { return "HLG" }
        if allSDR, color?.state(.transfer) == .recognized("SDR"), color?.gamma == nil { return "SDR" }
        return nil
    }

    static func extract(tracks: [[CMFormatDescription]], sony: VideoColorMetadata? = nil,
                        nikon: [VideoColorMetadata.Observation] = [],
                        canon: [VideoColorMetadata.Observation] = [],
                        cameraItems: [VideoColorMetadata.Observation] = [],
                        arriMXF: [ARRIMXFColorEncoding.Record] = [], canonMXF: [CanonMXFSignalMetadata.Descriptor] = []) -> VideoColorMetadata? {
        var observations: [VideoColorMetadata.Observation] = (sony?.observations ?? []) + nikon + canon + cameraItems
        observations += arriMXF.flatMap(\.observations)
        for descriptor in canonMXF {
            let origin = VideoColorMetadata.Origin.canonMXFSignal(descriptorOffset: descriptor.offset)
            for (field, values) in descriptor.raw {
                let modelField: VideoColorMetadata.Field
                switch field {
                case .transfer: modelField = .transfer
                case .primaries: modelField = .primaries
                case .matrix: modelField = .matrix
                }
                for raw in values { observations.append(VideoColorMetadata.Observation(origin: origin, field: modelField, raw: raw)) }
            }
        }
        for (track, descriptions) in tracks.enumerated() {
            for (index, description) in descriptions.enumerated() {
                let origin = VideoColorMetadata.Origin.coreMedia(track: track, description: index)
                func collect(_ field: VideoColorMetadata.Field, _ key: CFString) {
                    if let raw = CMFormatDescriptionGetExtension(description, extensionKey: key) as? String {
                        observations.append(.init(origin: origin, field: field, raw: raw))
                    }
                }
                collect(.primaries, kCMFormatDescriptionExtension_ColorPrimaries)
                collect(.transfer, kCMFormatDescriptionExtension_TransferFunction)
                collect(.matrix, kCMFormatDescriptionExtension_YCbCrMatrix)
                if #available(macOS 14.2, *) {
                    collect(.gamma, kCMFormatDescriptionExtension_LogTransferFunction)
                }
            }
        }
        var origins: Set<VideoColorMetadata.Origin> = [.coreMedia(track: 0, description: 0)]
        if tracks.count == 1 && tracks[0].count == 1 { origins.formUnion([.sonyNRTM, .nikonPictureControl, .panasonicXML, .fujiMVTG]) }
        // Canon values summarize only a fully examined metadata track and one
        // video representation. Incomplete observations remain queryable.
        let canonTracks = Set(canon.compactMap { item -> Int? in
            if case .canonAcquisition(let track, _) = item.origin { return track }
            return nil
        })
        let lookTracks = Set(canon.compactMap { item -> Int? in
            if case .canonLook(let track, _) = item.origin { return track }
            return nil
        })
        let allCanonTracks = canonTracks.union(lookTracks)
        if tracks.count == 1, tracks[0].count == 1 {
            if allCanonTracks.count == 1, let canonTrack = allCanonTracks.first {
                for item in canon {
                    if case .canonAcquisition(let track, true) = item.origin,
                       track == canonTrack { origins.insert(item.origin) }
                    if case .canonLook(let track, true) = item.origin,
                       track == canonTrack { origins.insert(item.origin) }
                }
            }
        }
        // This movie-level key also stands alone when AVFoundation has no descriptions.
        if tracks.isEmpty || (tracks.count == 1 && tracks[0].count <= 1) { origins.insert(.arriQuickTime) }
        if (tracks.isEmpty || (tracks.count == 1 && tracks[0].count <= 1)), arriMXF.count == 1,
           let record = arriMXF.first {
            origins.insert(.arriMXF(localSetOffset: record.localSetOffset))
        }
        // LinkedTrackID is local to an MXF source package. AV track indices
        // alone cannot establish a descriptor-to-format-description link.
        let singleRepresentation = tracks.isEmpty || (tracks.count == 1 && tracks[0].count <= 1)
        let separateTracks = Set(canonMXF.compactMap(\.linkedTrackID)).count > 1
        let maySummarize = singleRepresentation && !separateTracks
        if maySummarize {
            for descriptor in canonMXF { origins.insert(.canonMXFSignal(descriptorOffset: descriptor.offset)) }
        }
        var disputed: Set<VideoColorMetadata.Field> = []
        for (field, modelField) in [(CanonMXFSignalMetadata.Field.transfer, VideoColorMetadata.Field.transfer),
                                    (.primaries, .primaries), (.matrix, .matrix)] {
            let declarations = canonMXF.map { $0.raw[field] ?? [] }
            guard declarations.contains(where: { !$0.isEmpty }) else { continue }
            if !maySummarize || Set(declarations).count > 1 || declarations.contains(where: { $0.count > 1 }) {
                disputed.insert(modelField)
            }
        }
        return VideoColorMetadata(observations: observations, summaryOrigins: origins, disputedSignalFields: disputed)
    }
}
