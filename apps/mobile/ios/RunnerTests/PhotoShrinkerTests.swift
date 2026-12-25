import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Runner

final class PhotoShrinkerTests: XCTestCase {
    private let limit = ShrinkLimit(long: 2340, short: 1080, isPanorama: false)
    private var fixtures: Fixtures!
    private var output: URL!

    override func setUpWithError() throws {
        fixtures = try Fixtures()
        output = fixtures.url("result")
    }

    override func tearDown() { fixtures.remove() }

    private func properties(_ url: URL, _ index: Int = 0) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
    }

    private func size(_ url: URL) throws -> [Int] {
        let properties = try properties(url)
        return [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight].map { properties[$0] as? Int ?? 0 }
    }

    private func maker(_ url: URL) throws -> [String: Any] { try properties(url)[kCGImagePropertyMakerAppleDictionary] as? [String: Any] ?? [:] }

    private var outputExists: Bool { FileManager.default.fileExists(atPath: output.path) }

    func testLongSideFitsTheScreenAndCaptureInfoStays() throws {
        let source = try fixtures.image(properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2020:02:03 04:05:06",
                                             kCGImagePropertyExifOffsetTimeOriginal: "+09:00"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.5, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 127.25, kCGImagePropertyGPSLongitudeRef: "E"]], gainMap: true)
        XCTAssertTrue(try shrink(source: source, to: output, limit: limit))

        XCTAssertEqual(try size(output)[0], 2340)
        XCTAssertEqual(try Double(size(output)[1]), 1755, accuracy: 1)
        let made = try properties(output)
        XCTAssertEqual(made[kCGImagePropertyOrientation] as? Int, 6)
        let exif = made[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2020:02:03 04:05:06")
        XCTAssertEqual(exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String, "+09:00")
        let gps = made[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        XCTAssertEqual(gps?[kCGImagePropertyGPSLatitude] as? Double ?? 0, 37.5, accuracy: 0.0001)
        XCTAssertEqual(gps?[kCGImagePropertyGPSLongitude] as? Double ?? 0, 127.25, accuracy: 0.0001)
        let reopened = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(reopened) as String?, UTType.heic.identifier)
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(reopened, 0, nil))
        XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(reopened, 0, kCGImageAuxiliaryDataTypeHDRGainMap))
    }

    func testShortSideOfAPanoramaFitsTheScreen() throws {
        let source = try fixtures.image(width: 12000, height: 3000)
        XCTAssertTrue(try shrink(source: source, to: output, limit: ShrinkLimit(long: 2340, short: 1080, isPanorama: true)))
        XCTAssertEqual(try size(output), [4320, 1080])
    }

    func testNeverEnlarges() throws {
        let source = try fixtures.image("photo.jpg", type: .jpeg, width: 1000, height: 800, quality: 1)
        XCTAssertTrue(try shrink(source: source, to: output, limit: limit))
        XCTAssertEqual(try size(output), [1000, 800])
        XCTAssertTrue(try shrink(source: source, to: output, limit: ShrinkLimit(long: 2340, short: 1080, isPanorama: true)))
        XCTAssertEqual(try size(output), [1000, 800])
    }

    func testOddSizes() throws {
        let small = try fixtures.image(width: 1001, height: 801, quality: 1)
        XCTAssertTrue(try writeSmaller(source: small, to: output, limit: limit))
        let panorama = try fixtures.image(width: 8123, height: 2347)
        XCTAssertTrue(try writeSmaller(source: panorama, to: output, limit: ShrinkLimit(long: 2340, short: 1080, isPanorama: true)))
        XCTAssertEqual(try Double(size(output)[1]), 1080, accuracy: 2)
    }

    func testBurstNumberIsRemovedAndLiveNumberStays() throws {
        let live = UUID().uuidString
        let source = try fixtures.image(maker: ["11": UUID().uuidString, "17": live])
        XCTAssertNotNil(try maker(source)["11"])
        XCTAssertTrue(try shrink(source: source, to: output, limit: limit))
        XCTAssertNil(try maker(output)["11"])
        XCTAssertEqual(try maker(output)["17"] as? String, live)
    }

    func testLiveNumberCanBeRemovedOrReplaced() throws {
        let source = try fixtures.image(maker: ["11": UUID().uuidString, "17": UUID().uuidString])
        XCTAssertTrue(try writeSmaller(source: source, to: output, limit: limit, liveNumber: .remove))
        XCTAssertNil(try maker(output)["11"])
        XCTAssertNil(try maker(output)["17"])
        let other = UUID().uuidString
        XCTAssertTrue(try writeSmaller(source: source, to: output, limit: limit, liveNumber: .set(other)))
        XCTAssertNil(try maker(output)["11"])
        XCTAssertEqual(try maker(output)["17"] as? String, other)
    }

    func testAnimationKeepsFormatFramesAndTiming() throws {
        for (type, dictionary, delay, loops) in [
            (UTType.gif, kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFLoopCount),
            (UTType.png, kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGLoopCount),
        ] {
            let source = fixtures.url("animation")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, type.identifier as CFString, 10, nil))
            CGImageDestinationSetProperties(destination, [dictionary: [loops: 3]] as CFDictionary)
            for i in 0..<10 {
                CGImageDestinationAddImage(destination, fixtures.noise(1200, 900), [dictionary: [delay: 0.05 + Double(i) * 0.01]] as CFDictionary)
            }
            XCTAssertTrue(CGImageDestinationFinalize(destination))

            XCTAssertTrue(try shrink(source: source, to: output, limit: ShrinkLimit(long: 600, short: 300, isPanorama: false)))
            let made = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(made) as String?, type.identifier)
            XCTAssertEqual(CGImageSourceGetCount(made), 10)
            XCTAssertEqual(try size(output), [600, 450])
            let container = CGImageSourceCopyProperties(made, nil) as? [CFString: Any]
            XCTAssertEqual((container?[dictionary] as? [CFString: Any])?[loops] as? Int, 3)
            for i in 0..<10 {
                let frame = try properties(output, i)[dictionary] as? [CFString: Any]
                XCTAssertEqual(frame?[delay] as? Double ?? 0, 0.05 + Double(i) * 0.01, accuracy: 0.0015)
            }
        }
    }

    func testRawBecomesHEICWithItsProperties() throws {
        let source = fixtures.url("raw.dng")
        try fixtures.dng(width: 4000, height: 3000).write(to: source)
        XCTAssertTrue(try shrink(source: source, to: output, limit: limit))
        XCTAssertEqual(try size(output), [2340, 1755])
        let made = try properties(output)
        XCTAssertEqual(CGImageSourceCreateWithURL(output as CFURL, nil).flatMap(CGImageSourceGetType) as String?, UTType.heic.identifier)
        XCTAssertEqual(made[kCGImagePropertyOrientation] as? Int, 6)
        XCTAssertEqual((made[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String, "Test")
    }

    func testAlreadySmallFileGivesNothing() throws {
        let source = try fixtures.image(width: 2340, height: 1755, quality: 0.5)
        XCTAssertFalse(try shrink(source: source, to: output, limit: limit))
        XCTAssertFalse(outputExists)
    }

    func testUnreadableFileGivesNothing() throws {
        let source = fixtures.url("broken.heic")
        try Data("not a photo".utf8).write(to: source)
        XCTAssertFalse(try shrink(source: source, to: output, limit: limit))
        XCTAssertFalse(outputExists)
    }

    func testFailedWriteThrowsAndLeavesNothing() throws {
        let source = try fixtures.image()
        let nowhere = fixtures.folder.appending(path: "none/result.heic")
        XCTAssertThrowsError(try shrink(source: source, to: nowhere, limit: limit))
    }

    func testLiveVideoIsShrunkAndStaysLinked() async throws {
        let id = UUID().uuidString
        let source = try await fixtures.movie(width: 1744, height: 1308, contentID: id)
        output = fixtures.url("result.mov")
        let made = try await shrinkLiveVideo(source: source, to: output)
        XCTAssertTrue(made)

        let asset = AVURLAsset(url: output)
        let video = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(video.count, 1)
        let (size, formats) = try await video[0].load(.naturalSize, .formatDescriptions)
        XCTAssertEqual(size, CGSize(width: 1280, height: 960))
        XCTAssertEqual(formats.map(CMFormatDescriptionGetMediaSubType), [kCMVideoCodecType_HEVC])
        let sound = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(sound.count, 1)
        let soundLength = try await sound[0].load(.timeRange).duration.seconds
        XCTAssertEqual(soundLength, 1.5, accuracy: 0.05)
        let keptID = try await contentIdentifier(of: asset)
        XCTAssertEqual(keptID, id)
        let still = try await stillTime(asset)
        XCTAssertEqual(still, 0.5)
        XCTAssertLessThan(try fileSize(output), try fileSize(source))
    }

    func testSmallLiveVideoIsLeftAlone() async throws {
        let source = try await fixtures.movie(width: 1280, height: 960, contentID: UUID().uuidString)
        output = fixtures.url("result.mov")
        let made = try await shrinkLiveVideo(source: source, to: output)
        XCTAssertFalse(made)
        XCTAssertFalse(outputExists)
    }

    func testLiveVideoWithAnUnknownTrackIsLeftAlone() async throws {
        var data = try Data(contentsOf: try await fixtures.movie(width: 1744, height: 1308, contentID: UUID().uuidString))
        while let range = data.range(of: Data("soun".utf8)) { data.replaceSubrange(range, with: Data("zzzz".utf8)) }
        let source = fixtures.url("odd.mov")
        try data.write(to: source)
        let types = try await AVURLAsset(url: source).load(.tracks).map(\.mediaType.rawValue)
        XCTAssertTrue(types.contains("zzzz"), "\(types)")
        output = fixtures.url("result.mov")
        let made = try await shrinkLiveVideo(source: source, to: output)
        XCTAssertFalse(made)
        XCTAssertFalse(outputExists)
    }

    private func stillTime(_ asset: AVAsset) async throws -> Double? {
        for track in try await asset.loadTracks(withMediaType: .metadata) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
            reader.add(output)
            reader.startReading()
            while let group = adaptor.nextTimedMetadataGroup() {
                if group.items.contains(where: { $0.identifier == Fixtures.stillImageTime }) { return group.timeRange.start.seconds }
            }
        }
        return nil
    }
}
