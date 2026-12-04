import CryptoKit
import Photos
import UIKit
import ImageIO
import SQLite3

enum PhotoSearchSource: String, CaseIterable, Identifiable {
    case added, library
    var id: Self { self }
    var title: String { self == .added ? "已添加" : "系统相册" }
}

struct AlbumPhoto: Identifiable, Sendable {
    let id: String
    let capture: PhotoCaptureMetadata
    let modifiedAt: Date?
    let pixelWidth: Int
    let pixelHeight: Int
}

struct AlbumSearchCandidate: Sendable {
    let asset: PHAsset
    let photo: AlbumPhoto
}

struct AlbumPhotoMatch: Identifiable, Sendable {
    let photo: AlbumPhoto
    let score: Float
    var id: String { photo.id }
}

struct AlbumIndexProgress: Equatable, Sendable {
    let total: Int
    var indexed: Int
    var unavailable = 0
    var attempted: Int { indexed + unavailable }
    var pending: Int { max(0, total - attempted) }
}

final class PhotoAlbumChangeObserver: NSObject, PHPhotoLibraryChangeObserver, Sendable {
    private let handle: @MainActor @Sendable () -> Void

    init(handle: @escaping @MainActor @Sendable () -> Void) {
        self.handle = handle
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in handle() }
    }
}

/// Limited access is managed explicitly in the search tab. This avoids a
/// system reminder appearing on the video tab when auto-indexing starts.
extension PhotoAlbumSearch {
    @MainActor
    static func manageAccess() {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited,
           let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
           let root = scene.keyWindow?.rootViewController {
            var presenter = root
            while let top = presenter.presentedViewController { presenter = top }
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
        } else if let settings = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settings)
        }
    }
}

enum PhotoAlbumSearch {
    static let visibleResultLimit = 80
    static let indexingPixels = 256
    static let firstSearchBatch = 12

    static func available(_ status: PHAuthorizationStatus) -> Bool { status == .authorized || status == .limited }

    static func capture(_ asset: PHAsset, with original: PhotoCaptureMetadata = .init()) -> PhotoCaptureMetadata {
        let coordinate = asset.location?.coordinate
        return PhotoCaptureMetadata(capturedAt: asset.creationDate ?? original.capturedAt,
                                    latitude: coordinate?.latitude ?? original.latitude,
                                    longitude: coordinate?.longitude ?? original.longitude,
                                    placeNames: original.placeNames)
    }

