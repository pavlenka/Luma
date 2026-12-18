import Foundation
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import Darwin

public enum SDPhotoState: String, Sendable, CaseIterable {
    case checking = "Comprobando", new = "Nueva", duplicate = "Ya en Luma", pending = "Pendiente", error = "Error", unchecked = "Sin comprobar"
}

public enum SDPhotoFormat: String, Sendable, CaseIterable {
    case all = "Todas", raw = "Solo RAW", nonRAW = "Sin RAW"

    public func includes(_ photo: SDPhoto) -> Bool {
        switch self {
        case .all: return true
        case .raw: return photo.isRAW
        case .nonRAW: return !photo.isRAW
        }
    }
}

public struct SDPhoto: Identifiable, Sendable {
    public var photo: PhotoEntry
    public var captureDay: String?
    public var digest: String?
    public var state: SDPhotoState = .checking
    public var detail = ""
    public var id: String { photo.id }
    public var isRAW: Bool {
        UTType(filenameExtension: photo.url.pathExtension.lowercased())?.conforms(to: .rawImage) == true
    }
    public init(photo: PhotoEntry, captureDay: String? = nil) { self.photo = photo; self.captureDay = captureDay }
}

public struct SDImportSession: Codable, Sendable, Identifiable {
    public var id = UUID().uuidString
    public var source: String
    public var destination: String
    public var started = Date()
    public var total: Int
    public var completed = 0
    public var skipped = 0
    public var failures: [String: String] = [:]
    public var state = "copying"
}

public enum SDImportError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

public enum SDFile {
    public static let supported = Set((CGImageSourceCopyTypeIdentifiers() as! [String]).flatMap {
        UTType($0)?.tags[.filenameExtension] ?? []
    }.map { $0.lowercased() })

