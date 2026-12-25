import CryptoKit
import Photos
import XCTest
@testable import Runner

final class PhotoLibraryTests: XCTestCase {
    private var fixtures: Fixtures!
    private var library: PhotoLibrary!
    private var copies: URL!
    private var record: URL!
    private var temporary: URL!

    override func setUpWithError() throws {
        XCTAssertEqual(PHPhotoLibrary.authorizationStatus(for: .readWrite), .authorized, "grant access with simctl privacy first")
        fixtures = try Fixtures()
        copies = fixtures.folder.appending(path: "copies")
        record = fixtures.folder.appending(path: "record/last-added.json")
        temporary = fixtures.folder.appending(path: "temporary")
        library = newLibrary()
    }

    override func tearDown() { fixtures.remove() }

    private func newLibrary(lastAddedLimit: Duration = .seconds(60), canTurnLiveOff: Bool = PhotoLibrary.canTurnLiveOff,
                            access: PHAuthorizationStatus = .authorized) -> PhotoLibrary {
        PhotoLibrary(copies: copies, record: record, temporary: temporary, screen: (2340, 1080), lastAddedLimit: lastAddedLimit,
                     canTurnLiveOff: canTurnLiveOff, access: { access })
    }
    private var working: [String] { contents(temporary).filter { $0.contains("/") } }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private func saveUnknownRecord() throws {
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(["original/L0/001": "missing photo/L0/001"]).write(to: record)
    }
    private func saved() throws -> [String: String] { try JSONDecoder().decode([String: String].self, from: Data(contentsOf: record)) }
    private func assertLastAdded(_ expected: [String: String], line: UInt = #line) async throws {
        let start = ContinuousClock.now, last = try await newLibrary().lastAdded()
        XCTAssertEqual(last, expected, line: line)
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(900), line: line)
    }

    private func listed(_ ids: [String]) throws -> [PhonePhoto] { try library.list().filter { ids.contains($0.id) } }
    private func listed(_ id: String) throws -> PhonePhoto { try XCTUnwrap(listed([id]).first) }

    private func contents(_ folder: URL) -> [String] { (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [] }

    private func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func stored(_ id: String) async throws -> [String] {
        var result: [String] = []
        for resource in PHAssetResource.assetResources(for: try fixtures.asset(id)) {
            let url = fixtures.url("stored")
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: nil)
            if resource.type == .adjustmentData {
                var record = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
                record["adjustmentTimestamp"] = nil
                try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0).write(to: url)
            }
            result.append("\(resource.type.rawValue) \(resource.originalFilename) \(try sha256(url))")
        }
        return result.sorted()
    }

    private func setFavorite(_ id: String) async throws {
        let asset = try fixtures.asset(id)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).isFavorite = true }
    }

    private func addPhoto(width: Int = 4032, height: Int = 3024) async throws -> String {
        try await fixtures.add([[(.photo, try fixtures.image(width: width, height: height), "IMG_0001.HEIC")]])[0]
    }

    private func smallPhoto() throws -> (PHAssetResourceType, URL, String) {
        (.photo, try fixtures.image(width: 800, height: 600, quality: 0.5), "IMG_0002.HEIC")
    }

    private func edits(_ data: String) throws -> (PHAssetResourceType, URL, String) {
        let url = fixtures.url("Adjustments.plist")
        try PropertyListSerialization.data(fromPropertyList: [
            "adjustmentFormatIdentifier": "today.superb.test", "adjustmentFormatVersion": "1", "adjustmentData": Data(data.utf8),
        ], format: .xml, options: 0).write(to: url)
        return (.adjustmentData, url, "Adjustments.plist")
    }

    private func live(width: Int = 4032, height: Int = 3024, quality: Double = 0.95, videoWidth: Int = 1744,
                      videoHeight: Int = 1308) async throws -> [(PHAssetResourceType, URL, String)] {
        let number = UUID().uuidString
        return [(.photo, try fixtures.image(width: width, height: height, quality: quality, maker: ["17": number]), "IMG_0003.HEIC"),
                (.pairedVideo, try await fixtures.movie(width: videoWidth, height: videoHeight, contentID: number), "IMG_0003.MOV")]
    }

    private func burst(_ count: Int) throws -> [[(PHAssetResourceType, URL, String)]] {
        let number = UUID().uuidString
        return try (0..<count).map {
            [(.photo, try fixtures.image(width: 3000, height: 2000, maker: ["11": number]), "IMG_010\($0).HEIC")]
        }
    }

    func testListFollowsTheOrderOfAddingNotOfCapture() async throws {
        let dates = [500, 100, 900, 300].map { Date(timeIntervalSince1970: 1_600_000_000 + $0 * 86400) }
        let video = try await fixtures.movie()
        var ids: [String] = []
        for (i, date) in dates.enumerated() {
            let item: (PHAssetResourceType, URL, String) = i == 1 ? (.video, video, "IMG_0009.MOV") : try smallPhoto()
            ids += try await fixtures.add([[item]]) { _, request in request.creationDate = date }
        }
        let photos = try listed(ids)
        XCTAssertEqual(photos.map(\.id), ids)
        XCTAssertEqual(photos.map(\.isVideo), [false, true, false, false])
        XCTAssertEqual(photos.map(\.takenAt), dates.map { Int($0.timeIntervalSince1970) * 1_000_000 })
        for photo in photos {
            let modified = try XCTUnwrap(fixtures.asset(photo.id).modificationDate).timeIntervalSince1970
            XCTAssertEqual(Double(photo.modifiedAt) / 1_000_000, modified, accuracy: 0.000001)
        }
    }

    func testHiddenItemsAreNotListed() async throws {
        let ids = try await fixtures.add([[try smallPhoto()], [try smallPhoto()]]) { index, request in request.isHidden = index == 0 }
        XCTAssertEqual(try listed(ids).map(\.id), [ids[1]])
    }

    func testWholeBurstIsListedAtItsPlace() async throws {
        let ids = try await fixtures.add([[try smallPhoto()]] + burst(4) + [[try smallPhoto()]])
        let photos = try listed(ids), order = photos.map(\.id)
        XCTAssertNil(photos.first?.burstId)
        XCTAssertNil(photos.last?.burstId)
        XCTAssertEqual(photos.dropFirst().dropLast().map(\.burstId), try Array(repeating: XCTUnwrap(fixtures.asset(ids[1]).burstIdentifier), count: 4))
        XCTAssertEqual(order.first, ids.first)
        XCTAssertEqual(order.last, ids.last)
        XCTAssertEqual(order.count, 6)
        XCTAssertEqual(Set(order), Set(ids))
    }

    func testExportedFilesAreTheAddedFiles() async throws {
        let items = try await [[(.photo, fixtures.image(width: 1600, height: 1200), "IMG_0001.HEIC"),
                                (.fullSizePhoto, fixtures.image(width: 1000, height: 1000), "FullSizeRender.heic"), edits("a")],
                               [(.video, fixtures.movie(), "IMG_0004.MOV")],
                               live(width: 1600, height: 1200, videoWidth: 640, videoHeight: 480),
                               [(.photo, fixtures.image("a.jpg", type: .jpeg, width: 512, height: 384), "IMG_0005.JPG"),
                                (.alternatePhoto, dng(), "IMG_0005.DNG")]] as [[(PHAssetResourceType, URL, String)]]
        let kinds: [[PhotoFileKind]] = [[.photo, .editedPhoto], [.video], [.photo, .video], [.photo, .alternatePhoto]]
        let ids = try await fixtures.add(items)
        for (index, id) in ids.enumerated() {
            let files = try library.files(id)
            XCTAssertEqual(files.map(\.kind), kinds[index])
            for (file, item) in zip(files, items[index]) {
                XCTAssertEqual(file.name.lowercased(), item.2.lowercased())
                let exported = try await library.export(id, file.kind)
                XCTAssertEqual(exported.sha256, try sha256(item.1))
                XCTAssertEqual(try sha256(URL(filePath: exported.path)), exported.sha256)
                XCTAssertEqual(exported.size, try fileSize(item.1))
            }
        }
    }

    private func dng() throws -> URL {
        let url = fixtures.url("raw.dng")
        try fixtures.dng(width: 512, height: 384).write(to: url)
        return url
    }

    func testMissingPhotoOrFileIsUnavailable() async throws {
        let id = try await fixtures.add([[try smallPhoto()]])[0]
        for (id, kind) in [("missing photo/L0/001", PhotoFileKind.photo), (id, .video)] {
            await assertUnavailable { _ = try await self.library.export(id, kind) }
        }
        XCTAssertThrowsError(try library.files("missing photo/L0/001")) { XCTAssertTrue($0 is PhotoUnavailable) }
        XCTAssertEqual(working, [])
    }

    func testFailedWriteIsNotReportedAsUnavailable() async throws {
        let id = try await fixtures.add([[try smallPhoto()]])[0]
        var limit = rlimit()
        getrlimit(RLIMIT_FSIZE, &limit)
        let before = limit, handler = signal(SIGXFSZ, SIG_IGN)
        limit.rlim_cur = 1000
        setrlimit(RLIMIT_FSIZE, &limit)
        let result: Error?
        do {
            _ = try await library.export(id, .photo)
            result = nil
        } catch { result = error }
        limit = before
        setrlimit(RLIMIT_FSIZE, &limit)
        signal(SIGXFSZ, handler)
        XCTAssertNotNil(result)
        XCTAssertFalse(result is PhotoUnavailable)
        XCTAssertEqual(working, [])
    }

    private func assertUnavailable(line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("must fail", line: line)
        } catch { XCTAssertTrue(error is PhotoUnavailable, "\(error)", line: line) }
    }

    private func pixels(_ path: String) throws -> [Int] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(filePath: path) as CFURL, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight].map { properties?[$0] as? Int ?? 0 }
    }

    func testCopyFitsTheScreenAndIsReusedForTheSamePhoto() async throws {
        let id = try await addPhoto()
        let photo = try listed(id)
        let made = try await library.makeCopy(photo, .shrink)
        let copy = try XCTUnwrap(made)
        XCTAssertEqual(try pixels(copy.path)[0], 2340)
        XCTAssertEqual(copy.photoId, id)
        XCTAssertEqual(copy.photoModifiedAt, photo.modifiedAt)
        XCTAssertEqual(copy.sha256, try sha256(URL(filePath: copy.path)))
        XCTAssertNil(copy.videoPath)
        XCTAssertTrue(copy.path.hasPrefix(copies.path))
        XCTAssertEqual(working, [])

        func inode() throws -> Int? { try FileManager.default.attributesOfItem(atPath: copy.path)[.systemFileNumber] as? Int }
        let before = try inode()
        let again = try await library.makeCopy(photo, .shrink)
        XCTAssertEqual(again, copy)
        XCTAssertEqual(try inode(), before)

        try await setFavorite(id)
        let changed = try await library.makeCopy(try listed(id), .shrink)
        XCTAssertNotEqual(changed?.path, copy.path)
    }

    func testPanoramaFitsTheShortSide() async throws {
        let panorama = try fixtures.image(width: 12000, height: 3000, properties: [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifCustomRendered: 6]])
        let id = try await fixtures.add([[(.photo, panorama, "IMG_0001.HEIC")]])[0]
        XCTAssertTrue(try fixtures.asset(id).mediaSubtypes.contains(.photoPanorama))
        let copy = try await library.makeCopy(try listed(id), .shrink)
        XCTAssertEqual(try pixels(try XCTUnwrap(copy).path), [4320, 1080])
    }

    func testCopyIsMadeFromTheEditedPhoto() async throws {
        let id = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC"),
                                          (.fullSizePhoto, try fixtures.image(width: 3000, height: 3000), "FullSizeRender.heic"), try edits("a")]])[0]
        let copy = try await library.makeCopy(try listed(id), .shrink)
        XCTAssertEqual(try pixels(try XCTUnwrap(copy).path), [2340, 2340])
    }

    func testNoCopyForSmallPhotosAndVideos() async throws {
        let ids = try await fixtures.add([[try smallPhoto()], [(.video, try await fixtures.movie(), "IMG_0004.MOV")]])
        for photo in try listed(ids) {
            let copy = try await library.makeCopy(photo, .shrink)
            XCTAssertNil(copy)
        }
        XCTAssertEqual(contents(copies), [])
        XCTAssertEqual(working, [])
    }

    func testNoCopyOfAPhotoThatChangedOrIsGone() async throws {
        let id = try await addPhoto(width: 1600, height: 1200)
        let photo = try listed(id)
        try await setFavorite(id)
        await assertUnavailable { _ = try await self.library.makeCopy(photo, .shrink) }
        let gone = PhonePhoto(id: "missing photo/L0/001", modifiedAt: 0, takenAt: 0, isVideo: false, burstId: nil)
        await assertUnavailable { _ = try await self.library.makeCopy(gone, .shrink) }
    }

    func testEachChoiceForTheVideoOfALivePhoto() async throws {
        let item = try await live()
        let id = try await fixtures.add([item])[0]
        let photo = try listed(id)
        let originalVideo = try sha256(item[1].1)
        var made: [LiveVideo: PhotoCopy] = [:]
        for choice in LiveVideo.allCases { made[choice] = try await library.makeCopy(photo, choice) }

        XCTAssertNil(try XCTUnwrap(made[.drop]).videoPath)
        XCTAssertEqual(try XCTUnwrap(made[.keep]).videoSha256, originalVideo)
        let shrunk = try XCTUnwrap(made[.shrink])
        XCTAssertNotEqual(shrunk.videoSha256, originalVideo)
        XCTAssertEqual(shrunk.videoSha256, try sha256(URL(filePath: try XCTUnwrap(shrunk.videoPath))))
        let track = try await AVURLAsset(url: URL(filePath: try XCTUnwrap(shrunk.videoPath))).loadTracks(withMediaType: .video)[0]
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1280, height: 960))

        for choice in LiveVideo.allCases {
            let copy = try await library.makeCopy(photo, choice)
            let added = try await library.add([photo], [id: try XCTUnwrap(copy)])
            let asset = try fixtures.asset(try XCTUnwrap(added[id]))
            XCTAssertEqual(asset.mediaSubtypes.contains(.photoLive), choice != .drop, "\(choice)")
        }
    }

    func testOnlyALivePhotoTurnedOffWouldPlayAgain() {
        XCTAssertTrue(PhotoLibrary.wouldPlayAgain(hasVideo: true, isLive: false, canTurnLiveOff: false))
        XCTAssertFalse(PhotoLibrary.wouldPlayAgain(hasVideo: true, isLive: false, canTurnLiveOff: true))
        XCTAssertFalse(PhotoLibrary.wouldPlayAgain(hasVideo: true, isLive: true, canTurnLiveOff: false))
        XCTAssertFalse(PhotoLibrary.wouldPlayAgain(hasVideo: false, isLive: false, canTurnLiveOff: false))
    }

    func testALivePhotoTurnedOffDoesNotPlayAgainBeforeIOS27() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("the app cannot make a Live Photo that is turned off") }
        let ids = try await fixtures.add([try await live(), try await live()]) { _, request in request.setLivePhotoVideoPlaybackEnabled(false) }
        let photos = try listed(ids), before27 = newLibrary(canTurnLiveOff: false)
        XCTAssertFalse(try fixtures.asset(ids[0]).mediaSubtypes.contains(.photoLive))
        var copy: PhotoCopy?
        for choice in LiveVideo.allCases {
            copy = try await before27.makeCopy(photos[0], choice)
            XCTAssertNil(try XCTUnwrap(copy).videoPath, "\(choice)")
        }
        let added = try await before27.add(photos, [ids[0]: try XCTUnwrap(copy)])
        XCTAssertEqual(Set(added.keys), [ids[0]])
        XCTAssertEqual(try PHAssetResource.assetResources(for: fixtures.asset(XCTUnwrap(added[ids[0]]))).map(\.type), [.photo])

        let kept = try await library.makeCopy(photos[1], .keep)
        XCTAssertNotNil(kept?.videoPath)
    }

    func testHalfOfACopyIsMadeAgain() async throws {
        let id = try await fixtures.add([try await live()])[0]
        let photo = try listed(id)
        for lost in [{ $0.videoPath }, { $0.path }] as [(PhotoCopy) -> String?] {
            for choice in [LiveVideo.shrink, .keep] {
                let made = try await library.makeCopy(photo, choice)
                try FileManager.default.removeItem(atPath: try XCTUnwrap(lost(try XCTUnwrap(made))))
                let again = try await library.makeCopy(photo, choice)
                XCTAssertTrue(exists(URL(filePath: try XCTUnwrap(again?.path))))
                XCTAssertTrue(exists(URL(filePath: try XCTUnwrap(again?.videoPath))))
            }
        }
        XCTAssertEqual(working, [])
    }

    func testStoppedRemovalLeavesNoHalfCopy() async throws {
        let id = try await fixtures.add([try await live()])[0]
        let photo = try listed(id)
        defer {
            for path in contents(fixtures.folder) {
                try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: fixtures.folder.appending(path: path).path)
            }
        }
        func lock(_ copy: PhotoCopy?) throws { try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: XCTUnwrap(copy).path) }
        try lock(try await library.makeCopy(photo, .keep))
        XCTAssertThrowsError(try library.discardCopies())
        XCTAssertEqual(contents(copies), [])

        try lock(try await library.makeCopy(photo, .keep))
        let copy = try await library.makeCopy(photo, .drop)
        let added = try await library.add([photo], [id: try XCTUnwrap(copy)])
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(contents(copies), [])
    }

    func testDiscardingRemovesEveryCopyAndNothingElse() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")], [(.photo, try fixtures.image(), "IMG_0002.HEIC")], [try smallPhoto()]])
        let photos = try listed(ids)
        try library.discardCopies()
        let added = try await library.add([photos[2]], [:])
        for photo in photos[..<2] {
            let copy = try await library.makeCopy(photo, .shrink)
            XCTAssertNotNil(copy)
        }
        try await setFavorite(ids[0])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copies.path).count, 2)

        try library.discardCopies()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copies.path))
        try await assertLastAdded(added)
        XCTAssertEqual(Set(try library.existing(ids + added.values)), Set(ids + added.values))
        let again = try await library.makeCopy(photos[1], .shrink)
        XCTAssertNotNil(again)
    }

    func testLivePhotoCountsWithItsVideo() async throws {
        let id = try await fixtures.add([try await live(width: 800, height: 600, quality: 0.5)])[0]
        let photo = try listed(id)
        let shrunk = try await library.makeCopy(photo, .shrink)
        XCTAssertNotNil(shrunk)
        let kept = try await library.makeCopy(photo, .keep)
        XCTAssertNil(kept)
    }

    func testLivePhotoCountsWithoutItsVideo() async throws {
        let item = try await live(width: 2600, height: 1950, videoWidth: 1920, videoHeight: 1440)
        let id = try await fixtures.add([item])[0]
        let made = try await library.makeCopy(try listed(id), .keep)
        let copy = try XCTUnwrap(made)
        let old = try item.map { try fileSize($0.1) }, new = try fileSize(URL(filePath: copy.path))
        XCTAssertGreaterThan(Double(new + old[1]), 0.7 * Double(old[0] + old[1]), "the test file did not produce this case")
    }

    func testEditedLivePhotoWithoutItsNumberStaysLive() async throws {
        let item = try await live()
        let edited: [(PHAssetResourceType, URL, String)] = [
            (.fullSizePhoto, try fixtures.image(), "FullSizeRender.heic"), (.fullSizePairedVideo, item[1].1, "FullSizeRender.mov"), try edits("a")]
        let id = try await fixtures.add([item + edited])[0]
        let photo = try listed(id)
        for choice in [LiveVideo.keep, .shrink] {
            let copy = try await library.makeCopy(photo, choice)
            let added = try await library.add([photo], [id: try XCTUnwrap(copy)])
            XCTAssertTrue(try fixtures.asset(try XCTUnwrap(added[id])).mediaSubtypes.contains(.photoLive))
        }
    }

    func testAddKeepsDateLocationFavoriteAlbumsAndDescription() async throws {
        let albums = [try await fixtures.album(), try await fixtures.album()], date = Date(timeIntervalSince1970: 1_580_000_000)
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")], [try smallPhoto()]]) { index, request in
            request.creationDate = date
            request.location = CLLocation(latitude: 37.5, longitude: 127.25)
            request.isFavorite = true
            if #available(iOS 27, *) {
                request.caption = "caption"
                ["one", "two"].forEach(request.addKeyword)
            }
            for album in albums { PHAssetCollectionChangeRequest(for: album)?.addAssets([request.placeholderForCreatedAsset!] as NSArray) }
        }
        let photos = try listed(ids)
        let made = try await library.makeCopy(photos[0], .shrink)
        let added = try await library.add(photos, [ids[0]: try XCTUnwrap(made)])
        XCTAssertEqual(Set(added.keys), Set(ids))
        XCTAssertEqual(working, [])
        XCTAssertEqual(contents(copies), [])

        for id in ids {
            let new = try XCTUnwrap(added[id]), asset = try fixtures.asset(new)
            XCTAssertEqual(asset.creationDate, date)
            XCTAssertEqual(asset.location?.coordinate.latitude ?? 0, 37.5, accuracy: 0.0001)
            XCTAssertEqual(asset.location?.coordinate.longitude ?? 0, 127.25, accuracy: 0.0001)
            XCTAssertTrue(asset.isFavorite)
            for album in albums { XCTAssertTrue(fixtures.members(album).contains(new)) }
            if #available(iOS 27, *) {
                XCTAssertEqual(asset.extendedMetadata.caption, "caption")
                XCTAssertEqual(Set(asset.extendedMetadata.keywords), ["one", "two"])
            }
        }
        let copy = PHAssetResource.assetResources(for: try fixtures.asset(try XCTUnwrap(added[ids[0]])))
        XCTAssertEqual(copy.map(\.originalFilename), ["IMG_0001.HEIC"])
        let sha = try await stored(try XCTUnwrap(added[ids[0]]))
        XCTAssertEqual(sha, ["1 IMG_0001.HEIC \(try XCTUnwrap(made).sha256)"])
    }

    func testRemovedLocationAndDescriptionStayRemoved() async throws {
        let url = try fixtures.image(width: 800, height: 600, quality: 0.5, properties: [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.5, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 127.25, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "caption"]])
        let id = try await fixtures.add([[(.photo, url, "IMG_0001.HEIC")]])[0]
        let original = try fixtures.asset(id)
        XCTAssertNotNil(original.location)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest(for: original)
            request.location = nil
            if #available(iOS 27, *) { request.caption = "" }
        }
        let added = try await library.add([try listed(id)], [:])
        let asset = try fixtures.asset(try XCTUnwrap(added[id]))
        XCTAssertNil(asset.location)
        if #available(iOS 27, *) { XCTAssertNil(asset.extendedMetadata.caption) }
    }

    func testOnlyOrdinaryAlbumsGetTheCopy() {
        XCTAssertTrue(PhotoLibrary.takesCopies(.albumRegular, canAdd: true))
        XCTAssertFalse(PhotoLibrary.takesCopies(.albumRegular, canAdd: false))
        XCTAssertFalse(PhotoLibrary.takesCopies(.albumCloudShared, canAdd: true))
    }

    func testPhotosThatChangedOrAreGoneAreLeftOut() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")], [try smallPhoto()], [try smallPhoto()]])
        var photos = try listed(ids)
        let made = try await library.makeCopy(photos[0], .shrink)
        try await setFavorite(ids[0])
        try await setFavorite(ids[1])
        photos.append(PhonePhoto(id: "missing photo/L0/001", modifiedAt: 0, takenAt: 0, isVideo: false, burstId: nil))
        let added = try await library.add(photos, [ids[0]: try XCTUnwrap(made)])
        XCTAssertEqual(Set(added.keys), [ids[2]])

        let stale = try await library.add([try listed(ids[0])], [ids[0]: try XCTUnwrap(made)])
        XCTAssertEqual(stale, [:])
    }

    func testPhotoThatChangesDuringTheExportIsLeftOut() async throws {
        let ids = try await fixtures.add([[try smallPhoto()]] + (0..<300).map { _ in
            [(.photo, try fixtures.image("a.jpg", type: .jpeg, width: 32, height: 32, detail: false), "IMG_0001.JPG")]
        })
        let photos = try listed(ids), library = library!
        async let result = library.add(photos, [:])
        while working.count < 3 { try await Task.sleep(for: .milliseconds(1)) }
        try await setFavorite(ids[0])
        XCTAssertLessThan(working.count, 300, "changed too late to check this")
        let added = try await result
        XCTAssertEqual(Set(added.keys), Set(ids.dropFirst()))
    }

    func testUnshrunkItemsKeepEveryFileAndLookTheSame() async throws {
        let video = try await fixtures.movie(), raw = try dng()
        let ids = try await fixtures.add([
            [try smallPhoto()],
            [(.video, video, "IMG_0004.MOV")],
            [(.photo, try fixtures.image(width: 1600, height: 1200), "IMG_0005.HEIC"),
             (.fullSizePhoto, try fixtures.image(width: 1000, height: 1000), "FullSizeRender.heic"), try edits("a")],
            [(.video, video, "IMG_0006.MOV"), (.fullSizeVideo, try await fixtures.movie(width: 640, height: 480), "FullSizeRender.mov"), try edits("b")],
            try await live(width: 1600, height: 1200, videoWidth: 640, videoHeight: 480),
            try await live(width: 1600, height: 1200, videoWidth: 640, videoHeight: 480),
            [(.photo, try fixtures.image("a.jpg", type: .jpeg, width: 512, height: 384), "IMG_0007.JPG"), (.alternatePhoto, raw, "IMG_0007.DNG")],
        ]) { index, request in
            guard #available(iOS 27, *) else { return }
            if index == 5 { request.setLivePhotoVideoPlaybackEnabled(false) }
            if index == 6 { request.originalResourceChoice = .raw }
        }
        let added = try await library.add(try listed(ids), [:])
        XCTAssertEqual(added.count, ids.count)
        for id in ids {
            let new = try XCTUnwrap(added[id])
            let before = try await stored(id), after = try await stored(new)
            XCTAssertEqual(after, before)
            let old = try fixtures.asset(id), asset = try fixtures.asset(new)
            XCTAssertEqual([asset.pixelWidth, asset.pixelHeight], [old.pixelWidth, old.pixelHeight])
            XCTAssertEqual(asset.playbackStyle, old.playbackStyle)
            XCTAssertEqual(asset.mediaSubtypes, old.mediaSubtypes)
            XCTAssertEqual(asset.hasAdjustments, old.hasAdjustments)
            XCTAssertEqual(asset.adjustmentFormatIdentifier, old.adjustmentFormatIdentifier)
            if #available(iOS 27, *) { XCTAssertEqual(asset.originalResourceChoice, old.originalResourceChoice) }
        }
        XCTAssertEqual(working, [])
    }

    func testBurstPhotoIsAddedOnlyAsACopyOutsideTheBurst() async throws {
        let ids = try await fixtures.add(try burst(3))
        let photos = try listed(ids)
        let made = try await library.makeCopy(try listed(ids[1]), .shrink)
        let added = try await library.add(photos, [ids[1]: try XCTUnwrap(made)])
        XCTAssertEqual(Set(added.keys), [ids[1]])
        XCTAssertNil(try fixtures.asset(try XCTUnwrap(added[ids[1]])).burstIdentifier)
    }

    func testFailedAddChangesNothingAndKeepsTheCopies() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")], [(.photo, try fixtures.image(), "IMG_0002.HEIC")], [try smallPhoto()]])
        let photos = try listed(ids)
        let first = try await library.makeCopy(photos[0], .shrink), second = try await library.makeCopy(photos[1], .shrink)
        let good = try XCTUnwrap(first), bad = try XCTUnwrap(second)
        let intact = try Data(contentsOf: URL(filePath: bad.path))
        try Data("not a photo".utf8).write(to: URL(filePath: bad.path))

        let count = try library.list().count
        do {
            _ = try await library.add(photos, [ids[0]: good, ids[1]: bad])
            XCTFail("must fail")
        } catch { XCTAssertEqual((error as NSError).domain, PHPhotosErrorDomain) }
        XCTAssertEqual(try library.list().count, count)
        XCTAssertEqual(try sha256(URL(filePath: good.path)), good.sha256)
        XCTAssertEqual(working, [])

        try intact.write(to: URL(filePath: bad.path))
        let added = try await library.add(photos, [ids[0]: good, ids[1]: bad])
        XCTAssertEqual(added.count, 3)
    }

    func testLastAddedIsKnownToANewObjectAndOnlyForTheLastCall() async throws {
        let ids = try await fixtures.add([[try smallPhoto()], [try smallPhoto()], [try smallPhoto()]])
        let photos = try listed(ids)
        try await assertLastAdded([:])
        let first = try await library.add(Array(photos[..<2]), [:])
        XCTAssertEqual(first.count, 2)
        try await assertLastAdded(first)
        let second = try await library.add([photos[2]], [:])
        try await assertLastAdded(second)
        _ = try await library.add([], [:])
        try await assertLastAdded([:])
    }

    func testLastAddedLeavesOutItemsThatAreNotInTheLibrary() async throws {
        let ids = try await fixtures.add([[try smallPhoto()]])
        let added = try await library.add(try listed(ids), [:])
        var record = try saved()
        XCTAssertEqual(record, added)
        record["original/L0/001"] = "missing photo/L0/001"
        try JSONEncoder().encode(record).write(to: self.record)
        try await assertLastAdded(added)
    }

    func testLastAddedWaitsForItemsThatAreStillBeingAdded() async throws {
        let ids = try await fixtures.add(try (0..<500).map { _ in
            [(.photo, try fixtures.image("a.jpg", type: .jpeg, width: 32, height: 32, detail: false), "IMG_0001.JPG")]
        })
        let photos = try listed(ids), library = library!
        async let result = library.add(photos, [:])
        while !FileManager.default.fileExists(atPath: record.path) { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(try library.existing(Array(try saved().values)), [], "must be recorded before iOS finishes adding")
        let last = try await newLibrary().lastAdded(), added = try await result
        XCTAssertEqual(added.count, 500)
        XCTAssertEqual(last, added)
    }

    func testLastAddedStopsWaitingAtTheLimitAndDoesNotWaitAgain() async throws {
        try saveUnknownRecord()
        let start = ContinuousClock.now, last = try await newLibrary(lastAddedLimit: .milliseconds(1500)).lastAdded()
        XCTAssertEqual(last, [:])
        let waited = ContinuousClock.now - start
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(1500))
        XCTAssertLessThan(waited, .milliseconds(2500))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        try await assertLastAdded([:])
    }

    func testAFailedAddLeavesNoRecord() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")], [try smallPhoto()]])
        let photos = try listed(ids)
        _ = try await library.add([photos[1]], [:])
        let made = try await library.makeCopy(photos[0], .shrink), copy = try XCTUnwrap(made)
        try Data("not a photo".utf8).write(to: URL(filePath: copy.path))
        do {
            _ = try await library.add(photos, [ids[0]: copy])
            XCTFail("must fail")
        } catch { XCTAssertEqual((error as NSError).domain, PHPhotosErrorDomain) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
        try await assertLastAdded([:])
    }

    func testWaitingDoesNotRemoveTheRecordOfANewerAdd() async throws {
        let ids = try await fixtures.add([[try smallPhoto()]])
        let photos = try listed(ids), waiting = newLibrary(lastAddedLimit: .milliseconds(1500))
        try saveUnknownRecord()
        async let result = waiting.lastAdded()
        try await Task.sleep(for: .milliseconds(300))
        let added = try await library.add(photos, [:]), last = try await result
        XCTAssertEqual(last, [:])
        try await assertLastAdded(added)
    }

    func testFilesOfAnEarlierRunGoOnlyOnceItsAddIsSettled() async throws {
        let id = try await fixtures.add([[try smallPhoto()]])[0]
        let exported = try await library.export(id, .photo), old = temporary.appending(path: "earlier run/video.mov")
        func leave() throws {
            try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: 10).write(to: old)
        }
        try leave()
        try saveUnknownRecord()
        let waiting = newLibrary(lastAddedLimit: .milliseconds(1500))
        async let result = waiting.lastAdded()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertTrue(exists(old))
        _ = try await result
        XCTAssertFalse(exists(old))

        try leave()
        try await assertLastAdded([:])
        XCTAssertFalse(exists(old))
        XCTAssertTrue(exists(URL(filePath: exported.path)))
    }

    func testWithoutFullAccessNothingIsAnsweredAndTheRecordStays() async throws {
        let id = try await fixtures.add([[try smallPhoto()]])[0]
        let added = try await library.add([try listed(id)], [:])
        for status in [PHAuthorizationStatus.limited, .denied, .notDetermined] {
            let library = newLibrary(lastAddedLimit: .zero, access: status)
            for call in [{ _ = try await library.lastAdded() }, { _ = try library.existing([id]) },
                         { _ = try await library.delete(["missing photo/L0/001"]) }] as [() async throws -> Void] {
                do {
                    try await call()
                    XCTFail("must fail")
                } catch { XCTAssertEqual((error as? PHPhotosError)?.code, .accessUserDenied) }
            }
        }
        try await assertLastAdded(added)
    }

    func testCopyOfAnotherPhotoIsNotAdded() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")], [(.photo, try fixtures.image(), "IMG_0002.HEIC")]])
        let photos = try listed(ids)
        let made = try await library.makeCopy(photos[1], .shrink), other = try XCTUnwrap(made)
        let copy = PhotoCopy(photoId: ids[1], path: other.path, sha256: other.sha256, videoPath: nil, videoSha256: nil,
                             photoModifiedAt: photos[0].modifiedAt)
        let added = try await library.add([photos[0]], [ids[0]: copy])
        XCTAssertEqual(added, [:])
    }

    func testCopiesTakeThePlaceOfTheirOriginalsInEachAlbum() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")]] + (0..<8).map { _ in [try smallPhoto()] })
        let photos = try listed(ids)
        let orders = [[5, 2, 7, 0, 3, 8, 6, 1, 4], [1, 6, 3]].map { $0.map { ids[$0] } }
        let albums = [try await fixtures.album(orders[0]), try await fixtures.album(orders[1])]
        let made = try await library.makeCopy(photos[0], .shrink)
        var added = try await library.add(Array(photos[..<4]), [ids[0]: try XCTUnwrap(made)])
        added.merge(try await library.add(Array(photos[4..<8]), [:])) { $1 }
        XCTAssertEqual(added.count, 8)
        for (album, order) in zip(albums, orders) {
            XCTAssertEqual(fixtures.members(album).filter { added[$0] == nil }, order.map { added[$0] ?? $0 })
            XCTAssertEqual(fixtures.members(album).filter(ids.contains), order)
        }
    }

    func testCopiesOfABurstTakeItsPlaceInTheAlbum() async throws {
        let ids = try await fixtures.add([[try smallPhoto()]] + burst(3) + [[try smallPhoto()]])
        let album = try await fixtures.album([ids[4]] + ids[1...3] + [ids[0]])
        let photos = try listed(ids)
        var copies: [String: PhotoCopy] = [:]
        for photo in photos where photo.burstId != nil { copies[photo.id] = try await library.makeCopy(photo, .shrink) }
        let added = try await library.add(photos, copies)
        XCTAssertEqual(added.count, 5)
        let new = fixtures.members(album).filter { !ids.contains($0) }
        XCTAssertEqual(new.first, added[ids[4]])
        XCTAssertEqual(new.last, added[ids[0]])
        XCTAssertEqual(new.count, 5)
    }

    func testHiddenItemsInTheAlbumDoNotShiftThePlaces() async throws {
        let ids = try await fixtures.add([[try smallPhoto()], [try smallPhoto()]]), album = try await fixtures.album()
        let hidden = try fixtures.image(width: 800, height: 600), visible = try [ids[1], ids[0]].map(fixtures.asset)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: hidden, options: nil)
            request.isHidden = true
            PHAssetCollectionChangeRequest(for: album)?.addAssets([request.placeholderForCreatedAsset!] + visible as NSArray)
        }
        let added = try await library.add(try listed(ids), [:])
        XCTAssertEqual(fixtures.members(album), [ids[1], added[ids[1]], ids[0], added[ids[0]]])
    }

    func testNothingIsAddedWhenTheIdsCannotBeSaved() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")], [try smallPhoto()]])
        let album = try await fixtures.album(ids)
        let photos = try listed(ids), folder = record.deletingLastPathComponent()
        let made = try await library.makeCopy(photos[0], .shrink), copy = try XCTUnwrap(made)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let count = try library.list().count
        do {
            _ = try await library.add(photos, [ids[0]: copy])
            XCTFail("must fail")
        } catch { XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain) }
        XCTAssertEqual(try library.list().count, count)
        XCTAssertEqual(Set(fixtures.members(album)), Set(ids))
        try await assertLastAdded([:])
        XCTAssertEqual(try sha256(URL(filePath: copy.path)), copy.sha256)
        XCTAssertEqual(working, [])
    }

    func testOrderStaysTheSameAcrossBatches() async throws {
        let ids = try await fixtures.add(try (0..<1200).map { _ in
            [(.photo, try fixtures.image("a.jpg", type: .jpeg, width: 32, height: 32, detail: false), "IMG_0001.JPG")]
        })
        let photos = try listed(ids)
        XCTAssertEqual(photos.map(\.id), ids)
        var added: [String: String] = [:]
        for start in stride(from: 0, to: photos.count, by: 500) {
            added.merge(try await library.add(Array(photos[start..<min(start + 500, photos.count)]), [:])) { $1 }
        }
        XCTAssertEqual(added.count, 1200)
        XCTAssertEqual(try listed(Array(added.values)).map(\.id), ids.map { added[$0] })
    }

    func testExistingFindsEveryBurstMember() async throws {
        let ids = try await fixtures.add(try burst(3) + [[try smallPhoto()]])
        XCTAssertEqual(Set(try library.existing(ids + ["missing photo/L0/001"])), Set(ids))
        XCTAssertEqual(try library.existing([]), [])
    }

    func testDeletionTargetsAreExactlyTheGivenItems() async throws {
        let ids = try await fixtures.add([[try smallPhoto()], [try smallPhoto()]] + burst(4))
        let main = try XCTUnwrap(ids.first { try fixtures.asset($0).representsBurst })
        let others = ids[2...].filter { $0 != main }
        func targets(_ ids: [String]) -> Set<String> { Set(library.deletionTargets(ids).map(\.localIdentifier)) }

        XCTAssertEqual(targets([ids[0], "missing photo/L0/001"]), [ids[0]])
        XCTAssertEqual(targets(["missing photo/L0/001"]), [])
        for some in [[main], [main, others[0]], [others[0]], others] {
            XCTAssertEqual(targets([ids[0]] + some), [ids[0]])
        }
        XCTAssertEqual(targets([main] + others), Set([main] + others))
    }

    func testOnlyTheRefusalOfTheUserIsARefusal() {
        XCTAssertTrue(PhotoLibrary.isRefusal(NSError(domain: PHPhotosErrorDomain, code: 3072)))
        XCTAssertFalse(PhotoLibrary.isRefusal(NSError(domain: PHPhotosErrorDomain, code: -1)))
        XCTAssertFalse(PhotoLibrary.isRefusal(NSError(domain: NSCocoaErrorDomain, code: 3072)))
    }

    func testFreeBytesIsWhatAWriteCanUse() throws {
        var volume = statfs()
        XCTAssertEqual(statfs(NSHomeDirectory(), &volume), 0)
        XCTAssertEqual(Double(try library.freeBytes()), Double(volume.f_bavail) * Double(volume.f_bsize), accuracy: 100_000_000)
    }
}
