import Photos
import XCTest

final class DeletionDialogTests: XCTestCase {
    private var fixtures: Fixtures!
    private var library: PhotoLibrary!

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCTAssertEqual(PHPhotoLibrary.authorizationStatus(for: .readWrite), .authorized, "grant access with simctl privacy first")
        fixtures = try Fixtures()
        library = PhotoLibrary(copies: fixtures.folder.appending(path: "copies"),
                               record: fixtures.folder.appending(path: "last-added.json"),
                               temporary: fixtures.folder.appending(path: "temporary"), screen: (2340, 1080))
    }

    override func tearDown() { fixtures.remove() }

    private func delete(_ ids: [String], accept: Bool) async throws -> Bool {
        let library = library!
        async let result = library.delete(ids)
        try await answerDialog(accept: accept)
        return try await result
    }

    @MainActor private func answerDialog(accept: Bool) throws {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 30))
        XCTAssertEqual(alert.buttons.count, 2)
        alert.buttons.element(boundBy: accept ? 1 : 0).tap()
    }

    private func add(_ count: Int) async throws -> [String] {
        try await fixtures.add(try (0..<count).map { _ in
            [(.photo, try fixtures.image(width: 800, height: 600), "IMG_0001.HEIC")]
        })
    }

    func testRefusalKeepsEverythingAndAcceptanceDeletesOnlyTheGiven() async throws {
        let ids = try await add(3)
        let photos = try library.list().filter { ids.contains($0.id) }

        let refused = try await delete([ids[0], ids[1]], accept: false)
        XCTAssertFalse(refused)
        XCTAssertEqual(Set(try library.existing(ids)), Set(ids))

        let accepted = try await delete([ids[0], ids[1]], accept: true)
        XCTAssertTrue(accepted)
        XCTAssertEqual(try library.existing(ids), [ids[2]])
        XCTAssertEqual(try library.list().map(\.id).filter(ids.contains), [ids[2]])

        let added = try await library.add(photos, [:])
        XCTAssertEqual(Set(added.keys), [ids[2]])
    }

    func testAlbumKeepsItsOrderAfterTheOriginalsAreDeleted() async throws {
        let ids = try await add(5), order = [3, 0, 4, 2, 1].map { ids[$0] }
        let album = try await fixtures.album(order)
        let photos = try library.list().filter { ids.contains($0.id) }
        var added = try await library.add(Array(photos[..<3]), [:])
        added.merge(try await library.add(Array(photos[3...]), [:])) { $1 }
        let done = try await delete(ids, accept: true)
        XCTAssertTrue(done)
        XCTAssertEqual(fixtures.members(album), order.map { added[$0] })
    }

    private func burst() async throws -> (main: String, others: [String]) {
        let number = UUID().uuidString
        let ids = try await fixtures.add(try (0..<4).map { _ in
            [(.photo, try fixtures.image(width: 3000, height: 2000, maker: ["11": number]), "IMG_0001.HEIC")]
        })
        let main = try XCTUnwrap(ids.first { try fixtures.asset($0).representsBurst })
        return (main, ids.filter { $0 != main })
    }

    private func assertBurstStays(_ named: (String, [String]) -> [String]) async throws {
        let (main, others) = try await burst(), single = try await add(1)[0]
        let done = try await delete(named(main, others) + [single], accept: true)
        XCTAssertTrue(done)
        XCTAssertEqual(Set(try library.existing([main, single] + others)), Set([main] + others))
    }

    func testMainPhotoAloneIsNotDeleted() async throws { try await assertBurstStays { main, _ in [main] } }

    func testMainPhotoAndAnotherAreNotDeleted() async throws { try await assertBurstStays { main, others in [main, others[0]] } }

    func testAnotherPhotoOfTheBurstIsNotDeleted() async throws { try await assertBurstStays { _, others in [others[0]] } }

    func testWholeBurstIsDeletedAndItsCopiesStay() async throws {
        let (main, others) = try await burst()
        let ids = [main] + others
        let photos = try library.list().filter { ids.contains($0.id) }
        var copies: [String: PhotoCopy] = [:]
        for photo in photos { copies[photo.id] = try await library.makeCopy(photo, .shrink) }
        let added = try await library.add(photos, copies)
        XCTAssertEqual(added.count, 4)

        let done = try await delete(ids, accept: true)
        XCTAssertTrue(done)
        XCTAssertEqual(try library.existing(ids), [])
        XCTAssertEqual(Set(try library.existing(Array(added.values))), Set(added.values))
    }
}