    static func candidates(plan: PhotoSearchPlan) -> [AlbumSearchCandidate] {
        guard available(PHPhotoLibrary.authorizationStatus(for: .readWrite)), !plan.invalidDate else { return [] }
        let options = PHFetchOptions()
        if let window = plan.window {
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@",
                                            window.start as NSDate, window.end as NSDate)
        }
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let photos = PHAsset.fetchAssets(with: .image, options: options)
        var results: [AlbumSearchCandidate] = []
        photos.enumerateObjects { asset, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            let metadata = capture(asset)
            if plan.matches(metadata) {
                results.append(AlbumSearchCandidate(asset: asset,
                    photo: AlbumPhoto(id: asset.localIdentifier, capture: metadata, modifiedAt: asset.modificationDate,
                                      pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight)))
            }
        }
        return results
    }

    static func localImage(_ identifier: String, pixels: Int) async -> UIImage? {
        guard available(PHPhotoLibrary.authorizationStatus(for: .readWrite)),
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else { return nil }
        return await localImage(asset, pixels: pixels, exact: true)
    }

    static func localImage(_ asset: PHAsset, pixels: Int, exact: Bool) async -> UIImage? {
        guard !Task.isCancelled, available(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else { return nil }
        let manager = PHImageManager.default()
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        // PhotoKit may return a nil/degraded result for local assets in fast
        // delivery mode. Request the final thumbnail, not the original file.
        options.deliveryMode = .highQualityFormat
        options.resizeMode = exact ? .exact : .fast
        let size = CGSize(width: pixels, height: pixels)
        let stream = AsyncStream<UIImage?> { continuation in
            let request = manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFit, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                continuation.yield(image)
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in manager.cancelImageRequest(request) }
        }
        for await image in stream { return image }
        return nil
    }

    static func orientation(_ image: UIImage) -> CGImagePropertyOrientation {
        switch image.imageOrientation {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}

/// Reuse a single compact database, indexed by the Photos local identifier.
/// The index contains vectors and revision markers, never image data.
actor AlbumEmbeddingCache {
    struct Entry: Codable {
        let model: String
        let modifiedAt: Date
        let width: Int
        let height: Int
        let values: [Float]
    }

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeviceAI-AlbumEmbeddings", isDirectory: true)
    }

    private let folder: URL
    private var connection: OpaquePointer?

    init(folder: URL = AlbumEmbeddingCache.directory) { self.folder = folder }
    deinit { sqlite3_close(connection) }

    func get(_ photo: AlbumPhoto) -> [Float]? {
        guard let db = database(), let lookup = statement(db, Self.select) else { return nil }
        defer { sqlite3_finalize(lookup) }
        return lookupVector(photo, using: lookup) ?? migrate(photo)
    }

    func scan(_ photos: [AlbumSearchCandidate], against vector: [Float]?) throws -> AlbumRanking {
        guard let db = database(), let lookup = statement(db, Self.select) else {
            throw DeviceAIError.message("无法打开系统相册索引，请稍后重试。")
        }
        defer { sqlite3_finalize(lookup) }
        var result = AlbumRanking(progress: .init(total: photos.count, indexed: 0))
        for candidate in photos {
            try Task.checkCancellation()
            let photo = candidate.photo
            if let values = lookupVector(photo, using: lookup) ?? migrate(photo) {
                result.progress.indexed += 1
                if let vector { result.add(photo, score: ImageSearchEngine.similarity(values, vector)) }
            } else {
                result.candidates.append(candidate)
            }
        }
        result.trimMatches()
        return result
    }

    @discardableResult
    func save(_ values: [Float], for photo: AlbumPhoto) -> Bool {
        guard Self.valid(values), let db = database(),
              let insert = statement(db, """
                INSERT OR REPLACE INTO embeddings (id, revision, modified, width, height, vector)
                VALUES (?, ?, ?, ?, ?, ?)
                """) else { return false }
        defer { sqlite3_finalize(insert) }
        bind(photo.id, at: 1, to: insert)
        bind(ImageSearchEngine.indexVersion, at: 2, to: insert)
        let modified = photo.modifiedAt?.timeIntervalSinceReferenceDate ?? Self.unknownModification
        sqlite3_bind_double(insert, 3, modified)
        sqlite3_bind_int64(insert, 4, Int64(photo.pixelWidth))
        sqlite3_bind_int64(insert, 5, Int64(photo.pixelHeight))
        _ = values.withUnsafeBytes {
            sqlite3_bind_blob(insert, 6, $0.baseAddress, Int32($0.count), Self.transient)
        }
        return sqlite3_step(insert) == SQLITE_DONE
    }

    private func migrate(_ photo: AlbumPhoto) -> [Float]? {
        // Preserve compatible vectors from build 9. The usual lookup stays in
        // SQLite once migrated; do not decode or rewrite the entire index.
        guard hasLegacyEntries else { return nil }
        let url = legacyURL(photo.id)
        guard let bytes = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(Entry.self, from: bytes),
              entry.model == ImageSearchEngine.indexVersion, entry.modifiedAt == photo.modifiedAt,
              entry.width == photo.pixelWidth, entry.height == photo.pixelHeight,
              Self.valid(entry.values) else { return nil }
        if save(entry.values, for: photo) { try? FileManager.default.removeItem(at: url) }
        return entry.values
    }

    private static let unknownModification = -Double.greatestFiniteMagnitude
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let select = "SELECT vector FROM embeddings WHERE id = ? AND revision = ? AND modified = ? AND width = ? AND height = ?"
    private lazy var hasLegacyEntries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
        .contains(where: { $0.hasSuffix(".json") }) ?? false

    private static func valid(_ values: [Float]) -> Bool {
        values.count == ImageSearchEngine.embeddingDimension && values.allSatisfy(\.isFinite)
    }

    private func lookupVector(_ photo: AlbumPhoto, using lookup: OpaquePointer) -> [Float]? {
        defer { sqlite3_reset(lookup); sqlite3_clear_bindings(lookup) }
        bind(photo.id, at: 1, to: lookup)
        bind(ImageSearchEngine.indexVersion, at: 2, to: lookup)
        sqlite3_bind_double(lookup, 3, photo.modifiedAt?.timeIntervalSinceReferenceDate ?? Self.unknownModification)
        sqlite3_bind_int64(lookup, 4, Int64(photo.pixelWidth))
        sqlite3_bind_int64(lookup, 5, Int64(photo.pixelHeight))
        let size = ImageSearchEngine.embeddingDimension * MemoryLayout<Float>.stride
        guard sqlite3_step(lookup) == SQLITE_ROW, sqlite3_column_bytes(lookup, 0) == size,
              let bytes = sqlite3_column_blob(lookup, 0) else { return nil }
        var values = [Float](repeating: 0, count: ImageSearchEngine.embeddingDimension)
        values.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(start: bytes, count: size)) }
        return Self.valid(values) ? values : nil
    }

    private func database() -> OpaquePointer? {
        if let connection { return connection }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
            ])
        } catch { return nil }
        var db: OpaquePointer?
        let url = folder.appendingPathComponent("embeddings-v1.sqlite")
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else { sqlite3_close(db); return nil }
        sqlite3_busy_timeout(db, 1500)
        let status = sqlite3_exec(db, """
            PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS embeddings (
                id TEXT PRIMARY KEY, revision TEXT NOT NULL, modified REAL NOT NULL,
                width INTEGER NOT NULL, height INTEGER NOT NULL, vector BLOB NOT NULL);
            """, nil, nil, nil)
        guard status == SQLITE_OK else { sqlite3_close(db); return nil }
        connection = db
        return db
    }

    private func statement(_ db: OpaquePointer, _ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }

    private func bind(_ string: String, at index: Int32, to statement: OpaquePointer) {
        sqlite3_bind_text(statement, index, string, -1, Self.transient)
    }

    private func legacyURL(_ identifier: String) -> URL {
        let key = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(key).appendingPathExtension("json")
    }
}

