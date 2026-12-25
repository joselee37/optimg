import AVFoundation
import ImageIO
import Photos
import UniformTypeIdentifiers
import XCTest

struct Fixtures {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "fixtures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func url(_ name: String) -> URL { folder.appending(path: "\(UUID().uuidString)-\(name)") }

    func image(_ name: String = "photo.heic", type: UTType = .heic, width: Int = 4032, height: Int = 3024,
               quality: Double = 0.95, detail: Bool = true, maker: [String: Any]? = nil,
               properties extra: [CFString: Any] = [:], gainMap: Bool = false) throws -> URL {
        let url = url(name)
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let maker { properties[kCGImagePropertyMakerAppleDictionary] = maker }
        properties.merge(extra) { $1 }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, bitmap(width, height, detail: detail), properties as CFDictionary)
        if gainMap {
            let w = width / 4, h = height / 4
            CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, [
                kCGImageAuxiliaryDataInfoData: Data((0..<w * h).map { UInt8($0 % w * 255 / w) }),
                kCGImageAuxiliaryDataInfoDataDescription: [
                    "Width": w, "Height": h, "BytesPerRow": w, "PixelFormat": kCVPixelFormatType_OneComponent8],
            ] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func bitmap(_ width: Int, _ height: Int, detail: Bool = true) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        func fill(_ rect: CGRect) {
            context.setFillColor(CGColor(red: .random(in: 0...1), green: .random(in: 0...1), blue: .random(in: 0...1), alpha: 1))
            context.fill(rect)
        }
        fill(CGRect(x: 0, y: 0, width: width, height: height))
        for _ in 0..<(detail ? 3000 : 1) {
            fill(CGRect(x: .random(in: 0..<width), y: .random(in: 0..<height), width: max(2, width / 60), height: max(2, height / 60)))
        }
        if detail {
            context.setAlpha(0.15)
            context.draw(noise(width, height), in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return context.makeImage()!
    }

    func noise(_ width: Int, _ height: Int) -> CGImage {
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    func movie(_ name: String = "movie.mov", width: Int = 1280, height: Int = 960, contentID: String? = nil) async throws -> URL {
        let url = url(name), frameCount = 45
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        writer.add(video)
        writer.add(audio)
        var still: AVAssetWriterInputMetadataAdaptor?
        if let contentID {
            let id = AVMutableMetadataItem()
            id.identifier = .quickTimeMetadataContentIdentifier
            id.dataType = kCMMetadataBaseDataType_UTF8 as String
            id.value = contentID as NSString
            writer.metadata = [id]
            var format: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: nil, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [[
                    kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: Self.stillImageTime.rawValue,
                    kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_SInt8]] as CFArray,
                formatDescriptionOut: &format)
            let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
            still = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
            writer.add(input)
        }
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        if let still {
            let item = AVMutableMetadataItem()
            item.identifier = Self.stillImageTime
            item.dataType = kCMMetadataBaseDataType_SInt8 as String
            item.value = 0 as NSNumber
            still.append(AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(
                start: CMTime(value: 15, timescale: 30), duration: CMTime(value: 1, timescale: 30))))
            still.assetWriterInput.markAsFinished()
        }
        audio.append(try tone(seconds: Double(frameCount) / 30))
        audio.markAsFinished()
        for i in 0..<frameCount {
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            autoreleasepool {
                var buffer: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
                CVPixelBufferLockBaseAddress(buffer!, [])
                CGContext(data: CVPixelBufferGetBaseAddress(buffer!), width: width, height: height, bitsPerComponent: 8,
                          bytesPerRow: CVPixelBufferGetBytesPerRow(buffer!), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                    .draw(bitmap(width, height), in: CGRect(x: 0, y: 0, width: width, height: height))
                CVPixelBufferUnlockBaseAddress(buffer!, [])
                frames.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
            }
        }
        video.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    static let stillImageTime = AVMetadataIdentifier("mdta/com.apple.quicktime.still-image-time")

    private func tone(seconds: Double) throws -> CMSampleBuffer {
        let count = Int(seconds * 44100)
        let samples = (0..<count).map { Int16(6000 * sin(Double($0) * 2 * .pi * 440 / 44100)) }
        var description = AudioStreamBasicDescription(
            mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2, mFramesPerPacket: 1,
            mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?, block: CMBlockBuffer?, buffer: CMSampleBuffer?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: count * 2, flags: 0, blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: block!, offsetIntoDestination: 0, dataLength: count * 2)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: count, presentationTimeStamp: .zero,
            packetDescriptions: nil, sampleBufferOut: &buffer)
        return try XCTUnwrap(buffer)
    }

    func dng(width: Int, height: Int) -> Data {
        func b16(_ values: [Int]) -> [UInt8] { values.flatMap { [UInt8($0 & 255), UInt8($0 >> 8 & 255)] } }
        func b32(_ values: [Int]) -> [UInt8] { values.flatMap { n in [0, 8, 16, 24].map { UInt8(n >> $0 & 255) } } }
        func short(_ values: Int...) -> (Int, Int, [UInt8]) { (3, values.count, b16(values)) }
        func long(_ values: Int...) -> (Int, Int, [UInt8]) { (4, values.count, b32(values)) }
        func bytes(_ values: UInt8...) -> (Int, Int, [UInt8]) { (1, values.count, values) }
        func text(_ value: String) -> (Int, Int, [UInt8]) { (2, value.utf8.count + 1, Array(value.utf8) + [0]) }
        func ratio(_ type: Int, _ values: Int...) -> (Int, Int, [UInt8]) { (type, values.count, b32(values.flatMap { [$0, 1] })) }
        let pixels = 273
        let tags: [(Int, (type: Int, count: Int, bytes: [UInt8]))] = [
            (254, long(0)), (256, long(width)), (257, long(height)), (258, short(16)), (259, short(1)), (262, short(32803)),
            (271, text("Test")), (272, text("Test")), (pixels, long(0)), (274, short(6)), (277, short(1)), (278, long(height)),
            (279, long(width * height * 2)), (284, short(1)), (33421, short(2, 2)), (33422, bytes(0, 1, 1, 2)),
            (50706, bytes(1, 4, 0, 0)), (50707, bytes(1, 1, 0, 0)), (50708, text("Test Test")), (50717, long(65535)),
            (50721, ratio(10, 1, 0, 0, 0, 1, 0, 0, 0, 1)), (50728, ratio(5, 1, 1, 1)), (50778, short(21)),
        ]
        func padded(_ bytes: [UInt8]) -> [UInt8] { bytes + (bytes.count % 2 == 0 ? [] : [0]) }
        let start = 8 + 2 + tags.count * 12 + 4
        let longValues = tags.map(\.1.bytes).filter { $0.count > 4 }.map(padded)
        let pixelStart = start + longValues.map(\.count).reduce(0, +)
        var entries: [UInt8] = [], offset = start
        for (number, value) in tags {
            entries += b16([number, value.type]) + b32([value.count])
            if number == pixels {
                entries += b32([pixelStart])
            } else if value.bytes.count <= 4 {
                entries += value.bytes + [UInt8](repeating: 0, count: 4 - value.bytes.count)
            } else {
                entries += b32([offset])
                offset += padded(value.bytes).count
            }
        }
        let header: [UInt8] = [0x49, 0x49, 42, 0] + b32([8]) + b16([tags.count])
        let samples = (0..<width * height).map { UInt16(($0 % width * 97 + $0 / width * 31) % 60000).littleEndian }
        return Data(header + entries + b32([0]) + longValues.flatMap { $0 }) + samples.withUnsafeBytes { Data($0) }
    }

    @discardableResult
    func add(_ items: [[(PHAssetResourceType, URL, String)]], configure: @escaping (Int, PHAssetCreationRequest) -> Void = { _, _ in }) async throws -> [String] {
        var ids: [String] = []
        try await PHPhotoLibrary.shared().performChanges {
            for (index, resources) in items.enumerated() {
                let request = PHAssetCreationRequest.forAsset()
                for (type, url, name) in resources {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = name
                    request.addResource(with: type, fileURL: url, options: options)
                }
                configure(index, request)
                ids.append(request.placeholderForCreatedAsset!.localIdentifier)
            }
        }
        return ids
    }

    func album(_ ids: [String] = []) async throws -> PHAssetCollection {
        let assets = try ids.map(asset)
        var id = ""
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: UUID().uuidString)
            request.addAssets(assets as NSArray)
            id = request.placeholderForCreatedAssetCollection.localIdentifier
        }
        return try XCTUnwrap(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject)
    }

    func members(_ album: PHAssetCollection) -> [String] {
        let result = PHAsset.fetchAssets(in: album, options: nil)
        return result.objects(at: IndexSet(integersIn: 0..<result.count)).map(\.localIdentifier)
    }

    func asset(_ id: String) throws -> PHAsset {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        return try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject)
    }
}
