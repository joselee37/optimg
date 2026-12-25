import Flutter
import Photos
import XCTest
@testable import Runner

final class PhotoChannelTests: XCTestCase {
    private var fixtures: Fixtures!
    private var channel: PhotoChannel!

    @MainActor override func setUp() async throws {
        fixtures = try Fixtures()
        channel = PhotoChannel(library: PhotoLibrary(copies: fixtures.folder.appending(path: "copies"),
                                                     record: fixtures.folder.appending(path: "last-added.json"),
                                                     temporary: fixtures.folder.appending(path: "temporary"), screen: (2340, 1080)))
    }

    override func tearDown() { fixtures.remove() }

    @MainActor private func call(_ method: String, _ arguments: Any? = nil) async throws -> Any? {
        let codec = FlutterStandardMethodCodec.sharedInstance()
        let sent = codec.decodeMethodCall(codec.encode(FlutterMethodCall(methodName: method, arguments: arguments)))
        return await withCheckedContinuation { done in
            channel.handle(sent) { result in
                XCTAssertTrue(Thread.isMainThread)
                if let error = result as? FlutterError {
                    done.resume(returning: error)
                } else if (result as AnyObject?) === FlutterMethodNotImplemented {
                    done.resume(returning: result)
                } else {
                    done.resume(returning: codec.decodeEnvelope(codec.encodeSuccessEnvelope(result)))
                }
            }
        }
    }

    private typealias Map = [String: Any]

    @MainActor func testWholePathThroughPlainMaps() async throws {
        let ids = try await fixtures.add([[(.photo, try fixtures.image(), "IMG_0001.HEIC")]])
        let list = try await call("list") as? [Map]
        let photo = try XCTUnwrap(list?.first { $0["id"] as? String == ids[0] })
        XCTAssertEqual(photo["isVideo"] as? Bool, false)
        XCTAssertEqual(photo["modifiedAt"] as? Int, try XCTUnwrap(fixtures.asset(ids[0]).modificationDate).microseconds)
        XCTAssertNotNil(photo["takenAt"] as? Int)

        let files = try await call("files", ids[0]) as? [[String: String]]
        XCTAssertEqual(files, [["kind": "photo", "name": "IMG_0001.HEIC"]])
        let exported = try await call("export", ["id": ids[0], "kind": "photo"]) as? Map
        XCTAssertEqual((exported?["sha256"] as? String)?.count, 64)
        XCTAssertGreaterThan(exported?["size"] as? Int ?? 0, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported?["path"] as? String ?? ""))

        let made = try await call("makeCopy", ["photo": photo, "liveVideo": "drop"]) as? Map
        let copy = try XCTUnwrap(made)
        XCTAssertEqual(copy["photoModifiedAt"] as? Int, photo["modifiedAt"] as? Int)
        let added = try await call("add", ["photos": [photo], "copies": [ids[0]: copy]]) as? [String: String]
        let new = try XCTUnwrap(added?[ids[0]])
        let last = try await call("lastAdded") as? [String: String]
        XCTAssertEqual(last, added)
        let again = try await call("makeCopy", ["photo": photo, "liveVideo": "drop"]) as? Map
        let discarded = try await call("discardCopies")
        XCTAssertNil(discarded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(again?["path"] as? String)))
        let existing = try await call("existing", [new, "missing photo/L0/001"]) as? [String]
        XCTAssertEqual(existing, [new])
        let deleted = try await call("delete", ["missing photo/L0/001"]) as? Bool
        XCTAssertEqual(deleted, true)
        let free = try await call("freeBytes") as? Int
        XCTAssertGreaterThan(free ?? 0, 0)
        let access = try await call("requestFullAccess") as? Bool
        XCTAssertEqual(access, true)
    }

    @MainActor func testBurstIdCrossesTheChannel() async throws {
        let number = UUID().uuidString
        let ids = try await fixtures.add([["11": number], ["11": number], nil].map { maker in
            [(.photo, try fixtures.image(width: 800, height: 600, maker: maker), "IMG_0001.HEIC")]
        })
        let list = (try await call("list") as? [Map] ?? []).filter { ids.contains($0["id"] as? String ?? "") }
        let burst = try XCTUnwrap(fixtures.asset(ids[0]).burstIdentifier)
        XCTAssertEqual(list.map { $0["burstId"] as? String }, [burst, burst, nil])
    }

    @MainActor func testNoCopyIsNull() async throws {
        let id = try await fixtures.add([[(.photo, try fixtures.image(width: 800, height: 600, quality: 0.5), "IMG_0001.HEIC")]])[0]
        let list = try await call("list") as? [Map]
        let result = try await call("makeCopy", ["photo": try XCTUnwrap(list?.first { $0["id"] as? String == id }), "liveVideo": "shrink"])
        XCTAssertNil(result)
    }

    @MainActor func testErrorsHaveStableCodes() async throws {
        let missing = try await call("export", ["id": "missing photo/L0/001", "kind": "photo"]) as? FlutterError
        XCTAssertEqual(missing?.code, "PhotoUnavailable")
        XCTAssertEqual(PhotoChannel.flutterError(NSError(domain: PHPhotosErrorDomain, code: -1)).code, "PHPhotosErrorDomain -1")
        let unknown = try await call("missing method")
        XCTAssertTrue(unknown as AnyObject === FlutterMethodNotImplemented)
    }

    @MainActor func testMainThreadStaysFreeDuringHeavyWork() async throws {
        let number = UUID().uuidString
        let id = try await fixtures.add([[(.photo, try fixtures.image(maker: ["17": number]), "IMG_0001.HEIC"),
                                          (.pairedVideo, try await fixtures.movie(width: 1744, height: 1308, contentID: number), "IMG_0001.MOV")]])[0]
        let list = try await call("list") as? [Map]
        let photo = try XCTUnwrap(list?.first { $0["id"] as? String == id })
        var last = Date(), longest = 0.0
        let timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
            longest = max(longest, Date().timeIntervalSince(last))
            last = Date()
        }
        let start = Date()
        let copy = try await call("makeCopy", ["photo": photo, "liveVideo": "shrink"])
        longest = max(longest, Date().timeIntervalSince(last))
        timer.invalidate()
        XCTAssertNotNil(copy)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.5, "the work ended too soon to check this")
        XCTAssertLessThan(longest, 0.3)
    }
}
