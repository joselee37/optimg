import CryptoKit
import ImageIO
import Photos
import UniformTypeIdentifiers

struct PhotoUnavailable: Error {}

enum PhotoFileKind: String, CaseIterable {
    case photo, video, editedPhoto, editedVideo, alternatePhoto

    fileprivate var resourceTypes: [PHAssetResourceType] {
        switch self {
        case .photo: [.photo]
        case .video: [.video, .pairedVideo]
        case .editedPhoto: [.fullSizePhoto]
        case .editedVideo: [.fullSizeVideo, .fullSizePairedVideo]
        case .alternatePhoto: [.alternatePhoto]
        }
    }
}

enum LiveVideo: String, CaseIterable { case shrink, drop, keep }

struct PhonePhoto: Equatable {
    let id: String
    let modifiedAt: Int
    let takenAt: Int
    let isVideo: Bool
    let burstId: String?
}

struct PhotoFile: Equatable {
    let kind: PhotoFileKind
    let name: String
}

struct ExportedFile {
    let path: String
    let sha256: String
    let size: Int
}

struct PhotoCopy: Equatable {
    let photoId: String
    let path: String
    let sha256: String
    let videoPath: String?
    let videoSha256: String?
    let photoModifiedAt: Int
}

extension Date {
    var microseconds: Int { Int((timeIntervalSince1970 * 1_000_000).rounded()) }
}

private extension PHAsset {
    var modifiedAt: Int { (modificationDate ?? creationDate ?? .distantPast).microseconds }
}

private extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

final class PhotoLibrary: Sendable {
    private let copies: URL
    private let record: URL
    private let earlier: URL
    private let temporary: URL
    private let recordLock = NSLock()
    private let screen: (long: Int, short: Int)
    private let lastAddedLimit: Duration
    private let canTurnLiveOff: Bool
    private let access: @Sendable () -> PHAuthorizationStatus

    init(copies: URL = .applicationSupportDirectory.appending(path: "copies"),
         record: URL = .applicationSupportDirectory.appending(path: "last-added.json"),
         temporary: URL = .temporaryDirectory.appending(path: "photos"),
         screen: (long: Int, short: Int), lastAddedLimit: Duration = .seconds(60),
         canTurnLiveOff: Bool = PhotoLibrary.canTurnLiveOff,
         access: @escaping @Sendable () -> PHAuthorizationStatus = { PHPhotoLibrary.authorizationStatus(for: .readWrite) }) {
        self.copies = copies
        self.record = record
        earlier = temporary
        self.temporary = temporary.appending(path: Self.run)
        self.screen = screen
        self.lastAddedLimit = lastAddedLimit
        self.canTurnLiveOff = canTurnLiveOff
        self.access = access
    }

    private static let run = UUID().uuidString

    private func removeFilesOfEarlierRuns() {
        for folder in (try? FileManager.default.contentsOfDirectory(at: earlier, includingPropertiesForKeys: nil)) ?? []
        where folder.lastPathComponent != Self.run {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func requestFullAccess() async -> Bool { await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized }

    func list() throws -> [PhonePhoto] {
        guard let recents = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil).firstObject
        else { throw PHPhotosError(.internalError) }
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = .typeUserLibrary
        var photos: [PhonePhoto] = [], seen: Set<String> = []
        PHAsset.fetchAssets(in: recents, options: options).enumerateObjects { asset, _, _ in
            for asset in asset.burstIdentifier.map({ self.burst($0) }) ?? [asset] where seen.insert(asset.localIdentifier).inserted {
                photos.append(PhonePhoto(id: asset.localIdentifier, modifiedAt: asset.modifiedAt,
                                         takenAt: asset.creationDate?.microseconds ?? asset.modifiedAt, isVideo: asset.mediaType == .video, burstId: asset.burstIdentifier))
            }
        }
        return photos
    }

    private func burst(_ identifier: String, includeHidden: Bool = false) -> [PHAsset] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = includeHidden
        options.includeAssetSourceTypes = .typeUserLibrary
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        return all(PHAsset.fetchAssets(withBurstIdentifier: identifier, options: options))
    }