struct AlbumRanking: Sendable {
    var matches: [AlbumPhotoMatch] = []
    var candidates: [AlbumSearchCandidate] = []
    var progress: AlbumIndexProgress

    mutating func add(_ photo: AlbumPhoto, score: Float) {
        matches.append(AlbumPhotoMatch(photo: photo, score: score))
    }

    mutating func trimMatches() {
        matches = Array(matches.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            let leftDate = $0.photo.capture.capturedAt ?? .distantPast
            let rightDate = $1.photo.capture.capturedAt ?? .distantPast
            return leftDate == rightDate ? $0.id < $1.id : leftDate > rightDate
        }.prefix(PhotoAlbumSearch.visibleResultLimit))
    }
}

struct AlbumSearchRefinement: Sendable {
    let ranked: AlbumRanking
    let vector: [Float]
}

actor AlbumPhotoIndex {
    private let cache: AlbumEmbeddingCache
    private let engine: ImageSearchEngine

    init(cache: AlbumEmbeddingCache = AlbumEmbeddingCache(), engine: ImageSearchEngine = ImageSearchEngine()) {
        self.cache = cache
        self.engine = engine
    }

    func ranked(_ candidates: [AlbumSearchCandidate], against vector: [Float]) async throws -> AlbumRanking {
        try await cache.scan(candidates, against: vector)
    }

    /// Index missing photos progressively. Each successful vector is stored before
    /// the next asset, so a cancelled pass never discards completed work.
    func fill(_ candidates: [AlbumSearchCandidate], progress initial: AlbumIndexProgress,
              afterPersist: @Sendable () async throws -> Void = {},
              didIndex: @Sendable (AlbumIndexProgress, AlbumPhoto, [Float]?) async throws -> Void) async throws -> AlbumIndexProgress {
        var progress = initial
        for candidate in candidates {
            try Task.checkCancellation()
            guard PhotoAlbumSearch.available(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else {
                throw DeviceAIError.message("相册访问权限已更改。")
            }
            var values: [Float]?
            if let image = await PhotoAlbumSearch.localImage(candidate.asset, pixels: PhotoAlbumSearch.indexingPixels, exact: false),
               let cgImage = image.cgImage {
                try Task.checkCancellation()
                // A model-load error affects every asset. Fail the pass once,
                // while a single unreadable image only counts as unavailable.
                try await engine.prepareImage()
                do { values = try await engine.image(cgImage, orientation: PhotoAlbumSearch.orientation(image)) }
                catch is CancellationError { throw CancellationError() }
                catch { values = nil }
                try Task.checkCancellation()
                if let values, await !cache.save(values, for: candidate.photo) {
                    throw DeviceAIError.message("无法保存系统相册索引，请稍后重试。")
                }
            }
            if values != nil { progress.indexed += 1 } else { progress.unavailable += 1 }
            try Task.checkCancellation()
            try await didIndex(progress, candidate.photo, values)
            if values != nil { try await afterPersist() }
        }
        return progress
    }

    func pending(_ candidates: [AlbumSearchCandidate]) async throws -> AlbumRanking {
        try await cache.scan(candidates, against: nil)
    }

    func unloadImage() async { await engine.unloadImage() }
}

/// Publish the first match immediately, coalesce later updates, and always
/// publish the full ranked snapshot at the end of this pass.
actor AlbumSearchDelivery {
    private var ranked: AlbumRanking
    private let vector: [Float]
    private var lastUpdate = 0.0

    init(matches: [AlbumPhotoMatch], vector: [Float]) {
        ranked = AlbumRanking(matches: matches, progress: .init(total: 0, indexed: 0))
        self.vector = vector
        if !matches.isEmpty { lastUpdate = ProcessInfo.processInfo.systemUptime }
    }

    func snapshot() -> [AlbumPhotoMatch] {
        ranked.trimMatches()
        return ranked.matches
    }

    func receive(_ progress: AlbumIndexProgress, photo: AlbumPhoto, embedding: [Float]?,
                 publish: @Sendable ([AlbumPhotoMatch]) async throws -> Void) async throws {
        let wasEmpty = ranked.matches.isEmpty
        if let embedding {
            ranked.add(photo, score: ImageSearchEngine.similarity(embedding, vector))
        }
        let now = ProcessInfo.processInfo.systemUptime
        if (wasEmpty && embedding != nil) || progress.pending == 0 || now - lastUpdate >= 0.25 {
            ranked.trimMatches()
            lastUpdate = now
            try await publish(ranked.matches)
        }
    }
}
