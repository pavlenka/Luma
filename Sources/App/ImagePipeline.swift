import AppKit
import Darwin
import ImageIO
import CryptoKit
import UniformTypeIdentifiers

struct PreparedImage: @unchecked Sendable {
    let image: NSImage
    let cost: Int
}

enum CameraCaption {
    static func format(_ properties: [CFString: Any]) -> String {
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let make = (tiff[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (tiff[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let camera = model.isEmpty ? make : model
        var parts = camera.isEmpty ? [] : [camera]
        func number(_ key: CFString) -> Double? {
            guard let value = (exif[key] as? NSNumber)?.doubleValue, value.isFinite, value > 0 else { return nil }
            return value
        }
        if let seconds = number(kCGImagePropertyExifExposureTime) {
            if seconds < 1, (1 / seconds).isFinite, abs((1 / seconds).rounded() - 1 / seconds) < 0.01 * (1 / seconds) {
                parts.append(String(format: "1/%.0f s", 1 / seconds))
            } else { parts.append(String(format: "%.3g s", seconds)) }
        }
        if let aperture = number(kCGImagePropertyExifFNumber) { parts.append(String(format: "f/%.3g", aperture)) }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first, iso.doubleValue.isFinite, iso.doubleValue > 0 {
            parts.append("ISO \(iso.stringValue)")
        }
        if let focalLength = number(kCGImagePropertyExifFocalLength) {
            parts.append(String(format: "%.4g mm", focalLength))
        }
        let auxiliary = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let lens = [exif[kCGImagePropertyExifLensModel], auxiliary[kCGImagePropertyExifAuxLensModel]]
            .compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if let lens { parts.append(lens) }
        return parts.joined(separator: " · ")
    }
}

enum PhotoError: LocalizedError {
    case unreadable, cloudTimeout, unavailable, lowSpace, pending
    var errorDescription: String? {
        switch self {
        case .pending: return "La imagen sigue pendiente de lectura. Se reintentará cuando termine de guardarse; también puedes pulsar Volver a intentar."
        case .unreadable: return "No se ha podido leer la imagen. Si todavía se está copiando, vuelve a intentarlo al terminar."
        case .cloudTimeout: return "iCloud no ha terminado la descarga. Comprueba la conexión y vuelve a intentarlo."
        case .unavailable: return "El archivo no está disponible. Comprueba la carpeta y sus permisos."
        case .lowSpace: return "No hay suficiente espacio libre para preparar más imágenes de iCloud."
        }
    }
}

actor CloudFiles {
    static let shared = CloudFiles()
    private let pool = WorkPool<URL>(limit: 2)
    private var policy: ExclusionPolicy?
    func setPolicy(_ policy: ExclusionPolicy) { self.policy = policy }
    func localURL(_ url: URL, priority: Int) async throws -> URL {
        let policy = policy
        let epoch = policy?.revision ?? 0
        if policy?.inspectAncestors(of: url.path) == true { throw CancellationError() }
        try policy?.validate(url.path, revision: epoch)
        // Available local files must never queue behind an unrelated iCloud download.
        let ready = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if ready.isUbiquitousItem != true {
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw PhotoError.unavailable }
            return url
        }
        if ready.ubiquitousItemDownloadingStatus == .current { return url }
        return try await pool.value(key: "\(url.path)-exclusions-\(epoch)", priority: priority) {
            let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey, .fileSizeKey]
            let values = try url.resourceValues(forKeys: keys)
            guard values.isUbiquitousItem == true else {
                guard FileManager.default.isReadableFile(atPath: url.path) else { throw PhotoError.unavailable }
                return url
            }
            if values.ubiquitousItemDownloadingStatus == .current { return url }
            let capacity = try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            if let capacity, capacity < max(Int64(values.fileSize ?? 0) * 2, 256 * 1024 * 1024) { throw PhotoError.lowSpace }
            try policy?.validate(url.path, revision: epoch)
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            for _ in 0..<180 {
                try Task.checkCancellation()
                try policy?.validate(url.path, revision: epoch)
                var fresh = URL(fileURLWithPath: url.path)
                fresh.removeAllCachedResourceValues()
                let current = try fresh.resourceValues(forKeys: keys)
                if current.ubiquitousItemDownloadingStatus == .current { return fresh }
                if let error = current.ubiquitousItemDownloadingError { throw error }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            throw PhotoError.cloudTimeout
        }
    }
}

actor ImagePipeline {
    static let shared = ImagePipeline()
    private let cache = NSCache<NSString, NSImage>()
    private let pool = WorkPool<PreparedImage>(limit: 2)
    // Native-resolution inspection must not queue behind previews whose file
    // opens may be waiting in File Provider. Keep its memory-heavy work serial.
    private let originalPool = WorkPool<PreparedImage>(limit: 1)
    private let metadataPool = WorkPool<String>(limit: 1)
    private let directory: URL
    private let legacyDirectory: URL
    private var policy: ExclusionPolicy?
    private var writes = 0
    private var activeDecodes: [String: Int] = [:]
    private func beginDecode(_ path: String) { activeDecodes[path, default: 0] += 1 }
    private func endDecode(_ path: String) {
        if activeDecodes[path] == 1 { activeDecodes.removeValue(forKey: path) }
        else { activeDecodes[path, default: 1] -= 1 }
    }
    func waitForReads(in path: String) async {
        while activeDecodes.keys.contains(where: { PathScope.contains(path, $0) }) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private nonisolated func decodeTracked(source: URL, disk: URL?, pixels: Int, originalPath: String, policy: ExclusionPolicy?, epoch: UInt64) async throws -> PreparedImage {
        await beginDecode(originalPath)
        do {
            try Task.checkCancellation()
            let result = try Self.decode(source: source, disk: disk, pixels: pixels, originalPath: originalPath, policy: policy, epoch: epoch)
            await endDecode(originalPath); return result
        } catch { await endDecode(originalPath); throw error }
    }
    init() {
        let base = ProcessInfo.processInfo.environment["PHOTO_FOLDERS_DATA"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("es.pavlenka.FotosDeCarpetas")
        directory = base.appendingPathComponent("Miniaturas-v3", isDirectory: true)
        legacyDirectory = base.appendingPathComponent("Miniaturas-v2", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache.totalCostLimit = 256 * 1024 * 1024
        cache.countLimit = 1500
        let directory = directory
        Task.detached(priority: .background) { Self.trim(directory) }
    }
    func setPolicy(_ policy: ExclusionPolicy) async throws {
        self.policy = policy
        await CloudFiles.shared.setPolicy(policy)
        try purgeExcluded()
    }
    func purgeExcluded(photoIDs: Set<String> = []) throws {
        guard let policy, !policy.folders.isEmpty || !photoIDs.isEmpty else { return }
        cache.removeAllObjects()
        let manager = FileManager.default
        // Old hashes cannot identify all historical versions of a private image.
        if manager.fileExists(atPath: legacyDirectory.path) { try manager.removeItem(at: legacyDirectory) }
        for folder in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            if photoIDs.contains(folder.lastPathComponent) { try manager.removeItem(at: folder); continue }
            let metadata = folder.appendingPathComponent("path.txt")
            // Writers create metadata before pixels. Do not race an unrelated new directory.
            guard let path = try? String(contentsOf: metadata, encoding: .utf8) else { continue }
            if policy.contains(path) { try manager.removeItem(at: folder) }
        }
    }
    private func cacheURL(_ entry: PhotoEntry, pixels: Int, legacy: Bool = false) -> URL {
        let hash = SHA256.hash(data: Data("\(entry.version)-\(pixels)".utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = legacy ? legacyDirectory : directory.appendingPathComponent(entry.id, isDirectory: true)
        return folder.appendingPathComponent(hash + ".png")
    }
    func cameraCaption(for entry: PhotoEntry) async throws -> String {
        let policy = policy
        let epoch = policy?.revision ?? 0
        try policy?.validate(entry.path, revision: epoch)
        let url = try await CloudFiles.shared.localURL(entry.url, priority: 3)
        let caption = try await metadataPool.value(key: "\(entry.version)-metadata-\(epoch)", priority: 3) {
            await self.beginDecode(entry.path)
            do {
                let result = try await Self.readCameraCaption(url, policy: policy, epoch: epoch)
                await self.endDecode(entry.path)
                return result
            } catch {
                await self.endDecode(entry.path)
                throw error
            }
        }
        try Task.checkCancellation()
        try policy?.validate(entry.path, revision: epoch)
        return caption
    }
    private nonisolated static func readCameraCaption(_ url: URL, policy: ExclusionPolicy?, epoch: UInt64) async throws -> String {
        try Task.checkCancellation()
        try policy?.validate(url.path, revision: epoch)
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if previous >= 0 { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) }
        defer { if previous >= 0 { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous) } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return "" }
        try policy?.validate(url.path, revision: epoch)
        return CameraCaption.format(properties)
    }
    func prepare(_ entry: PhotoEntry) async throws {
        if policy?.contains(entry.path) == true { throw CancellationError() }
        if FileManager.default.fileExists(atPath: cacheURL(entry, pixels: 384).path) { return }
        if policy?.folders.isEmpty != false && FileManager.default.fileExists(atPath: cacheURL(entry, pixels: 384, legacy: true).path) { return }
        _ = try await image(for: entry, priority: 0)
    }
    func image(for entry: PhotoEntry, pixels: Int = 384, priority: Int = 2, allowOriginal: Bool = true) async throws -> NSImage {
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        var delay: UInt64 = 100_000_000
        while true {
            try Task.checkCancellation()
            do { return try await imageOnce(for: entry, pixels: pixels, priority: priority, allowOriginal: allowOriginal) }
            catch PhotoError.unreadable where entry.size == 0 || Date().timeIntervalSince1970 - entry.firstSeen < 120 || Date().timeIntervalSince1970 - entry.modified < 120 {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw PhotoError.pending }
                try await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 2_000_000_000)
            }
        }
    }
    private func imageOnce(for entry: PhotoEntry, pixels: Int, priority: Int, allowOriginal: Bool) async throws -> NSImage {
        let policy = policy
        let epoch = policy?.revision ?? 0
        try policy?.validate(entry.path, revision: epoch)
        let key = "\(entry.version)-\(pixels)"
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let disk = cacheURL(entry, pixels: pixels)
        let legacy = cacheURL(entry, pixels: pixels, legacy: true)
        // Cloud waits use a separate pool, so a slow download never occupies a decode worker.
        let source: URL
        if (pixels > 0 && pixels <= 384) && FileManager.default.fileExists(atPath: disk.path) { source = disk }
        else if (pixels > 0 && pixels <= 384) && policy?.folders.isEmpty != false && FileManager.default.fileExists(atPath: legacy.path) { source = legacy }
        else {
            guard allowOriginal else { throw PhotoError.pending }
            source = try await CloudFiles.shared.localURL(entry.url, priority: priority)
        }
        let result: PreparedImage
        let decodePool = pixels == 0 ? originalPool : pool
        do {
            result = try await decodePool.value(key: "\(key)-exclusions-\(epoch)", priority: priority) {
                try Task.checkCancellation()
                return try await self.decodeTracked(source: source, disk: (pixels > 0 && pixels <= 384) ? disk : nil, pixels: pixels, originalPath: entry.path, policy: policy, epoch: epoch)
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            guard source == disk || source == legacy else { throw error }
            // A damaged cache entry must not permanently hide a healthy original.
            try? FileManager.default.removeItem(at: source)
            guard allowOriginal else { throw PhotoError.pending }
            let original = try await CloudFiles.shared.localURL(entry.url, priority: priority)
            result = try await decodePool.value(key: "\(key)-exclusions-\(epoch)", priority: priority) {
                try await self.decodeTracked(source: original, disk: disk, pixels: pixels, originalPath: entry.path, policy: policy, epoch: epoch)
            }
        }
        try Task.checkCancellation()
        try policy?.validate(entry.path, revision: epoch)
        cache.setObject(result.image, forKey: key as NSString, cost: result.cost)
        if (pixels > 0 && pixels <= 384) {
            writes += 1
            if writes % 2000 == 0 { let directory = directory; Task.detached(priority: .background) { Self.trim(directory) } }
        }
        return result.image
    }
    nonisolated private static func decode(source: URL, disk: URL?, pixels: Int, originalPath: String, policy: ExclusionPolicy?, epoch: UInt64) throws -> PreparedImage {
        try policy?.validate(originalPath, revision: epoch)
        // Never let implicit File Provider materialization occupy a decode worker.
        // CloudFiles handles downloads explicitly before this synchronous read.
        let materializationPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if materializationPolicy >= 0 { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) }
        defer { if materializationPolicy >= 0 { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, materializationPolicy) } }
        return try autoreleasepool {
            // Preview reads are read-only and retryable. File coordination can block
            // indefinitely opening File Provider ancestors, occupying every decode worker.
            let url = source
            DetectionMetrics.mark("decode-start", path: source.path)
            defer { DetectionMetrics.mark("decode-end", path: source.path) }
            let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey]
            let before = try url.resourceValues(forKeys: keys)
            guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw PhotoError.unreadable }
            // Zero requests native resolution, with ImageIO's orientation transform.
            // Full-size results stay in the cost-limited RAM cache, never on disk.
            let requestedPixels: Int
            if pixels == 0 {
                guard let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                      width.intValue > 0, height.intValue > 0 else { throw PhotoError.unreadable }
                requestedPixels = max(width.intValue, height.intValue)
            } else { requestedPixels = pixels }
            guard let cg = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: requestedPixels,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary), CGImageSourceGetStatus(imageSource) == .statusComplete else { throw PhotoError.unreadable }
            try Task.checkCancellation()
            var fresh = URL(fileURLWithPath: source.path, isDirectory: false)
            fresh.removeAllCachedResourceValues()
            let after = try fresh.resourceValues(forKeys: keys)
            guard before.fileSize == after.fileSize, before.contentModificationDate == after.contentModificationDate,
                  (before.fileResourceIdentifier as? NSData) == (after.fileResourceIdentifier as? NSData) else { throw PhotoError.unreadable }
            if let disk, source != disk {
                let commit = {
                    try Task.checkCancellation()
                    try policy?.validate(originalPath, revision: epoch)
                    let folder = disk.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try originalPath.write(to: folder.appendingPathComponent("path.txt"), atomically: true, encoding: .utf8)
                    let temp = folder.appendingPathComponent(UUID().uuidString + ".tmp")
                    defer { try? FileManager.default.removeItem(at: temp) }
                    if let destination = CGImageDestinationCreateWithURL(temp as CFURL, UTType.png.identifier as CFString, 1, nil) {
                        CGImageDestinationAddImage(destination, cg, nil)
                        if CGImageDestinationFinalize(destination), !FileManager.default.fileExists(atPath: disk.path) {
                            try FileManager.default.moveItem(at: temp, to: disk)
                        }
                    }
                }
                if let policy { try policy.locked(commit) } else { try commit() }
            }
            if source == disk { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: source.path) }
            return PreparedImage(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), cost: cg.bytesPerRow * cg.height)
        }
    }
    nonisolated private static func trim(_ directory: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let iterator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        let urls = iterator.compactMap { $0 as? URL }.filter { $0.pathExtension == "png" }
        let entries = urls.compactMap { url -> (URL, Int64, Date)? in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        let limit: Int64 = 2 * 1024 * 1024 * 1024
        guard total > limit else { return }
        for entry in entries.sorted(by: { $0.2 < $1.2 }) {
            try? FileManager.default.removeItem(at: entry.0); total -= entry.1
            if total < limit * 9 / 10 { break }
        }
    }
}