    /// A live stamp includes ctime and inode, so replacing a file or restoring its
    /// mtime cannot silently reuse a previous content hash.
    public static func stamp(_ url: URL, includingMetadataChanges: Bool = true) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              url.resolvingSymlinksInPath().path == url.path else { throw SDImportError.message("El archivo ya no está disponible o es un enlace.") }
        guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw SDImportError.message("El original todavía no está disponible en este Mac.") }
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current,
           values.ubiquitousItemDownloadingStatus != .downloaded { throw SDImportError.message("El original está pendiente de iCloud.") }
        let content = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        return includingMetadataChanges ? content + ":\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)" : content
    }
    public static func hash(_ url: URL) throws -> String {
        try readHash(url, includingMetadataChanges: true)
    }

    /// A new iCloud copy can acquire provider metadata while it is read back.
    /// Its ctime is not stable. Verify all bytes against the source digest instead;
    /// identity, size and mtime must still stay stable throughout the read.
    public static func verifyCopy(_ url: URL, digest: String) throws {
        guard try readHash(url, includingMetadataChanges: false) == digest else {
            throw SDImportError.message("La copia no coincide con el original; no se ha publicado.")
        }
    }

    static func readHash(_ url: URL, includingMetadataChanges: Bool, afterOpening: () throws -> Void = {}) throws -> String {
        // File Provider metadata can report a downloaded item whose open still
        // tries to materialize it. The comparison must classify it as pending,
        // rather than implicitly download or occupy its worker indefinitely.
        let materialization = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if materialization >= 0 { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) }
        defer { if materialization >= 0 { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, materialization) } }
        let before = try stamp(url, includingMetadataChanges: includingMetadataChanges)
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try afterOpening()
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            let data = try handle.read(upToCount: 1_048_576) ?? Data()
            if data.isEmpty { break }
            hash.update(data: data)
        }
        guard before == (try stamp(url, includingMetadataChanges: includingMetadataChanges)) else { throw SDImportError.message("El archivo cambió durante la comprobación. Vuelve a intentarlo.") }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func cachedDigest(_ photo: PhotoEntry, catalog: Catalog) async throws -> String? {
        let stamp = try stamp(photo.url)
        let live = try photo.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey, .volumeUUIDStringKey])
        guard Int64(live.fileSize ?? -1) == photo.size,
              live.contentModificationDate?.timeIntervalSince1970 == photo.modified,
              try PhotoFileSafety.identity(for: photo.url, values: live) == photo.identity else {
            throw SDImportError.message("El archivo ha cambiado. Actualiza la tarjeta o biblioteca.")
        }
        return try await catalog.fingerprint(identity: photo.identity, stamp: stamp)
    }
    public static func digest(_ photo: PhotoEntry, catalog: Catalog) async throws -> String {
        if let cached = try await cachedDigest(photo, catalog: catalog) { return cached }
        let stamp = try stamp(photo.url)
        let digest = try hash(photo.url)
        guard stamp == (try self.stamp(photo.url)) else { throw SDImportError.message("El archivo ha cambiado.") }
        try await catalog.saveFingerprint(identity: photo.identity, stamp: stamp, digest: digest)
        return digest
    }

    public static func day(exif: String?, created: Date?) -> String? {
        if let exif {
            let prefix = String(exif.prefix(10)).replacingOccurrences(of: ":", with: "-")
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian); formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
            if prefix.count == 10, let date = formatter.date(from: prefix), formatter.string(from: date) == prefix { return prefix }
        }
        guard let created else { return nil }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian); formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: created)
    }
    public static func captureDay(_ url: URL, created: Date?) -> String? {
        let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        return day(exif: exif?[kCGImagePropertyExifDateTimeOriginal] as? String, created: created)
    }
    public static func enumerate(_ root: URL, policy: ExclusionPolicy, batch: @Sendable ([SDPhoto]) async -> Void) async throws -> [String] {
        var failures: [String] = []
        guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .fileResourceIdentifierKey, .volumeUUIDStringKey], options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
            failures.append("\(url.lastPathComponent): \(error.localizedDescription)"); return true
        }) else { throw CocoaError(.fileReadNoPermission) }
        var photos: [SDPhoto] = []
        while let candidate = iterator.nextObject() as? URL {
            try Task.checkCancellation()
            // DirectoryEnumerator can return /private/tmp while Foundation uses
            // /tmp for the same file. Match the catalog's canonical paths, after
            // checking the original entry so a symbolic link cannot become a photo.
            if (try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { iterator.skipDescendants(); continue }
            let url = candidate.resolvingSymlinksInPath()
            if policy.contains(url.path) { iterator.skipDescendants(); continue }
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .fileResourceIdentifierKey, .volumeUUIDStringKey]) }
            catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)"); continue }
            if values.isSymbolicLink == true || values.isPackage == true { iterator.skipDescendants(); continue }
            if values.isDirectory == true, policy.observeDirectory(url) { iterator.skipDescendants(); continue }
            guard values.isRegularFile == true, supported.contains(url.pathExtension.lowercased()) else { continue }
            let identity = try PhotoFileSafety.identity(for: url, values: values)
            let entry = PhotoEntry(id: "sd-" + identity, identity: identity, path: url.path, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0, arrival: 0, createdAt: values.creationDate?.timeIntervalSince1970)
            // EXIF is read only when preparing the copy, not on the discovery path.
            photos.append(SDPhoto(photo: entry))
            if photos.count >= 64 { await batch(photos); photos = []; await Task.yield() }
        }
        if !photos.isEmpty { await batch(photos) }
        return failures
    }
}

