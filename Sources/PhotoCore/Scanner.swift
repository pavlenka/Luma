import Foundation
import UniformTypeIdentifiers
import ImageIO

public actor FolderScanner {
    private let catalog: Catalog
    private let supported: Set<String>
    private nonisolated let policy: ExclusionPolicy
    public init(catalog: Catalog, excludedPaths: [String] = []) {
        self.policy = catalog.exclusions
        self.policy.addSystemPaths(excludedPaths)
        self.catalog = catalog
        let types = CGImageSourceCopyTypeIdentifiers() as! [String]
        supported = Set(types.flatMap { UTType($0)?.tags[.filenameExtension] ?? [] }.map { $0.lowercased() })
    }
    public func scan(root: WatchedFolder, scope: String, progress: @Sendable (Int) async -> Void = { _ in }) async throws -> ScanReport {
        let generation = UUID().uuidString
        try await catalog.resolveExclusions()
        await catalog.beginScan(generation)
        do {
            let report = try await scanContents(root: root, scope: scope, generation: generation, progress: progress)
            await catalog.endScan(generation)
            try await catalog.synchronizeExclusions()
            return report
        } catch {
            await catalog.endScan(generation)
            throw error
        }
    }
    private func scanContents(root: WatchedFolder, scope: String, generation: String, progress: @Sendable (Int) async -> Void) async throws -> ScanReport {
        let scope = URL(fileURLWithPath: scope).resolvingSymlinksInPath().path
        var report = ScanReport()
        if policy.inspectAncestors(of: scope) || policy.observeDirectory(URL(fileURLWithPath: scope)) {
            report.completed = true; return report
        }
        let manager = FileManager.default
        // Never infer deletions from an unreachable or unreadable root.
        do { _ = try manager.contentsOfDirectory(atPath: root.path) }
        catch { report.failures[root.path] = error.localizedDescription; return report }
        let url = URL(fileURLWithPath: scope, isDirectory: true)
        do { _ = try manager.contentsOfDirectory(atPath: scope) }
        catch {
            let ns = error as NSError
            if scope != root.path && manager.isReadableFile(atPath: root.path) && ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) {
                try await catalog.finishScan(rootID: root.id, scope: scope, generation: generation, failedPrefixes: [])
                report.completed = true
            } else { report.failures[scope] = error.localizedDescription }
            return report
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileResourceIdentifierKey, .volumeUUIDStringKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard let enumerator = manager.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
            report.failures[url.resolvingSymlinksInPath().path] = error.localizedDescription
            return true
        }) else { report.failures[scope] = "No se puede leer esta carpeta."; return report }
        var batch: [PhotoEntry] = []
        var directories: [String] = [scope]
        let discovered = Date().timeIntervalSince1970
        var sliceStart = ProcessInfo.processInfo.systemUptime
        var visited = 0
        while let file = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            visited += 1
            if visited >= 128 || ProcessInfo.processInfo.systemUptime - sliceStart >= 0.025 {
                if !batch.isEmpty { try await catalog.ingest(batch, rootID: root.id, generation: generation); batch.removeAll(keepingCapacity: true) }
                if !directories.isEmpty { try await catalog.ingestDirectories(directories, rootID: root.id, generation: generation); directories.removeAll(keepingCapacity: true) }
                await progress(report.count)
                await Task.yield()
                visited = 0; sliceStart = ProcessInfo.processInfo.systemUptime
            }
            if policy.contains(file.resolvingSymlinksInPath().path) { enumerator.skipDescendants(); continue }
            do {
                let values = try file.resourceValues(forKeys: Set(keys))
                if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                if values.isPackage == true || file.pathExtension.lowercased() == "photoslibrary" { enumerator.skipDescendants(); continue }
                if values.isDirectory == true {
                    if policy.observeDirectory(file) { enumerator.skipDescendants(); continue }
                    directories.append(file.resolvingSymlinksInPath().path)
                    if directories.count >= 128 {
                        try await catalog.ingestDirectories(directories, rootID: root.id, generation: generation)
                        directories.removeAll(keepingCapacity: true)
                    }
                    continue
                }
                guard supported.contains(file.pathExtension.lowercased()) else { continue }
                let cloud = values.isUbiquitousItem == true
                guard values.isRegularFile == true || cloud else { continue }
                let identity = try PhotoFileSafety.identity(for: file, values: values, fallbackVolume: root.volumeID)
                let historical = values.addedToDirectoryDate ?? values.creationDate ?? Date(timeIntervalSince1970: discovered)
                batch.append(PhotoEntry(identity: identity, path: file.resolvingSymlinksInPath().path, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0, arrival: root.initialized ? discovered : historical.timeIntervalSince1970, firstSeen: discovered, createdAt: values.creationDate?.timeIntervalSince1970, cloud: cloud, local: !cloud || values.ubiquitousItemDownloadingStatus == .current))
                report.count += 1
                if batch.count >= 128 {
                    try await catalog.ingest(batch, rootID: root.id, generation: generation)
                    batch.removeAll(keepingCapacity: true)
                    await progress(report.count)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { report.failures[file.resolvingSymlinksInPath().path] = error.localizedDescription }
        }
        try Task.checkCancellation()
        if !batch.isEmpty { try await catalog.ingest(batch, rootID: root.id, generation: generation) }
        if !directories.isEmpty { try await catalog.ingestDirectories(directories, rootID: root.id, generation: generation) }
        // The volume or user authorization may disappear mid-enumeration.
        do {
            _ = try manager.contentsOfDirectory(atPath: root.path)
            if scope != root.path { _ = try manager.contentsOfDirectory(atPath: scope) }
            let volume = try root.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            if !root.volumeID.isEmpty && volume != root.volumeID {
                report.failures[root.path] = "Ha cambiado el volumen. Comprueba el acceso."
                return report
            }
        } catch { report.failures[scope] = error.localizedDescription; return report }
        try await catalog.finishScan(rootID: root.id, scope: scope == root.path ? "/" : scope, generation: generation, failedPrefixes: Array(report.failures.keys))
        report.completed = report.failures.isEmpty
        await progress(report.count)
        return report
    }
    nonisolated private func eligible(_ path: String, root: String) -> Bool {
        guard PathScope.contains(root, path), !policy.inspectAncestors(of: path), !policy.contains(path) else { return false }
        let relative = String(path.dropFirst(root.count))
        guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") || $0.hasSuffix(".photoslibrary") }) else { return false }
        let url = URL(fileURLWithPath: path)
        guard url.resolvingSymlinksInPath().path == path else { return false }
        var ancestor = url.deletingLastPathComponent()
        while ancestor.path != root && PathScope.contains(root, ancestor.path) {
            if (try? ancestor.resourceValues(forKeys: [.isPackageKey]).isPackage) == true { return false }
            ancestor.deleteLastPathComponent()
        }
        return true
    }
    /// File-level changes never enumerate siblings. Directories are reconciled by the scan worker.
    // Filesystem calls in a slow scan must not hold up urgent file events.
    // The catalog actor serializes writes and protects active scan generations.
    nonisolated public func reconcile(root: WatchedFolder, events: [FileEvent], progress: @Sendable () async -> Void = {}) async throws -> [String] {
        try await catalog.resolveExclusions()
        guard FileManager.default.isReadableFile(atPath: root.path) else { return [root.path] }
        var scopes: [String] = []
        var latest: [String: FileEvent] = [:]
        for event in events {
            if let old = latest[event.path] {
                var combined = event; combined.flags |= old.flags; latest[event.path] = combined
            } else { latest[event.path] = event }
        }
        var sliceStart = ProcessInfo.processInfo.systemUptime; var visited = 0
        for event in latest.values.sorted(by: { $0.id < $1.id }) {
            try Task.checkCancellation()
            visited += 1
            if visited >= 128 || ProcessInfo.processInfo.systemUptime - sliceStart >= 0.025 {
                await progress(); await Task.yield(); visited = 0; sliceStart = ProcessInfo.processInfo.systemUptime
            }
            if !event.directory && !event.recursive && !supported.contains(URL(fileURLWithPath: event.path).pathExtension.lowercased()) {
                if !(try await catalog.containsFile(path: event.path)) { continue }
            }
            guard eligible(event.path, root: root.path) else { continue }
            if event.directory && policy.observeDirectory(URL(fileURLWithPath: event.path)) { continue }
            if event.recursive { scopes.append(event.path); continue }
            if event.directory {
                // Ordinary directory write notifications accompany file events: no recursive scan.
                let known = try await catalog.hasDirectory(path: event.path, rootID: root.id)
                if event.structural || !known { scopes.append(event.path) }
                continue
            }
            let url = URL(fileURLWithPath: event.path)
            let isImage = supported.contains(url.pathExtension.lowercased())
            if !isImage { if !(try await catalog.containsFile(path: event.path)) { continue } }
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileResourceIdentifierKey, .volumeUUIDStringKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
            do {
                var fresh = URL(fileURLWithPath: event.path); fresh.removeAllCachedResourceValues()
                let values = try fresh.resourceValues(forKeys: keys)
                if values.isDirectory == true { scopes.append(event.path); continue }
                guard isImage, values.isSymbolicLink != true, values.isPackage != true, values.isRegularFile == true || values.isUbiquitousItem == true else {
                    try await catalog.removeFile(path: event.path, rootID: root.id); continue
                }
                let now = Date().timeIntervalSince1970
                let identity = try PhotoFileSafety.identity(for: fresh, values: values, fallbackVolume: root.volumeID)
                let photo = PhotoEntry(identity: identity, path: event.path, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0, arrival: now, firstSeen: now, createdAt: values.creationDate?.timeIntervalSince1970, contentRevision: event.contentChanged ? event.id : 0, cloud: values.isUbiquitousItem == true, local: values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current)
                try await catalog.ingest([photo], rootID: root.id, generation: "live", live: true)
                // Protect the ancestor directories from an older scan's pruning, too.
                var directories: [String] = []; var parent = fresh.deletingLastPathComponent()
                while PathScope.contains(root.path, parent.path) {
                    directories.append(parent.path)
                    if parent.path == root.path { break }; parent.deleteLastPathComponent()
                }
                try await catalog.ingestDirectories(directories, rootID: root.id, generation: "live")
            } catch {
                let ns = error as NSError
                if ns.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(ns.code),
                   FileManager.default.isReadableFile(atPath: root.path) {
                    try await catalog.removeFile(path: event.path, rootID: root.id)
                } else { scopes.append(url.deletingLastPathComponent().path) }
            }
        }
        try await catalog.synchronizeExclusions()
        return PathScope.compact(scopes)
    }
    nonisolated public func backfillCreationDates(root: WatchedFolder, progress: @Sendable () async -> Void) async throws {
        let photos = try await catalog.missingCreationDates(rootID: root.id)
        var visited = 0; var start = ProcessInfo.processInfo.systemUptime
        for photo in photos {
            try Task.checkCancellation()
            if policy.inspectAncestors(of: photo.path) { continue }
            // Metadata only: never coordinate/read image bytes or request an iCloud download.
            if let values = try? photo.url.resourceValues(forKeys: [.creationDateKey, .fileResourceIdentifierKey, .volumeUUIDStringKey]),
               let date = values.creationDate,
               (try? PhotoFileSafety.identity(for: photo.url, values: values, fallbackVolume: root.volumeID)) == photo.identity {
                try await catalog.updateCreationDate(photo, date: date.timeIntervalSince1970)
            }
            visited += 1
            if visited >= 128 || ProcessInfo.processInfo.systemUptime - start >= 0.025 {
                await progress(); await Task.yield(); visited = 0; start = ProcessInfo.processInfo.systemUptime
            }
        }
        await progress()
    }

}