    private func assets(_ ids: [String]) -> [PHAsset] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        return all(PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options))
    }

    private func asset(_ id: String) throws -> PHAsset {
        guard let asset = assets([id]).first else { throw PhotoUnavailable() }
        return asset
    }

    func existing(_ ids: [String]) throws -> [String] {
        try requireFullAccess()
        return assets(ids).map(\.localIdentifier)
    }

    private func requireFullAccess() throws {
        guard access() == .authorized else { throw PHPhotosError(.accessUserDenied) }
    }

    func files(_ id: String) throws -> [PhotoFile] {
        let resources = PHAssetResource.assetResources(for: try asset(id))
        return PhotoFileKind.allCases.compactMap { kind in
            resources.first(kind.resourceTypes).map { PhotoFile(kind: kind, name: $0.originalFilename) }
        }
    }

    func export(_ id: String, _ kind: PhotoFileKind) async throws -> ExportedFile {
        guard let resource = PHAssetResource.assetResources(for: try asset(id)).first(kind.resourceTypes) else { throw PhotoUnavailable() }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        return try await write(resource, to: temporary.appending(path: UUID().uuidString))
    }

    @discardableResult
    private func write(_ resource: PHAssetResource, to url: URL) async throws -> ExportedFile {
        try Data().write(to: url)
        do {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            return try await withCheckedThrowingContinuation { done in
                var hash = SHA256(), size = 0, failure: Error?
                PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                    guard failure == nil else { return }
                    do { try file.write(contentsOf: data) } catch { failure = error }
                    hash.update(data: data)
                    size += data.count
                } completionHandler: { error in
                    if let failure {
                        done.resume(throwing: failure)
                    } else if error != nil {
                        done.resume(throwing: PhotoUnavailable())
                    } else {
                        done.resume(returning: ExportedFile(path: url.path, sha256: hash.finalize().hex, size: size))
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    static var canTurnLiveOff: Bool { if #available(iOS 27, *) { true } else { false } }

    static func wouldPlayAgain(hasVideo: Bool, isLive: Bool, canTurnLiveOff: Bool) -> Bool { hasVideo && !isLive && !canTurnLiveOff }

    private func wouldPlayAgain(_ asset: PHAsset, _ resources: [PHAssetResource]) -> Bool {
        Self.wouldPlayAgain(hasVideo: resources.first([.pairedVideo, .fullSizePairedVideo]) != nil,
                            isLive: asset.mediaSubtypes.contains(.photoLive), canTurnLiveOff: canTurnLiveOff)
    }

    private func folder(_ photo: PhonePhoto, _ liveVideo: LiveVideo) -> URL {
        copies.appending(path: SHA256.hash(data: Data("\(photo.id)|\(photo.modifiedAt)|\(liveVideo)".utf8)).hex)
    }

    func makeCopy(_ photo: PhonePhoto, _ liveVideo: LiveVideo) async throws -> PhotoCopy? {
        let asset = try asset(photo.id)
        guard asset.modifiedAt == photo.modifiedAt else { throw PhotoUnavailable() }
        guard asset.mediaType == .image, asset.playbackStyle != .videoLooping else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        let pairedVideo = resources.first([.fullSizePairedVideo, .pairedVideo])
        let liveVideo = wouldPlayAgain(asset, resources) ? .drop : liveVideo
        let folder = folder(photo, liveVideo)
        if let copy = try? read(folder, photo), (copy.videoPath != nil) == (pairedVideo != nil && liveVideo != .drop) { return copy }
        try discard(folder)

        let work = temporary.appending(path: UUID().uuidString), made = work.appending(path: "copy")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)

        guard let resource = resources.first([.fullSizePhoto]) ?? (asset.hasAdjustments ? nil : resources.first([.photo]))
        else { throw PhotoUnavailable() }
        let source = work.appending(path: "photo"), sourceVideo = work.appending(path: "video.mov")
        let old = try await write(resource, to: source).size
        var oldVideo = 0, video: URL?, liveNumber = LiveNumber.keep
        if let pairedVideo {
            oldVideo = try await write(pairedVideo, to: sourceVideo).size
            if liveVideo == .drop {
                liveNumber = .remove
            } else {
                guard let number = try await contentIdentifier(of: AVURLAsset(url: sourceVideo)) else { return nil }
                liveNumber = .set(number)
                let target = made.appending(path: "video.MOV")
                let isShrunk = liveVideo == .shrink ? try await shrinkLiveVideo(source: sourceVideo, to: target) : false
                if !isShrunk {
                    try FileManager.default.moveItem(at: sourceVideo, to: target)
                }
                video = target
            }
        }
        let output = work.appending(path: "result")
        let limit = ShrinkLimit(long: screen.long, short: screen.short, isPanorama: asset.mediaSubtypes.contains(.photoPanorama))
        guard try writeSmaller(source: source, to: output, limit: limit, liveNumber: liveNumber) else { return nil }
        let new = try fileSize(output), newVideo = try video.map(fileSize) ?? 0
        guard isWorthReplacing(new, old) || isWorthReplacing(new + newVideo, old + oldVideo) else { return nil }

        let type = CGImageSourceCreateWithURL(output as CFURL, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        try FileManager.default.moveItem(at: output, to: made.appending(path: "photo.\((type?.preferredFilenameExtension ?? "heic").uppercased())"))
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: made, to: folder)
        return try read(folder, photo)
    }

    private func read(_ folder: URL, _ photo: PhonePhoto) throws -> PhotoCopy? {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard let copy = files.first(where: { $0.lastPathComponent.hasPrefix("photo.") }) else { return nil }
        let video = files.first { $0.lastPathComponent.hasPrefix("video.") }
        return PhotoCopy(photoId: photo.id, path: copy.path, sha256: try sha256(copy), videoPath: video?.path,
                         videoSha256: try video.map(sha256), photoModifiedAt: photo.modifiedAt)
    }

    private func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try file.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            hash.update(data: data)
            return true
        }) {}
        return hash.finalize().hex
    }

    func discardCopies() throws { try discard(copies) }

    private func discard(_ folder: URL) throws {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let moved = temporary.appending(path: UUID().uuidString)
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.removeItem(at: moved)
    }

    private func removeIfPresent(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func lastAdded() async throws -> [String: String] {
        try requireFullAccess()
        let added = try await settledRecord()
        removeFilesOfEarlierRuns()
        return added
    }

    private func settledRecord() async throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: record.path) else { return [:] }
        let data = try Data(contentsOf: record), saved = try JSONDecoder().decode([String: String].self, from: data)
        let clock = ContinuousClock(), end = clock.now + lastAddedLimit
        while true {
            let present = Set(try existing(Array(saved.values)))
            if !present.isEmpty { return saved.filter { present.contains($0.value) } }
            guard clock.now < end else { break }
            try await clock.sleep(until: min(clock.now + .seconds(1), end))
        }
        try recordLock.withLock { if (try? Data(contentsOf: record)) == data { try removeIfPresent(record) } }
        return [:]
    }

    private struct NewItem {
        let photo: PhonePhoto
        let files: [(type: PHAssetResourceType, url: URL, name: String)]
    }

    func add(_ photos: [PhonePhoto], _ copies: [String: PhotoCopy]) async throws -> [String: String] {
        try removeIfPresent(record)
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        let work = temporary.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        var items: [NewItem] = []
        let before = unmodified(photos)
        for photo in photos {
            guard let asset = before[photo.id] else { continue }
            if let copy = copies[photo.id] {
                guard copy.photoId == photo.id, copy.photoModifiedAt == photo.modifiedAt else { continue }
                items.append(NewItem(photo: photo, files: try cloned(copy, of: asset, in: work)))
            } else if let files = try await exported(asset, in: work) {
                items.append(NewItem(photo: photo, files: files))
            }
        }
        let now = unmodified(photos)
        let ready = items.compactMap { item in now[item.photo.id].map { (item, $0) } }
        let places = places(ready.map(\.1))
        var added: [String: String] = [:]
        if !ready.isEmpty {
            var unsaved: Error?
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let requests = ready.map { _ in PHAssetCreationRequest.forAsset() }
                    let placeholders = requests.map { $0.placeholderForCreatedAsset! }
                    for (index, item) in ready.enumerated() { added[item.0.photo.id] = placeholders[index].localIdentifier }
                    do { try self.save(added) } catch { return unsaved = error }
                    for (index, (item, asset)) in ready.enumerated() { self.fill(requests[index], with: item.files, like: asset) }
                    for place in places {
                        let new = place.items.map { placeholders[$0] } as NSArray
                        if place.album.canPerform(.rearrangeContent), let request = PHAssetCollectionChangeRequest(for: place.album, assets: place.members) {
                            request.insertAssets(new, at: place.indexes)
                        } else {
                            PHAssetCollectionChangeRequest(for: place.album)?.addAssets(new)
                        }
                    }
                }
            } catch {
                try? removeIfPresent(record)
                throw unsaved ?? error
            }
            if let unsaved { throw unsaved }
        }
        for photo in photos {
            for choice in LiveVideo.allCases { try? discard(folder(photo, choice)) }
        }
        return added
    }

    private func save(_ added: [String: String]) throws {
        let data = try JSONEncoder().encode(added)
        try recordLock.withLock { try data.write(to: record, options: .atomic) }
    }

    private func unmodified(_ photos: [PhonePhoto]) -> [String: PHAsset] {
        let times = Dictionary(photos.map { ($0.id, $0.modifiedAt) }, uniquingKeysWith: { $1 })
        let current = assets(photos.map(\.id)).filter { times[$0.localIdentifier] == $0.modifiedAt }
        return Dictionary(uniqueKeysWithValues: current.map { ($0.localIdentifier, $0) })
    }

    private func cloned(_ copy: PhotoCopy, of asset: PHAsset, in work: URL) throws -> [(PHAssetResourceType, URL, String)] {
        let name = PHAssetResource.assetResources(for: asset).first([.photo])?.originalFilename ?? "IMG"
        return try [(PHAssetResourceType.photo, copy.path), (.pairedVideo, copy.videoPath)].compactMap { type, path in
            guard let path else { return nil }
            let source = URL(filePath: path), clone = work.appending(path: "\(UUID().uuidString).\(source.pathExtension)")
            try FileManager.default.copyItem(at: source, to: clone)
            return (type, clone, (name as NSString).deletingPathExtension + "." + source.pathExtension)
        }
    }

    private func exported(_ asset: PHAsset, in work: URL) async throws -> [(PHAssetResourceType, URL, String)]? {
        guard asset.burstIdentifier == nil else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard !wouldPlayAgain(asset, resources) else { return nil }
        guard PHAssetCreationRequest.supportsAssetResourceTypes(resources.map { NSNumber(value: $0.type.rawValue) }) else { return nil }
        var files: [(PHAssetResourceType, URL, String)] = []
        for resource in resources {
            let name = resource.originalFilename
            let url = work.appending(path: "\(UUID().uuidString).\((name as NSString).pathExtension)")
            do { try await write(resource, to: url) } catch is PhotoUnavailable { return nil }
            files.append((resource.type, url, name))
        }
        return files
    }

    private func fill(_ request: PHAssetCreationRequest, with files: [(type: PHAssetResourceType, url: URL, name: String)], like asset: PHAsset) {
        for file in files {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = file.name
            options.shouldMoveFile = true
            request.addResource(with: file.type, fileURL: file.url, options: options)
        }
        request.creationDate = asset.creationDate
        request.location = asset.location
        request.isFavorite = asset.isFavorite
        if #available(iOS 27, *) {
            request.caption = asset.extendedMetadata.caption ?? ""
            asset.extendedMetadata.keywords.forEach(request.addKeyword)
            let types = files.map(\.type)
            if types.contains(.pairedVideo), !asset.mediaSubtypes.contains(.photoLive) { request.setLivePhotoVideoPlaybackEnabled(false) }
            if types.contains(.alternatePhoto) { request.originalResourceChoice = asset.originalResourceChoice }
        }
    }

    private func albums(of asset: PHAsset) -> [PHAssetCollection] {
        all(PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil))
            .filter { Self.takesCopies($0.assetCollectionSubtype, canAdd: $0.canPerform(.addContent)) }
    }

    private struct AlbumPlaces {
        let album: PHAssetCollection
        let members: PHFetchResult<PHAsset>
        let items: [Int]
        let indexes: IndexSet
    }

    private func places(_ originals: [PHAsset]) -> [AlbumPlaces] {
        var items: [PHAssetCollection: [Int]] = [:]
        for (item, original) in originals.enumerated() {
            for album in albums(of: original) { items[album, default: []].append(item) }
        }
        return items.map { album, items in
            let members = PHAsset.fetchAssets(in: album, options: nil)
            var positions: [String: Int] = [:]
            members.enumerateObjects { asset, position, _ in positions[asset.localIdentifier] = position }
            let ordered = items.map { (item: $0, after: positions[originals[$0].localIdentifier] ?? members.count - 1) }
                .sorted { ($0.after, $0.item) < ($1.after, $1.item) }
            return AlbumPlaces(album: album, members: members, items: ordered.map(\.item),
                               indexes: IndexSet(ordered.enumerated().map { $0.element.after + 1 + $0.offset }))
        }
    }

    static func takesCopies(_ subtype: PHAssetCollectionSubtype, canAdd: Bool) -> Bool { canAdd && subtype != .albumCloudShared }

    func deletionTargets(_ ids: [String]) -> [PHAsset] {
        let found = assets(ids), given = Set(found.map(\.localIdentifier))
        let incomplete = Set(found.compactMap(\.burstIdentifier)).filter { identifier in
            !burst(identifier, includeHidden: true).allSatisfy { given.contains($0.localIdentifier) }
        }
        return found.filter { asset in !(asset.burstIdentifier.map(incomplete.contains) ?? false) }
    }

    func delete(_ ids: [String]) async throws -> Bool {
        try requireFullAccess()
        let targets = deletionTargets(ids)
        guard !targets.isEmpty else { return true }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(targets as NSArray) }
            return true
        } catch where Self.isRefusal(error) {
            return false
        }
    }

    static func isRefusal(_ error: Error) -> Bool { (error as? PHPhotosError)?.code == .userCancelled }

    func freeBytes() throws -> Int {
        try URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
    }
}

private extension Array where Element == PHAssetResource {
    func first(_ types: [PHAssetResourceType]) -> PHAssetResource? {
        types.lazy.compactMap { type in first { $0.type == type } }.first
    }
}

private func all<T>(_ result: PHFetchResult<T>) -> [T] { result.objects(at: IndexSet(integersIn: 0..<result.count)) }
