import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct ShrinkLimit {
    let long: Int
    let short: Int
    let isPanorama: Bool

    fileprivate func longSide(width: Int, height: Int) -> Int {
        let sourceLong = max(width, height)
        guard isPanorama else { return min(sourceLong, long) }
        return min(sourceLong, Int((Double(sourceLong) * Double(short) / Double(min(width, height))).rounded()))
    }
}

private let burstNumberKey = "11", liveNumberKey = "17"

enum LiveNumber { case keep, remove, set(String) }

func isWorthReplacing(_ new: Int, _ old: Int) -> Bool { new * 10 <= old * 7 }

func fileSize(_ url: URL) throws -> Int { try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }

func shrink(source: URL, to output: URL, limit: ShrinkLimit) throws -> Bool {
    guard try writeSmaller(source: source, to: output, limit: limit) else { return false }
    if isWorthReplacing(try fileSize(output), try fileSize(source)) { return true }
    try FileManager.default.removeItem(at: output)
    return false
}

func writeSmaller(source: URL, to output: URL, limit: ShrinkLimit, liveNumber: LiveNumber = .keep) throws -> Bool {
    try autoreleasepool {
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil), let type = CGImageSourceGetType(input) as String?,
              CGImageSourceGetCount(input) > 0 else { return false }
        let isAnimated = CGImageSourceGetCount(input) > 1 && ["com.compuserve.gif", "public.png", "public.heics", "org.webmproject.webp"].contains(type)
        guard !isAnimated || ["com.compuserve.gif", "public.png"].contains(type) else { return false }
        let frames = isAnimated ? Array(0..<CGImageSourceGetCount(input)) : [CGImageSourceGetPrimaryImageIndex(input)]
        guard var properties = CGImageSourceCopyPropertiesAtIndex(input, frames[0], nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        let longSide = limit.longSide(width: width, height: height)

        var maker: [String: Any] = [burstNumberKey: kCFNull!]
        switch liveNumber {
        case .keep: break
        case .remove: maker[liveNumberKey] = kCFNull!
        case .set(let number): maker[liveNumberKey] = number
        }

        guard let destination = CGImageDestinationCreateWithURL(
            output as CFURL, (isAnimated ? type : UTType.heic.identifier) as CFString, frames.count, nil)
        else { throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: output]) }
        if isAnimated {
            CGImageDestinationSetProperties(destination, CGImageSourceCopyProperties(input, nil))
            for frame in frames {
                CGImageDestinationAddImageFromSource(destination, input, frame, [kCGImageDestinationImageMaxPixelSize: longSide] as CFDictionary)
            }
        } else if UTType(type)?.conforms(to: .rawImage) == true {
            guard let image = CGImageSourceCreateThumbnailAtIndex(input, frames[0], [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: longSide] as CFDictionary)
            else { return false }
            let old = properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any] ?? [:]
            properties[kCGImagePropertyMakerAppleDictionary] = old.merging(maker) { $1 }.filter { !($0.value is NSNull) }
            properties[kCGImageDestinationLossyCompressionQuality] = 0.9
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        } else {
            CGImageDestinationAddImageFromSource(destination, input, frames[0], [
                kCGImageDestinationImageMaxPixelSize: longSide, kCGImageDestinationLossyCompressionQuality: 0.9,
                kCGImageDestinationPreserveGainMap: true, kCGImagePropertyMakerAppleDictionary: maker] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination), let made = CGImageSourceCreateWithURL(output as CFURL, nil),
              CGImageSourceGetCount(made) == frames.count,
              let size = CGImageSourceCopyPropertiesAtIndex(made, 0, nil) as? [CFString: Any],
              abs(max(size[kCGImagePropertyPixelWidth] as? Int ?? 0, size[kCGImagePropertyPixelHeight] as? Int ?? 0) - longSide) <= 2
        else {
            try? FileManager.default.removeItem(at: output)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: output])
        }
        return true
    }
}