/// A File Provider open can be blocked by the kernel even when its metadata says
/// "local". Keep at most two such reads alive and release the comparison after
/// a deadline; a structured task group would wait forever for the blocked child.
public actor SDLibraryReader {
    public static let shared = SDLibraryReader()
    private let limit: Int
    private let timeout: UInt64
    private let operation: @Sendable (PhotoEntry, Catalog) async throws -> String
    private var active = 0
    private var waiters: [UUID: CheckedContinuation<String, Error>] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    public init(limit: Int = 2, timeoutNanoseconds: UInt64 = 2_000_000_000, operation: @escaping @Sendable (PhotoEntry, Catalog) async throws -> String = { try await SDFile.digest($0, catalog: $1) }) {
        self.limit = limit; timeout = timeoutNanoseconds; self.operation = operation
    }
    public func digest(_ photo: PhotoEntry, catalog: Catalog) async throws -> String {
        if let cached = try await SDFile.cachedDigest(photo, catalog: catalog) { return cached }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard active < limit else { continuation.resume(throwing: SDImportError.message("Hay originales cuya lectura sigue pendiente. Vuelve a comprobarlos más tarde.")); return }
                active += 1; waiters[id] = continuation
                let operation = operation
                tasks[id] = Task.detached(priority: .utility) {
                    let result: Result<String, Error>
                    do {
                        guard !catalog.exclusions.contains(photo.path) else { throw CancellationError() }
                        result = .success(try await operation(photo, catalog))
                    } catch { result = .failure(error) }
                    await self.finish(id, result: result)
                }
                Task {
                    try? await Task.sleep(nanoseconds: timeout)
                    self.expire(id, error: SDImportError.message("El original no ha respondido. Se mantiene pendiente de comprobar."))
                }
            }
        } onCancel: { Task { await self.expire(id, error: CancellationError()) } }
    }
    private func expire(_ id: UUID, error: Error) {
        waiters.removeValue(forKey: id)?.resume(throwing: error)
        tasks[id]?.cancel()
    }
    private func finish(_ id: UUID, result: Result<String, Error>) {
        active -= 1; tasks.removeValue(forKey: id)
        waiters.removeValue(forKey: id)?.resume(with: result)
    }
}

public enum SDComparison {
    public static func compare(_ photos: [SDPhoto], library: [PhotoEntry], source: String, catalog: Catalog, coverageComplete: Bool = true, update: @Sendable (SDPhoto) async -> Void) async throws {
        let candidates = Dictionary(grouping: library.filter { !PathScope.contains(source, $0.path) && !catalog.exclusions.contains($0.path) }, by: \.size)
        var seen = Set<String>()
        // Resolve each size bucket once, rather than walking 50,000 candidates
        // again for every photo in a burst from the same camera.
        var digestBuckets: [Int64: Set<String>] = [:]; var uncertainSizes = Set<Int64>()
        for original in photos {
            try Task.checkCancellation()
            if catalog.exclusions.contains(original.photo.path) { continue }
            var item = original
            do {
                let digest = try await SDFile.digest(item.photo, catalog: catalog); item.digest = digest
                if digestBuckets[item.photo.size] == nil {
                    var hashes = Set<String>()
                    for candidate in candidates[item.photo.size] ?? [] {
                        try Task.checkCancellation()
                        do { hashes.insert(try await SDLibraryReader.shared.digest(candidate, catalog: catalog)) }
                        catch is CancellationError { throw CancellationError() }
                        catch { uncertainSizes.insert(item.photo.size) }
                    }
                    digestBuckets[item.photo.size] = hashes
                }
                let uncertain = !coverageComplete || uncertainSizes.contains(item.photo.size)
                let libraryMatch = digestBuckets[item.photo.size]?.contains(digest) == true
                let match = seen.contains(digest) || libraryMatch
                if match {
                    item.state = .duplicate
                    item.detail = libraryMatch ? "Ya existe una copia idéntica en tu biblioteca." : "Otra foto idéntica de esta tarjeta."
                } else if uncertain {
                    item.state = .pending; item.detail = "Falta acceso o hay carpetas por comprobar. Puedes comprobarla más tarde o importarla expresamente."
                } else { item.state = .new; item.detail = "No hay una copia idéntica en tu biblioteca." }
                seen.insert(digest)
            } catch is CancellationError { throw CancellationError() }
            catch { item.state = .error; item.detail = error.localizedDescription }
            await update(item)
        }
    }
}

