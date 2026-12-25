import Flutter

final class PhotoChannel {
    private let library: PhotoLibrary

    init(library: PhotoLibrary) { self.library = library }

    func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let library = library, method = call.method
        nonisolated(unsafe) let arguments = call.arguments, result = result
        Task.detached {
            nonisolated(unsafe) let answer: Any?
            do { answer = try await Self.answer(library, method, arguments) } catch { answer = Self.flutterError(error) }
            await MainActor.run { result(answer) }
        }
    }

    private static func answer(_ library: PhotoLibrary, _ method: String, _ arguments: Any?) async throws -> Any? {
        let map = arguments as? [String: Any] ?? [:]
        switch method {
        case "requestFullAccess": return await PhotoLibrary.requestFullAccess()
        case "list": return try library.list().map(\.map)
        case "files": return try library.files(arguments as! String).map { ["kind": $0.kind.rawValue, "name": $0.name] }
        case "export":
            let file = try await library.export(map["id"] as! String, PhotoFileKind(rawValue: map["kind"] as! String)!)
            return ["path": file.path, "sha256": file.sha256, "size": file.size]
        case "makeCopy":
            return try await library.makeCopy(PhonePhoto(map["photo"] as! [String: Any]), LiveVideo(rawValue: map["liveVideo"] as! String)!)?.map
        case "add":
            return try await library.add((map["photos"] as! [[String: Any]]).map(PhonePhoto.init),
                                         (map["copies"] as! [String: [String: Any]]).mapValues(PhotoCopy.init))
        case "lastAdded": return try await library.lastAdded()
        case "discardCopies":
            try library.discardCopies()
            return nil
        case "existing": return try library.existing(arguments as! [String])
        case "delete": return try await library.delete(arguments as! [String])
        case "freeBytes": return try library.freeBytes()
        case "appFolder":
            let folder = URL.applicationSupportDirectory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder.path
        case "openSettings":
            await MainActor.run { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            return nil
        #if DEBUG
        case "testQr": return ProcessInfo.processInfo.environment["OPTIMG_TEST_QR"]
        #endif
        default: return FlutterMethodNotImplemented
        }
    }

    static func flutterError(_ error: Error) -> FlutterError {
        if error is PhotoUnavailable { return FlutterError(code: "PhotoUnavailable", message: nil, details: nil) }
        let error = error as NSError
        return FlutterError(code: "\(error.domain) \(error.code)", message: error.localizedDescription, details: nil)
    }
}

private extension PhonePhoto {
    init(_ map: [String: Any]) {
        self.init(id: map["id"] as! String, modifiedAt: map["modifiedAt"] as! Int, takenAt: map["takenAt"] as! Int,
                  isVideo: map["isVideo"] as! Bool, burstId: map["burstId"] as? String)
    }

    var map: [String: Any?] { ["id": id, "modifiedAt": modifiedAt, "takenAt": takenAt, "isVideo": isVideo, "burstId": burstId] }
}

private extension PhotoCopy {
    init(_ map: [String: Any]) {
        self.init(photoId: map["photoId"] as! String, path: map["path"] as! String, sha256: map["sha256"] as! String,
                  videoPath: map["videoPath"] as? String, videoSha256: map["videoSha256"] as? String,
                  photoModifiedAt: map["photoModifiedAt"] as! Int)
    }

    var map: [String: Any?] {
        ["photoId": photoId, "path": path, "sha256": sha256, "videoPath": videoPath, "videoSha256": videoSha256,
         "photoModifiedAt": photoModifiedAt]
    }
}
