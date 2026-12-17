//
//  MediaExtractor.swift
//  FinderHover
//
//  Media metadata extraction functions (Image, Video, Audio)
//

import Foundation
import AppKit
import ImageIO
import AVFoundation

// MARK: - Media Metadata Extractor

nonisolated enum MediaExtractor {

    /// Matches a 4-digit year in 1900-2099. Compiled once: hoisted out of the
    /// metadata-scanning loops in extractAudioMetadata where it was previously
    /// recompiled per metadata item.
    private static let yearRegex = try? NSRegularExpression(pattern: #"\b(19|20)\d{2}\b"#)

    // MARK: - EXIF Data Extraction

    static func extractEXIFData(from url: URL) -> EXIFData? {
        // Check if file is an image by extension (including WebP and AVIF)
        let imageExtensions = ["jpg", "jpeg", "png", "tiff", "tif", "heic", "heif", "raw", "cr2", "nef", "arw", "dng", "webp", "avif"]
        guard let ext = url.pathExtension.lowercased() as String?,
              imageExtensions.contains(ext) else {
            return nil
        }

        // Create image source from file
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        // Get image properties
        guard let imageProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any] else {
            return nil
        }

        // Extract EXIF dictionary
        let exifDict = imageProperties[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiffDict = imageProperties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let gpsDict = imageProperties[kCGImagePropertyGPSDictionary as String] as? [String: Any]

        // Extract camera and lens info
        var camera: String? = nil
        if let make = tiffDict?[kCGImagePropertyTIFFMake as String] as? String,
           let model = tiffDict?[kCGImagePropertyTIFFModel as String] as? String {
            camera = "\(make) \(model)".trimmingCharacters(in: .whitespaces)
        } else if let model = tiffDict?[kCGImagePropertyTIFFModel as String] as? String {
            camera = model
        }

        let lens = exifDict?[kCGImagePropertyExifLensModel as String] as? String

        // Extract focal length
        var focalLength: String? = nil
        if let fl = exifDict?[kCGImagePropertyExifFocalLength as String] as? Double {
            focalLength = String(format: "%.0fmm", fl)
        }

        // Extract aperture (f-number)
        var aperture: String? = nil
        if let fNumber = exifDict?[kCGImagePropertyExifFNumber as String] as? Double {
            aperture = String(format: "f/%.1f", fNumber)
        }

        // Extract shutter speed (exposure time)
        var shutterSpeed: String? = nil
        if let exposureTime = exifDict?[kCGImagePropertyExifExposureTime as String] as? Double,
           exposureTime > 0 {
            if exposureTime < 1 {
                shutterSpeed = String(format: "1/%.0f", 1.0 / exposureTime)
            } else {
                shutterSpeed = String(format: "%.1fs", exposureTime)
            }
        }

        // Extract ISO
        var iso: String? = nil
        if let isoArray = exifDict?[kCGImagePropertyExifISOSpeedRatings as String] as? [Int],
           let isoValue = isoArray.first {
            iso = "ISO \(isoValue)"
        }

        // Extract date taken
        var dateTaken: String? = nil
        if let dateString = exifDict?[kCGImagePropertyExifDateTimeOriginal as String] as? String {
            dateTaken = DateFormatters.parseAndFormatExifDate(dateString)
        }

        // Extract image dimensions
        var imageSize: String? = nil
        if let width = imageProperties[kCGImagePropertyPixelWidth as String] as? Int,
           let height = imageProperties[kCGImagePropertyPixelHeight as String] as? Int {
            imageSize = "\(width) × \(height)"
        }

        // Extract color space
        var colorSpace: String? = nil
        if let colorModel = imageProperties[kCGImagePropertyColorModel as String] as? String {
            colorSpace = colorModel
        }

        // Extract GPS location
        var gpsLocation: String? = nil
        if let lat = gpsDict?[kCGImagePropertyGPSLatitude as String] as? Double,
           let latRef = gpsDict?[kCGImagePropertyGPSLatitudeRef as String] as? String,
           let lon = gpsDict?[kCGImagePropertyGPSLongitude as String] as? Double,
           let lonRef = gpsDict?[kCGImagePropertyGPSLongitudeRef as String] as? String {
            gpsLocation = String(format: "%.6f°%@, %.6f°%@", lat, latRef, lon, lonRef)
        }

        // Extract color profile (Display P3, sRGB, Adobe RGB, Rec.2020)
        var colorProfile: String? = nil
        if let profileName = imageProperties[kCGImagePropertyProfileName as String] as? String {
            colorProfile = profileName
        } else if let iccProfile = imageProperties["ProfileName"] as? String {
            colorProfile = iccProfile
        }

        // Extract bit depth
        var bitDepth: Int? = nil
        if let depth = imageProperties[kCGImagePropertyDepth as String] as? Int {
            bitDepth = depth
        }

        // Check for HDR gain map (HEIC/AVIF specific)
        var hasHDRGainMap: Bool? = nil
        var hdrFormat: String? = nil

        // Check HEIC-specific properties for HDR
        if let heicsDict = imageProperties["{HEICS}"] as? [String: Any] {
            // Check for HDR gain map
            if heicsDict["HasHDRGainMap"] as? Bool == true ||
               heicsDict["HDRGainMapVersion"] != nil {
                hasHDRGainMap = true
            }
        }

        // Check for auxiliary images (HDR gain map is stored as auxiliary)
        let auxDataCount = CGImageSourceGetCount(imageSource)
        if auxDataCount > 1 {
            // Multiple images might indicate HDR gain map
            for i in 1..<auxDataCount {
                if let auxProps = CGImageSourceCopyPropertiesAtIndex(imageSource, i, nil) as? [String: Any] {
                    if auxProps[kCGImagePropertyImageCount as String] != nil {
                        // Has auxiliary data
                        if hasHDRGainMap == nil {
                            hasHDRGainMap = true
                        }
                    }
                }
            }
        }

        // Determine HDR format from color profile and transfer function
        if let profile = colorProfile {
            let profileLower = profile.lowercased()
            if profileLower.contains("bt.2100") || profileLower.contains("rec.2100") {
                if profileLower.contains("hlg") {
                    hdrFormat = "HLG"
                } else if profileLower.contains("pq") {
                    hdrFormat = "HDR10"
                }
            } else if profileLower.contains("display p3") {
                // P3 with high bit depth might be HDR
                if let depth = bitDepth, depth > 8 {
                    hdrFormat = "HDR (P3)"
                }
            } else if profileLower.contains("bt.2020") || profileLower.contains("rec.2020") {
                hdrFormat = "HDR (BT.2020)"
            }
        }

        // Check for Dolby Vision in MakerNote (for some cameras)
        if let makerNote = exifDict?[kCGImagePropertyExifMakerNote as String] as? Data {
            let makerNoteString = String(data: makerNote, encoding: .ascii) ?? ""
            if makerNoteString.contains("Dolby") {
                hdrFormat = "Dolby Vision"
            }
        }

        // Only return EXIF data if at least one field has data
        let exifData = EXIFData(
            camera: camera,
            lens: lens,
            focalLength: focalLength,
            aperture: aperture,
            shutterSpeed: shutterSpeed,
            iso: iso,
            dateTaken: dateTaken,
            imageSize: imageSize,
            colorSpace: colorSpace,
            gpsLocation: gpsLocation,
            colorProfile: colorProfile,
            bitDepth: bitDepth,
            hasHDRGainMap: hasHDRGainMap,
            hdrFormat: hdrFormat
        )

        return exifData.hasData ? exifData : nil
    }

    // MARK: - Video Metadata Extraction

    static func inspectionAsset(for url: URL) -> AVURLAsset? {
        guard (try? QuickTimeMovieMetadata.allowsLocalInspection(url)) == true else { return nil }
        return AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    static func extractVideoMetadata(from url: URL) async -> VideoMetadata? {
        guard !Task.isCancelled else { return nil }
        if url.pathExtension.lowercased() == "crm" {
            async let metadata: VideoMetadata? = {
                guard let result=try? CanonCRMCustomPicture.read(url,shouldCancel:{Task.isCancelled}),
                      !result.gamma.isEmpty || !result.colorSpace.isEmpty else{return nil}
                return VideoMetadata(duration:nil,resolution:nil,codec:nil,frameRate:nil,bitrate:nil,
                    videoTracks:nil,audioTracks:nil,hdrFormat:nil,colorPrimaries:nil,transferFunction:nil,
                    canonCRMCustomPicture:CanonCRMCustomPictureMetadata(gamma:result.gamma,colorSpace:result.colorSpace,
                        menuVersion:result.menuVersion,gammaComplete:result.gammaComplete,colorSpaceComplete:result.colorSpaceComplete,
                        trackIndices:result.trackIndices),
                    chapterCount:nil,subtitleTracks:nil,attachmentCount:nil,containerFormat:"Cinema RAW Light")
            }()
            let value = await metadata
            return Task.isCancelled ? nil : value
        }
        if url.pathExtension.lowercased() == "braw" {
            async let metadata = readBlackmagicViewing(from: url)
            let value = await metadata
            return Task.isCancelled ? nil : value
        }
        let ext = url.pathExtension.lowercased()
        // INSV is not sent to AVFoundation: the verified X5 sample is not
        // accepted there. Expose only fields read from the Insta360 trailer.
        if ext == "insv" {
            guard !Task.isCancelled,
                  let result = try? Insta360ColorMetadata.read(url, shouldCancel: { Task.isCancelled }),
                  result.recognized else { return nil }
            guard !Task.isCancelled else { return nil }
            return metadataOnlyVideoMetadata(goProResult: nil, insta360Result: result,
                                             containerFormat: "Insta360 INSV")
        }
        // Check if file is a video by extension
        let videoExtensions = ["mp4", "mov", "qt", "m4v", "avi", "mkv", "flv", "wmv", "webm", "mpeg", "mpg", "3gp", "mts", "m2ts", "mxf"]
        guard videoExtensions.contains(ext) else {
            return nil
        }

        // Check the small trailer before asking AVFoundation to inspect the
        // container. A failed AVFoundation open can still yield color metadata.
        async let insta360Task: Insta360ColorMetadata.Result? = {
            guard ext == "mp4", !Task.isCancelled,
                  let result = try? Insta360ColorMetadata.read(url, shouldCancel: { Task.isCancelled }),
                  result.recognized else { return nil }
            return result
        }()
        async let goProTask: GoProGPMFColorMetadata.Result? = {
            guard ext == "mp4", !Task.isCancelled else { return nil }
            guard let result = try? GoProGPMFColorMetadata.read(url, shouldCancel: { Task.isCancelled }),
                  !result.globals.isEmpty || !result.tracks.isEmpty else { return nil }
            return result
        }()
        async let djiTask: DJIColorMetadata.Result? = {
            guard ["mp4", "mov", "qt"].contains(ext), !Task.isCancelled else { return nil }
            guard let result = try? DJIColorMetadata.read(url, shouldCancel: { Task.isCancelled }),
                  !result.globals.isEmpty || !result.tracks.isEmpty else { return nil }
            return result
        }()
        guard let asset = inspectionAsset(for: url) else {
            let goProResult = await goProTask
            let insta360Result = await insta360Task
            let djiResult = await djiTask
            guard !Task.isCancelled else { return nil }
            return metadataOnlyVideoMetadata(goProResult: goProResult, insta360Result: insta360Result,
                                             djiResult: djiResult,
                                             containerFormat: ext == "mov" || ext == "qt" ? "QuickTime Movie" : "MPEG-4")
        }
        async let cameraItems: [VideoColorMetadata.Observation] = {
            guard ["mp4", "mov", "qt", "m4v"].contains(ext) else { return [] }
            return (try? CameraColorItems.read(url).observations) ?? []
        }()
        async let sonyColorMetadataTask = extractSonyColorMetadata(from: url, fileExtension: ext)

        async let canonTask: [VideoColorMetadata.Observation] = {
            guard ["mp4", "mov", "qt"].contains(ext) else { return [VideoColorMetadata.Observation]() }
            return (try? CanonAcquisitionMetadata.read(url, shouldCancel: { Task.isCancelled }).observations) ?? []
        }()

        async let arriTask: [VideoColorMetadata.Observation] = {
            guard ext == "mov" else { return [VideoColorMetadata.Observation]() }
            return (try? ARRIRecordedGamma.read(url).values.map {
                VideoColorMetadata.Observation(origin: .arriQuickTime, field: .gamma, raw: $0)
            }) ?? []
        }()

        async let arriMXFTask: [ARRIMXFColorEncoding.Record] = {
            guard ext == "mxf", let result = try? ARRIMXFColorEncoding.read(url) else { return [ARRIMXFColorEncoding.Record]() }
            return result.records
        }()

        async let canonMXFTask: [CanonMXFSignalMetadata.Descriptor] = {
            guard ext == "mxf", !Task.isCancelled,
                  let result = try? CanonMXFSignalMetadata.read(url, shouldCancel: { Task.isCancelled }) else { return [CanonMXFSignalMetadata.Descriptor]() }
            return result.descriptors
        }()

        async let nikonTask: [VideoColorMetadata.Observation] = {
            guard ["qt", "mov", "mp4"].contains(ext) else { return [VideoColorMetadata.Observation]() }
            return NikonPictureControl.read(url)?.observations ?? []
        }()

        // Extract duration. A failed load degrades to no duration, matching the
        // prior guard that ignored non-finite/non-positive values.
        var duration: String? = nil
        if let assetDuration = try? await asset.load(.duration) {
            let durationSeconds = CMTimeGetSeconds(assetDuration)
            if durationSeconds.isFinite && durationSeconds > 0 {
                let hours = Int(durationSeconds) / 3600
                let minutes = Int(durationSeconds) % 3600 / 60
                let seconds = Int(durationSeconds) % 60

                if hours > 0 {
                    duration = String(format: "%d:%02d:%02d", hours, minutes, seconds)
                } else {
                    duration = String(format: "%d:%02d", minutes, seconds)
                }
            }
        }

        // Extract video track information
        var resolution: String? = nil
        var codec: String? = nil
        var frameRate: String? = nil
        var videoTrackCount = 0
        var audioTrackCount = 0

        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        videoTrackCount = videoTracks.count

        // Format descriptions of the primary video track, loaded once and reused
        // for codec and HDR detection below.
        var trackDescriptions: [[CMFormatDescription]] = []
        for track in videoTracks {
            trackDescriptions.append((try? await track.load(.formatDescriptions)) ?? [])
        }
        let videoFormatDescriptions = trackDescriptions.first ?? []

        if let videoTrack = videoTracks.first {
            // Get resolution
            if let naturalSize = try? await videoTrack.load(.naturalSize),
               let preferredTransform = try? await videoTrack.load(.preferredTransform) {
                let size = naturalSize.applying(preferredTransform)
                let width = abs(Int(size.width))
                let height = abs(Int(size.height))
                resolution = "\(width) × \(height)"
            }

            // Get frame rate
            if let fps = try? await videoTrack.load(.nominalFrameRate), fps > 0 {
                frameRate = String(format: "%.0f fps", fps)
            }

            // Get codec
            if let formatDescription = videoFormatDescriptions.first {
                let codecType = CMFormatDescriptionGetMediaSubType(formatDescription)
                let codecString = fourCCToString(codecType)
                codec = codecString
            }
        }

        // Count audio tracks
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        audioTrackCount = audioTracks.count

        // Extract bitrate
        var bitrate: String? = nil
        if let videoTrack = videoTracks.first,
           let estimatedDataRate = try? await videoTrack.load(.estimatedDataRate) {
            let bitrateKbps = estimatedDataRate / 1000
            if bitrateKbps >= 1000 {
                bitrate = String(format: "%.1f Mbps", bitrateKbps / 1000)
            } else {
                bitrate = String(format: "%.0f kbps", bitrateKbps)
            }
        }

        // Extract HDR information
        var colorPrimaries: String? = nil
        var transferFunction: String? = nil
        let sonyColorMetadata = await sonyColorMetadataTask
        let goProResult = await goProTask
        let insta360Result = await insta360Task
        let djiResult = await djiTask
        let coreMediaColorMetadata = CoreMediaLogMetadata.extract(tracks: trackDescriptions, sony: sonyColorMetadata, nikon: await nikonTask,
                                                               canon: await canonTask,
                                                               cameraItems: await cameraItems + arriTask,
                                                               arriMXF: await arriMXFTask, canonMXF: await canonMXFTask)
        let (goProObservations, goProSummaryOrigins) = goProColorObservations(goProResult)
        let captureColorMetadata = combinedColorMetadata(coreMedia: coreMediaColorMetadata,
                                                          goProResult: goProResult,
                                                          insta360Result: insta360Result,
                                                          djiResult: djiResult,
                                                          goProObservations: goProObservations,
                                                          goProSummaryOrigins: goProSummaryOrigins)
        guard !Task.isCancelled else { return nil }
        if ext == "mxf", videoTrackCount == 0,
           captureColorMetadata?.observations.contains(where: { if case .arriMXF = $0.origin { true } else if case .canonMXFSignal = $0.origin { true } else { false } }) != true {
            return nil
        }
        if let primaries = captureColorMetadata?.values(.primaries).first {
            switch primaries.raw {
            case "P3_D65", "P3_DCI": colorPrimaries = "P3"
            default: colorPrimaries = primaries.normalized ?? primaries.raw
            }
        }
        if let transfer = captureColorMetadata?.values(.transfer).first {
            transferFunction = transfer.normalized ?? transfer.raw
        }
        let hdrFormat = CoreMediaLogMetadata.hdrFormat(tracks: trackDescriptions, color: captureColorMetadata)

        // Determine container format
        var containerFormat: String? = nil
        switch ext {
        case "mkv":
            containerFormat = "Matroska (MKV)"
        case "webm":
            containerFormat = "WebM"
        case "mp4", "m4v":
            containerFormat = "MPEG-4"
        case "mov":
            containerFormat = "QuickTime"
        case "avi":
            containerFormat = "AVI"
        case "flv":
            containerFormat = "Flash Video"
        case "wmv":
            containerFormat = "Windows Media"
        case "mpeg", "mpg":
            containerFormat = "MPEG"
        case "3gp":
            containerFormat = "3GPP"
        case "mts", "m2ts":
            containerFormat = "MPEG-2 Transport Stream"
        default:
            containerFormat = ext.uppercased()
        }

        // Extract chapter count (if available)
        var chapterCount: Int? = nil
        let chapterMetadataGroups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["en", "*"])) ?? []
        if !chapterMetadataGroups.isEmpty {
            chapterCount = chapterMetadataGroups.count
        }

        // Extract subtitle track count
        var subtitleTracks: Int? = nil
        let subtitleTrackCount = ((try? await asset.loadTracks(withMediaType: .text)) ?? []).count
        if subtitleTrackCount > 0 {
            subtitleTracks = subtitleTrackCount
        }

        // Also check for closed caption tracks
        let closedCaptionCount = ((try? await asset.loadTracks(withMediaType: .closedCaption)) ?? []).count
        if closedCaptionCount > 0 {
            subtitleTracks = (subtitleTracks ?? 0) + closedCaptionCount
        }

        // Check for embedded artwork/attachments via metadata
        var attachmentCount: Int? = nil
        let commonMetadata = (try? await asset.load(.commonMetadata)) ?? []
        let artworkItems = AVMetadataItem.metadataItems(from: commonMetadata, filteredByIdentifier: .commonIdentifierArtwork)
        if !artworkItems.isEmpty {
            attachmentCount = artworkItems.count
        }

        let metadata = VideoMetadata(
            duration: duration,
            resolution: resolution,
            codec: codec,
            frameRate: frameRate,
            bitrate: bitrate,
            videoTracks: videoTrackCount > 0 ? videoTrackCount : nil,
            audioTracks: audioTrackCount > 0 ? audioTrackCount : nil,
            hdrFormat: hdrFormat,
            colorPrimaries: colorPrimaries,
            transferFunction: transferFunction,
            colorMetadata: captureColorMetadata,
            goProGPMF: goProResult,
            insta360: insta360Result,
            djiColor: djiResult,
            chapterCount: chapterCount,
            subtitleTracks: subtitleTracks,
            attachmentCount: attachmentCount,
            containerFormat: containerFormat
        )
        return metadata.hasData ? metadata : nil
    }

    private static func goProColorObservations(_ result: GoProGPMFColorMetadata.Result?)
        -> ([VideoColorMetadata.Observation], Set<VideoColorMetadata.Origin>) {
        guard let result else { return ([], []) }
        var observations: [VideoColorMetadata.Observation] = []
        var summaryOrigins = Set<VideoColorMetadata.Origin>()
        for global in result.globals {
            let origin = VideoColorMetadata.Origin.goProGlobal
            let items = global.items.filter { $0.key == "PTCL" }
            for item in items {
                observations.append(VideoColorMetadata.Observation(origin: origin,
                    field: ["LOG", "GPLOG2"].contains(item.text) ? .gamma : .colorMode, raw: item.text))
            }
            if global.complete && !items.isEmpty { summaryOrigins.insert(origin) }
        }
        for track in result.tracks {
            let origin = VideoColorMetadata.Origin.goProTimed(track: track.index, complete: track.complete)
            for record in track.records {
                observations.append(VideoColorMetadata.Observation(origin: origin,
                    field: ["LOG", "GPLOG2"].contains(record.raw) ? .gamma : .colorMode, raw: record.raw))
            }
            if track.complete && !track.records.isEmpty { summaryOrigins.insert(origin) }
        }
        return (observations, summaryOrigins)
    }

    private static func insta360ColorObservations(_ result: Insta360ColorMetadata.Result?)
        -> ([VideoColorMetadata.Observation], Set<VideoColorMetadata.Origin>) {
        guard let result, result.recognized else { return ([], []) }
        let origin = VideoColorMetadata.Origin.insta360Trailer(version: result.version ?? 0, indexed: result.indexed)
        let observations = result.observations.compactMap { item -> VideoColorMetadata.Observation? in
            let field: VideoColorMetadata.Field
            let raw: String
            switch item.field {
            case "gamma_mode":
                field = .gamma
                raw = item.text ?? String(decoding: item.bytes, as: UTF8.self)
            case "ColorMode":
                field = .colorMode
                raw = item.number.map(String.init) ?? String(decoding: item.bytes, as: UTF8.self)
            case "VideoColorSpace":
                field = .videoColorSpace
                raw = item.number.map(String.init) ?? String(decoding: item.bytes, as: UTF8.self)
            default: return nil // Model and firmware remain in the full parser result.
            }
            return VideoColorMetadata.Observation(origin: origin, field: field, raw: raw)
        }
        return (observations, result.complete ? [origin] : [])
    }

    private static func djiColorObservations(_ result: DJIColorMetadata.Result?)
        -> ([VideoColorMetadata.Observation], Set<VideoColorMetadata.Origin>) {
        guard let result else { return ([], []) }
        var observations: [VideoColorMetadata.Observation] = []
        var summaryOrigins = Set<VideoColorMetadata.Origin>()
        let hasConflict = result.conflicting
        // A conflict can be summarized only if every relevant source participates.
        // Otherwise filtering out an incomplete track could turn it into a winner.
        let completeConflict = hasConflict && !result.fragmented && result.globals.allSatisfy { $0.mode != nil }
            && result.tracks.allSatisfy { track in
                track.kind == "dbgi" || (track.scanComplete && track.supported && track.declarationAtStart
                    && !track.observations.isEmpty && track.observations.allSatisfy { $0.mode != nil })
            }
        let allowSummary = result.failure == nil && (result.colorConsensusMode != nil || completeConflict)
        for global in result.globals {
            let origin = VideoColorMetadata.Origin.djiQuickTime
            observations.append(VideoColorMetadata.Observation(origin: origin, field: .gamma, raw: global.raw))
            if allowSummary, global.mode != nil { summaryOrigins.insert(origin) }
        }
        for track in result.tracks where track.kind != "dbgi" {
            let schema = track.headers.first?.schema ?? "unknown"
            let origin = VideoColorMetadata.Origin.djiMetadata(schema: schema, track: track.index, complete: track.scanComplete)
            for item in track.observations {
                let field: VideoColorMetadata.Field = (!hasConflict && (item.raw == 0 || item.raw == 1)) ? .colorMode : .gamma
                observations.append(VideoColorMetadata.Observation(origin: origin, field: field, raw: String(item.raw)))
            }
            if allowSummary, track.scanComplete, track.supported, track.declarationAtStart,
               !track.observations.isEmpty, track.observations.allSatisfy({ $0.mode != nil }) {
                summaryOrigins.insert(origin)
            }
        }
        return (observations, summaryOrigins)
    }

    private static func combinedColorMetadata(coreMedia: VideoColorMetadata?,
                                              goProResult: GoProGPMFColorMetadata.Result?,
                                              insta360Result: Insta360ColorMetadata.Result?,
                                              djiResult: DJIColorMetadata.Result? = nil,
                                              goProObservations: [VideoColorMetadata.Observation],
                                              goProSummaryOrigins: Set<VideoColorMetadata.Origin>) -> VideoColorMetadata? {
        let (instaObservations, instaSummaryOrigins) = insta360ColorObservations(insta360Result)
        let (djiObservations, djiSummaryOrigins) = djiColorObservations(djiResult)
        let additions = goProObservations + instaObservations + djiObservations
        let origins = goProSummaryOrigins.union(instaSummaryOrigins).union(djiSummaryOrigins)
        let goProTimedComplete = goProResult.map { $0.timedFailure == nil && $0.tracks.allSatisfy(\.complete) } ?? true
        if let coreMedia {
            return coreMedia.adding(additions, summaryOrigins: origins,
                                    goProTimedComplete: goProTimedComplete,
                                    insta360CaptureMode: insta360Result?.consensusMode)
        }
        return VideoColorMetadata(observations: additions, summaryOrigins: origins,
                                  goProTimedComplete: goProTimedComplete,
                                  insta360CaptureMode: insta360Result?.consensusMode)
    }

    private static func metadataOnlyVideoMetadata(goProResult: GoProGPMFColorMetadata.Result?,
                                                   insta360Result: Insta360ColorMetadata.Result?,
                                                   djiResult: DJIColorMetadata.Result? = nil,
                                                   containerFormat: String) -> VideoMetadata? {
        let hasDJIObservations = djiResult.map {
            !$0.globals.isEmpty || $0.tracks.contains { !$0.observations.isEmpty }
        } ?? false
        guard goProResult != nil || insta360Result?.recognized == true || hasDJIObservations else { return nil }
        let (goProObservations, goProOrigins) = goProColorObservations(goProResult)
        let color = combinedColorMetadata(coreMedia: nil, goProResult: goProResult,
                                          insta360Result: insta360Result,
                                          djiResult: djiResult,
                                          goProObservations: goProObservations,
                                          goProSummaryOrigins: goProOrigins)
        return VideoMetadata(duration: nil, resolution: nil, codec: nil, frameRate: nil, bitrate: nil,
            videoTracks: nil, audioTracks: nil, hdrFormat: nil, colorPrimaries: nil, transferFunction: nil,
            colorMetadata: color, goProGPMF: goProResult, insta360: insta360Result, djiColor: djiResult,
            chapterCount: nil, subtitleTracks: nil, attachmentCount: nil, containerFormat: containerFormat)
    }

    private static func readBlackmagicViewing(from url: URL) -> VideoMetadata? {
        guard let result = try? QuickTimeMovieMetadata.read(url, keys: ["viewing_gamma", "viewing_gamut"]),
              !result.fields.isEmpty else { return nil }
        let sidecar = url.deletingPathExtension().appendingPathExtension("sidecar")
        var video = VideoMetadata(duration: nil, resolution: nil, codec: nil, frameRate: nil,
                                  bitrate: nil, videoTracks: nil, audioTracks: nil, hdrFormat: nil,
                                  colorPrimaries: nil, transferFunction: nil, chapterCount: nil,
                                  subtitleTracks: nil, attachmentCount: nil, containerFormat: "Blackmagic RAW")
        video.rawViewing = BlackmagicRAWViewing(gamma: result.fields["viewing_gamma"] ?? [],
                                               gamut: result.fields["viewing_gamut"] ?? [],
                                               sidecarPresent: FileManager.default.fileExists(atPath: sidecar.path))
        return video
    }

    /// Sony NRTM is currently defined only for ISO BMFF inputs in this
    /// integration. Parsing is cached and runs in a child task.
    private static func extractSonyColorMetadata(from url: URL, fileExtension: String) async -> VideoColorMetadata? {
        guard ["mp4", "mov", "m4v", "3gp"].contains(fileExtension) else { return nil }
        guard let values = await SonyNRTMParser.extract(from: url), values.nrtmMetadataFound else { return nil }
        return VideoColorMetadata(sonyGammaValues: values.gamma,
                                  sonyGamutValues: values.gamut,
                                  codingEquations: values.codingEquations)
    }

    // MARK: - Audio Metadata Extraction

    static func extractAudioMetadata(from url: URL) async -> AudioMetadata? {
        // Check if file is an audio by extension
        let audioExtensions = ["mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "wma", "ogg", "opus", "alac"]
        guard let ext = url.pathExtension.lowercased() as String?,
              audioExtensions.contains(ext) else {
            return nil
        }

        guard let asset = inspectionAsset(for: url) else { return nil }

        // Extract common metadata
        var title: String? = nil
        var artist: String? = nil
        var album: String? = nil
        var albumArtist: String? = nil
        var genre: String? = nil
        var year: String? = nil

        let commonMetadata = (try? await asset.load(.commonMetadata)) ?? []
        for item in commonMetadata {
            // load(.stringValue) yields String?; flatten the try? wrapper so the
            // guard still skips items without a string value, as before.
            guard let key = item.commonKey?.rawValue,
                  let value = (try? await item.load(.stringValue)) ?? nil else { continue }

            switch key {
            case "title":
                title = value
            case "artist":
                artist = value
            case "albumName":
                album = value
            case "type":
                genre = value
            case "creator":
                if artist == nil {
                    artist = value
                }
            default:
                break
            }
        }

        // Try to extract album artist and year from format-specific metadata
        let availableMetadataFormats = (try? await asset.load(.availableMetadataFormats)) ?? []
        for format in availableMetadataFormats {
            let metadata = (try? await asset.loadMetadata(for: format)) ?? []

            for item in metadata {
                if let key = item.commonKey?.rawValue {
                    switch key {
                    case "artist":
                        if albumArtist == nil, let value = (try? await item.load(.stringValue)) ?? nil {
                            albumArtist = value
                        }
                    default:
                        break
                    }
                }

                // Try to get year from creation date
                if item.identifier?.rawValue.contains("creationDate") == true ||
                   item.identifier?.rawValue.contains("year") == true {
                    if let value = try? await item.load(.stringValue), year == nil {
                        // Extract year from date string using the hoisted regex.
                        if let match = Self.yearRegex?.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) {
                            if let range = Range(match.range, in: value) {
                                year = String(value[range])
                            }
                        }
                    }
                }
            }
        }

        // Extract duration
        var duration: String? = nil
        if let assetDuration = try? await asset.load(.duration) {
            let durationSeconds = CMTimeGetSeconds(assetDuration)
            if durationSeconds.isFinite && durationSeconds > 0 {
                let minutes = Int(durationSeconds) / 60
                let seconds = Int(durationSeconds) % 60
                duration = String(format: "%d:%02d", minutes, seconds)
            }
        }

        // Extract audio track information
        var bitrate: String? = nil
        var sampleRate: String? = nil
        var channels: String? = nil

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if let audioTrack = audioTracks.first {
            // Get bitrate
            if let estimatedDataRate = try? await audioTrack.load(.estimatedDataRate),
               estimatedDataRate > 0 {
                bitrate = String(format: "%.0f kbps", estimatedDataRate / 1000)
            }

            // Get format descriptions for sample rate and channels
            let formatDescriptions = (try? await audioTrack.load(.formatDescriptions)) ?? []
            if let formatDescription = formatDescriptions.first {
                if let streamBasicDescription = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) {
                    let sampleRateHz = streamBasicDescription.pointee.mSampleRate
                    if sampleRateHz > 0 {
                        if sampleRateHz >= 1000 {
                            sampleRate = String(format: "%.1f kHz", sampleRateHz / 1000)
                        } else {
                            sampleRate = String(format: "%.0f Hz", sampleRateHz)
                        }
                    }

                    let channelCount = streamBasicDescription.pointee.mChannelsPerFrame
                    switch channelCount {
                    case 1:
                        channels = "Mono"
                    case 2:
                        channels = "Stereo"
                    default:
                        if channelCount > 0 {
                            channels = "\(channelCount) channels"
                        }
                    }
                }
            }
        }

        let metadata = AudioMetadata(
            title: title,
            artist: artist,
            album: album,
            albumArtist: albumArtist,
            genre: genre,
            year: year,
            duration: duration,
            bitrate: bitrate,
            sampleRate: sampleRate,
            channels: channels
        )

        return metadata.hasData ? metadata : nil
    }

    // MARK: - Extended Image Metadata Extraction (IPTC/XMP)

    static func extractImageExtendedMetadata(from url: URL) -> ImageExtendedMetadata? {
        // Check if file is an image by extension
        let imageExtensions = ["jpg", "jpeg", "png", "tiff", "tif", "heic", "heif", "raw", "cr2", "nef", "arw", "dng", "psd"]
        guard let ext = url.pathExtension.lowercased() as String?,
              imageExtensions.contains(ext) else {
            return nil
        }

        // Create image source from file
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        // Get image properties
        guard let imageProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any] else {
            return nil
        }

        // Extract IPTC dictionary
        let iptcDict = imageProperties[kCGImagePropertyIPTCDictionary as String] as? [String: Any]

        // Extract TIFF dictionary for copyright
        let tiffDict = imageProperties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]

        // Extract copyright
        var copyright: String? = nil
        if let iptcCopyright = iptcDict?[kCGImagePropertyIPTCCopyrightNotice as String] as? String {
            copyright = iptcCopyright
        } else if let tiffCopyright = tiffDict?[kCGImagePropertyTIFFCopyright as String] as? String {
            copyright = tiffCopyright
        }

        // Extract creator
        var creator: String? = nil
        if let bylineArray = iptcDict?[kCGImagePropertyIPTCByline as String] as? [String], !bylineArray.isEmpty {
            creator = bylineArray.joined(separator: ", ")
        } else if let artist = tiffDict?[kCGImagePropertyTIFFArtist as String] as? String {
            creator = artist
        }

        // Extract keywords
        var keywords: String? = nil
        if let keywordArray = iptcDict?[kCGImagePropertyIPTCKeywords as String] as? [String], !keywordArray.isEmpty {
            keywords = keywordArray.joined(separator: ", ")
        }

        // Extract rating (from XMP if available)
        var rating: Int? = nil

        // Try to get rating using MDItem
        if let mdItem = MDItemCreate(kCFAllocatorDefault, url.path as CFString) {
            if let ratingValue = MDItemCopyAttribute(mdItem, "kMDItemStarRating" as CFString) as? Int {
                rating = ratingValue
            }
        }

        // Extract creator tool
        var creatorTool: String? = nil
        if let software = tiffDict?[kCGImagePropertyTIFFSoftware as String] as? String {
            creatorTool = software
        }

        // Extract description/caption
        var description: String? = nil
        if let captionAbstract = iptcDict?[kCGImagePropertyIPTCCaptionAbstract as String] as? String {
            description = captionAbstract
        }

        // Extract headline
        var headline: String? = nil
        if let iptcHeadline = iptcDict?[kCGImagePropertyIPTCHeadline as String] as? String {
            headline = iptcHeadline
        }

        let metadata = ImageExtendedMetadata(
            copyright: copyright,
            creator: creator,
            keywords: keywords,
            rating: rating,
            creatorTool: creatorTool,
            description: description,
            headline: headline
        )

        return metadata.hasData ? metadata : nil
    }

    // MARK: - Helper Functions

    /// Convert FourCharCode to String
    static func fourCCToString(_ value: FourCharCode) -> String {
        let bytes: [CChar] = [
            CChar(truncatingIfNeeded: (value >> 24) & 0xFF),
            CChar(truncatingIfNeeded: (value >> 16) & 0xFF),
            CChar(truncatingIfNeeded: (value >> 8) & 0xFF),
            CChar(truncatingIfNeeded: value & 0xFF),
            0
        ]
        return String(cString: bytes)
    }
}

// Convenience function for backward compatibility
nonisolated func fourCCToString(_ value: FourCharCode) -> String {
    return MediaExtractor.fourCCToString(value)
}