public enum SDImporter {
    public static func cleanStaging(destination: URL, catalog: Catalog) async throws {
        for (path, identity) in try await catalog.staging(destination: destination.path) {
            let url = URL(fileURLWithPath: path)
            guard PathScope.contains(destination.path, path), url.lastPathComponent.hasPrefix(".luma-import-"), url.resolvingSymlinksInPath().path == path else { continue }
            if let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey, .volumeUUIDStringKey, .isRegularFileKey]), values.isRegularFile == true,
               (try? PhotoFileSafety.identity(for: url, values: values)) == identity {
                try unlockTemporary(url)
                try FileManager.default.removeItem(at: url)
            }
            try await catalog.removeStaging(path)
        }
    }

    /// Camera protection is copied by COPYFILE_METADATA. It must not lock our
    /// staging file before dates, atomic publication and recovery are complete.
    /// Only our own temporary copy is touched; the card retains its protection.
    private static func unlockTemporary(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileWriteNoPermission) }
        let flags = info.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)
        if flags != info.st_flags, chflags(url.path, flags) != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    public static func validateDestination(_ destination: URL, source: URL, policy: ExclusionPolicy) throws {
        let path = destination.resolvingSymlinksInPath().path
        guard !PathScope.contains(source.resolvingSymlinksInPath().path, path) else { throw SDImportError.message("Elige una carpeta del Mac, fuera de la tarjeta de origen.") }
        let sourceVolume = try source.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let destinationVolume = try destination.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        if source.path.hasPrefix("/Volumes/"), sourceVolume != nil, sourceVolume == destinationVolume { throw SDImportError.message("El destino no puede estar en la tarjeta de origen.") }
        guard !policy.contains(path), !policy.inspectAncestors(of: path) else { throw SDImportError.message("La carpeta de destino está excluida de Luma. Elige otra o vuelve a incluirla.") }
        guard FileManager.default.isWritableFile(atPath: path) else { throw CocoaError(.fileWriteNoPermission) }
    }

    public static func run(_ photos: [SDPhoto], source: URL, destination: URL, catalog: Catalog, availableBytes: Int64? = nil, progress: @Sendable (SDImportSession) async -> Void) async throws -> SDImportSession {
        try validateDestination(destination, source: source, policy: catalog.exclusions)
        // A resumed batch may still contain the completed items. Do not require
        // their space a second time, but verify each recorded target before reuse.
        var required: Int64 = 0
        for item in photos {
            try Task.checkCancellation()
            let digest: String?
            if let known = item.digest { digest = known } else { digest = try? await SDFile.digest(item.photo, catalog: catalog) }
            var alreadySaved = false
            if let digest, let target = try await catalog.transferTarget(digest: digest, destination: destination.path), PathScope.contains(destination.path, target), !catalog.exclusions.contains(target) {
                alreadySaved = (try? SDFile.hash(URL(fileURLWithPath: target))) == digest
            }
            if !alreadySaved { required += item.photo.size }
        }
        let capacity = availableBytes ?? (try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage)
        if let capacity, required > capacity { throw SDImportError.message("No hay espacio suficiente para las fotos seleccionadas.") }
        // Coordinate recovery and writes across two accidentally opened app instances.
        let lockURL = destination.appendingPathComponent(".luma-import.lock")
        let lockFD = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw SDImportError.message("Ya hay una importación en esta carpeta. Espera a que termine.") }
        defer { flock(lockFD, LOCK_UN) }
        try await cleanStaging(destination: destination, catalog: catalog)
        var session = SDImportSession(source: source.path, destination: destination.path, total: photos.count)
        try await catalog.saveSDSession(session)
        do {
            for item in photos {
                try Task.checkCancellation()
                do {
                    try validateDestination(destination, source: source, policy: catalog.exclusions)
                    let digest = try await SDFile.digest(item.photo, catalog: catalog)
                    if let expected = item.digest, expected != digest { throw SDImportError.message("El original cambió desde la comparación.") }
                    if let previous = try await catalog.transferTarget(digest: digest, destination: destination.path),
                       PathScope.contains(destination.path, previous), !catalog.exclusions.contains(previous),
                       (try? SDFile.hash(URL(fileURLWithPath: previous))) == digest {
                        try await catalog.saveTransfer(digest: digest, destination: destination.path, target: previous, complete: true)
                        session.skipped += 1
                    } else {
                        try await copy(item, digest: digest, destination: destination, catalog: catalog)
                        session.completed += 1
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { session.failures[item.photo.path] = error.localizedDescription }
                try await catalog.saveSDSession(session); await progress(session)
            }
            session.state = session.failures.isEmpty ? "complete" : "partial"
        } catch is CancellationError { session.state = "cancelled" }
        catch { session.state = "interrupted"; try? await catalog.saveSDSession(session); throw error }
        try await catalog.saveSDSession(session); await progress(session)
        return session
    }

    private static func copy(_ item: SDPhoto, digest: String, destination: URL, catalog: Catalog) async throws {
        let source = item.photo.url
        let sourceStamp = try SDFile.stamp(source)
        let created = item.photo.createdAt.map { Date(timeIntervalSince1970: $0) }
        let day = SDFile.captureDay(source, created: created)
        let components = day?.split(separator: "-").map(String.init) ?? ["Sin fecha"]
        var folder = destination
        for part in components { folder.appendPathComponent(part, isDirectory: true) }
        guard !catalog.exclusions.contains(folder.path) else { throw SDImportError.message("La carpeta para esta fecha está excluida de Luma.") }
        // Reject an existing symlink in the destination tree before creating or writing.
        guard folder.resolvingSymlinksInPath().path == folder.path else { throw SDImportError.message("La carpeta de destino contiene un enlace simbólico.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".luma-import-\(UUID().uuidString)")
        defer { try? unlockTemporary(temporary); try? FileManager.default.removeItem(at: temporary) }
        let inputFD = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard inputFD >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        defer { try? input.close() }
        let outputFD = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard outputFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close() }
        let tempValues = try temporary.resourceValues(forKeys: [.fileResourceIdentifierKey, .volumeUUIDStringKey])
        try await catalog.saveStaging(path: temporary.path, destination: destination.path, identity: PhotoFileSafety.identity(for: temporary, values: tempValues))
        while true {
            try Task.checkCancellation()
            let data = try input.read(upToCount: 1_048_576) ?? Data()
            if data.isEmpty { break }
            try output.write(contentsOf: data)
        }
        try output.synchronize(); try output.close()
        // Preserve extended metadata, Finder dates and EXIF bytes without rewriting data.
        guard copyfile(source.path, temporary.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW_SRC)) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        try unlockTemporary(temporary)
        try Task.checkCancellation()
        guard sourceStamp == (try SDFile.stamp(source)) else { throw SDImportError.message("El original cambió durante la copia; no se ha publicado.") }
        try SDFile.verifyCopy(temporary, digest: digest)
        if let created { try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: temporary.path) }
        let name = source.deletingPathExtension().lastPathComponent, ext = source.pathExtension
        var suffix = 1
        while true {
            try Task.checkCancellation()
            guard !catalog.exclusions.contains(folder.path), folder.resolvingSymlinksInPath().path == folder.path else { throw SDImportError.message("El destino ha cambiado o está excluido.") }
            let filename = suffix == 1 ? source.lastPathComponent : name + " (\(suffix))." + ext
            let target = folder.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: target.path), (try? SDFile.hash(target)) == digest {
                try await catalog.saveTransfer(digest: digest, destination: destination.path, target: target.path, complete: true)
                try await catalog.removeStaging(temporary.path); return
            }
            try await catalog.saveTransfer(digest: digest, destination: destination.path, target: target.path, complete: false)
            // macOS atomic exclusive publication. A racing writer cannot be overwritten.
            let publicationError: Int32 = try catalog.exclusions.locked {
                guard !catalog.exclusions.contains(folder.path), folder.resolvingSymlinksInPath().path == folder.path else { throw SDImportError.message("El destino ha cambiado o está excluido.") }
                return renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
            if publicationError == 0 {
                try await catalog.saveTransfer(digest: digest, destination: destination.path, target: target.path, complete: true)
                try await catalog.removeStaging(temporary.path); return
            }
            guard publicationError == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(publicationError)) }
            suffix += 1
        }
    }
}