private let liveVideoLongSide: CGFloat = 1280

func shrinkLiveVideo(source: URL, to output: URL) async throws -> Bool {
    let asset = AVURLAsset(url: source)
    guard let video = try await asset.loadTracks(withMediaType: .video).first else { return false }
    let (size, rate, fps, transform, formats, videoMetadata) = try await video.load(
        .naturalSize, .estimatedDataRate, .nominalFrameRate, .preferredTransform, .formatDescriptions, .metadata)
    let scale = liveVideoLongSide / max(size.width, size.height)
    guard scale < 1 else { return false }
    let width = Int((size.width * scale / 2).rounded()) * 2, height = Int((size.height * scale / 2).rounded()) * 2

    let reader = try AVAssetReader(asset: asset)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
    writer.metadata = try await asset.load(.metadata)

    func color(_ key: CFString) -> String? { formats.first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String } }
    let transfer = color(kCMFormatDescriptionExtension_TransferFunction)
    let isHDR = [kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ].contains { $0 as String == transfer }
    var settings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: Int(min(Double(rate), Double(width * height) * Double(fps > 0 ? fps : 30) * 0.08)),
            AVVideoProfileLevelKey: (isHDR ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String],
    ]
    if let transfer, let primaries = color(kCMFormatDescriptionExtension_ColorPrimaries), let matrix = color(kCMFormatDescriptionExtension_YCbCrMatrix) {
        settings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: primaries, AVVideoTransferFunctionKey: transfer, AVVideoYCbCrMatrixKey: matrix]
    }
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    videoInput.transform = transform
    videoInput.metadata = videoMetadata
    let pixelFormat = isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    var pairs = [(AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]), videoInput)]
    for track in try await asset.load(.tracks) where track.trackID != video.trackID {
        let (descriptions, metadata, isEnabled) = try await track.load(.formatDescriptions, .metadata, .isEnabled)
        let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: descriptions.first)
        input.metadata = metadata
        input.marksOutputTrackAsEnabled = isEnabled
        if track.mediaType == .metadata, try await !track.loadAssociatedTracks(ofType: .metadataReferent).isEmpty {
            input.addTrackAssociation(withTrackOf: videoInput, type: AVAssetTrack.AssociationType.metadataReferent.rawValue)
        }
        pairs.append((AVAssetReaderTrackOutput(track: track, outputSettings: nil), input))
    }
    for (trackOutput, input) in pairs {
        input.expectsMediaDataInRealTime = false
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput), writer.canAdd(input) else { return false }
        reader.add(trackOutput)
        writer.add(input)
    }
    do {
        guard reader.startReading(), writer.startWriting() else { throw reader.error ?? writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        await withTaskGroup(of: Void.self) { group in
            for (trackOutput, input) in pairs { group.addTask { await copySamples(from: trackOutput, to: input) } }
        }
        guard reader.status == .completed else { throw reader.error ?? writer.error ?? CocoaError(.fileReadCorruptFile) }
        writer.endSession(atSourceTime: try await asset.load(.duration))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    } catch {
        reader.cancelReading()
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: output)
        throw error
    }
    return true
}

private func copySamples(from output: AVAssetReaderTrackOutput, to input: AVAssetWriterInput) async {
    nonisolated(unsafe) let output = output, input = input
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        var finished = false
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "optimg.live-video")) {
            while !finished, input.isReadyForMoreMediaData {
                if let sample = output.copyNextSampleBuffer() {
                    if CMSampleBufferGetNumSamples(sample) == 0 || input.append(sample) { continue }
                }
                finished = true
                input.markAsFinished()
                done.resume()
            }
        }
    }
}

func contentIdentifier(of asset: AVAsset) async throws -> String? {
    let items = AVMetadataItem.metadataItems(from: try await asset.load(.metadata), filteredByIdentifier: .quickTimeMetadataContentIdentifier)
    return try await items.first?.load(.stringValue)
}
