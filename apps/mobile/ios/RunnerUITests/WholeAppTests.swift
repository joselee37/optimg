import CryptoKit
import Photos
import XCTest

final class WholeAppTests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "today.superb.optimgMobile")
    private var fixtures: Fixtures!
    private var library: PhotoLibrary!
    private var pc: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let folder = ProcessInfo.processInfo.environment["OPTIMG_TEST_PC"] else { throw XCTSkip("no PC for the test") }
        pc = URL(filePath: folder)
        XCTAssertEqual(PHPhotoLibrary.authorizationStatus(for: .readWrite), .authorized, "grant access with simctl privacy first")
        fixtures = try Fixtures()
        library = PhotoLibrary(copies: fixtures.folder.appending(path: "copies"),
                               record: fixtures.folder.appending(path: "last-added.json"),
                               temporary: fixtures.folder.appending(path: "temporary"), screen: (2340, 1080))
    }

    override func tearDown() { fixtures?.remove() }

    @MainActor private func launch(_ arguments: [String] = []) throws {
        app.launchEnvironment["OPTIMG_TEST_QR"] = try String(contentsOf: pc.appending(path: "qr.txt"), encoding: .utf8)
        app.launchArguments = arguments
        app.launch()
    }

    @MainActor private func element(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    @MainActor private func see(_ text: String, seconds: Double = 120) {
        XCTAssertTrue(element(text).waitForExistence(timeout: seconds), "not on the screen: \(text)\n\(app.debugDescription)")
    }

    @MainActor private func tap(_ name: String) {
        let button = app.buttons[name]
        XCTAssertTrue(button.waitForExistence(timeout: 30), "no button: \(name)\n\(app.debugDescription)")
        let usable = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: button)
        wait(for: [usable], timeout: 120)
        button.tap()
    }

    @MainActor private func shot(_ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["OPTIMG_TEST_SHOTS"] else { return }
        Thread.sleep(forTimeInterval: 0.7)
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(filePath: folder).appending(path: "\(name).png"))
    }

    @MainActor private func answerDeletion(accept: Bool, shot name: String) throws {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 120))
        try shot(name)
        for _ in 0..<5 {
            alert.buttons.element(boundBy: accept ? 1 : 0).tap()
            if alert.waitForNonExistence(timeout: 5) { return }
        }
        XCTFail("the deletion dialog stays open")
    }

    private func hash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func hashesOnPc() throws -> [String] {
        let photos = pc.appending(path: "photos")
        let files = FileManager.default.enumerator(at: photos, includingPropertiesForKeys: [.isRegularFileKey])!
        return try files.compactMap { $0 as? URL }
            .filter { try !$0.path.contains("/.optimg/") && $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            .map(hash).sorted()
    }

    private func names() throws -> [String] {
        try library.list().map { photo in
            let asset = try fixtures.asset(photo.id)
            let name = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? ""
            return (name as NSString).deletingPathExtension
        }
    }

    @MainActor func testPairBackUpAndReplace() async throws {
        let live = UUID().uuidString
        let files: [[(PHAssetResourceType, URL, String)]] = [
            [(.photo, try fixtures.image(type: .jpeg), "JPEG.JPG")],
            [(.photo, try fixtures.image(width: 800, height: 600, quality: 0.5), "SMALL.HEIC")],
            [(.photo, try fixtures.image(), "HEIC.HEIC")],
            [(.video, try await fixtures.movie(), "VIDEO.MOV")],
            [(.photo, try fixtures.image(maker: ["17": live]), "LIVE.HEIC"),
             (.pairedVideo, try await fixtures.movie(width: 1744, height: 1308, contentID: live), "LIVE.MOV")],
        ]
        let hashes = try files.flatMap { try $0.map { try hash($0.1) } }
        let ids = try await fixtures.add(files) { index, request in
            request.creationDate = Date(timeIntervalSince1970: 1_700_000_000 - Double(index) * 86_400)
        }
        let album = try await fixtures.album([ids[2], ids[0]])
        let before = try library.list(), order = try names()
        let modified = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0.modifiedAt) })
        XCTAssertTrue(Set(ids).isSubset(of: before.map(\.id)))

        try launch()
        see("scan its QR code.")
        try shot("01-pair")
        tap("Test QR code")
        see("PC: optimg test PC")
        XCTAssertTrue(app.buttons["optimg"].waitForExistence(timeout: 10))
        try shot("02-home")

        tap("backup")
        see("Saved \(before.count) items to the PC.")
        try shot("03-backed-up")
        let saved = try hashesOnPc()
        for hash in hashes { XCTAssertEqual(saved.filter { $0 == hash }.count, 1) }

        tap("optimg")
        see("Optimize ")
        try shot("04-question")
        tap("Cancel")
        XCTAssertEqual(try library.list(), before)

        tap("optimg")
        tap("Optimize")
        try answerDeletion(accept: false, shot: "05-ios-dialog")
        see("Tap Delete originals.")
        try shot("06-refused")
        XCTAssertEqual(Set(try library.existing(before.map(\.id))), Set(before.map(\.id)))
        let changed = try library.list().filter { modified[$0.id] != nil && modified[$0.id] != $0.modifiedAt }.map(\.id)
        XCTAssertEqual(changed, [], "adding copies changes the modification time of the originals")
        XCTAssertEqual(fixtures.members(album).count, 4)

        tap("Delete originals")
        try answerDeletion(accept: true, shot: "07-ios-dialog-again")
        see("Optimized ")
        try shot("08-replaced")
        XCTAssertEqual(try names(), order)
        XCTAssertEqual(try library.existing(ids), [])
        let albumNames = try fixtures.members(album).map { id in
            PHAssetResource.assetResources(for: try fixtures.asset(id)).first?.originalFilename
        }
        XCTAssertEqual(albumNames, ["HEIC.HEIC", "JPEG.HEIC"])

        tap("backup")
        see("Nothing new to back up.")
        try shot("09-nothing-to-back-up")
        XCTAssertEqual(try hashesOnPc(), saved)
    }

    @MainActor func testScreensAfterRelaunch() throws {
        try launch()
        see("PC: optimg test PC")
        tap("Menu")
        try shot("10-menu")
        element("Connect another PC").tap()
        tap("Test QR code")
        see("PC: optimg test PC")
        tap("Menu")
        element("Connect another PC").tap()
        tap("Test QR code")
        see("This QR code was already used.")
        try shot("11-used-code")
        tap("Back")
        see("PC: optimg test PC")

        try launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        see("PC: optimg test PC")
        try shot("12-home-largest-text")
    }
}
