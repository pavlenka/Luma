import XCTest
import Foundation
import CoreServices
import CSQLite
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoCore

final class DetectionTests: XCTestCase {
    var directory: URL!
    var catalog: Catalog!
    var root: WatchedFolder!
    var scanner: FolderScanner!
    let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp1sAAAAASUVORK5CYII=")!
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LumaDetection-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("Photos"), withIntermediateDirectories: true)
        catalog = try Catalog(url: directory.appendingPathComponent("catalog.sqlite"))
        root = WatchedFolder(path: directory.appendingPathComponent("Photos").path, initialized: true)
        try await catalog.saveFolder(root)
        scanner = FolderScanner(catalog: catalog)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }
    func event(_ path: String, flags: Int = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile) -> FileEvent {
        FileEvent(path: path, flags: UInt32(flags))
    }
    func testCreationOrderIgnoresArrivalModificationAndHasStableNilAndTies() async throws {
        let values = [
            PhotoEntry(id: "b", identity: "b", path: root.path + "/b.jpg", size: 1, modified: 900, arrival: 999, createdAt: 100),
            PhotoEntry(id: "a", identity: "a", path: root.path + "/a.jpg", size: 1, modified: 1, arrival: 1, createdAt: 100),
            PhotoEntry(id: "new", identity: "new", path: root.path + "/new.jpg", size: 1, modified: 2, arrival: 2, createdAt: 200),
            PhotoEntry(id: "unknown", identity: "unknown", path: root.path + "/unknown.jpg", size: 1, modified: 99999, arrival: 99999)
        ]
        try await catalog.ingest(values, rootID: root.id, generation: "one")
        let ordered = try await catalog.photos()
        XCTAssertEqual(ordered.map(\.id), ["new", "a", "b", "unknown"])
        XCTAssertEqual(values.sorted(by: PhotoEntry.creationOrder).map(\.id), ordered.map(\.id))
        var changed = ordered[0]; changed.createdAt = 50
        try await catalog.ingest([changed], rootID: root.id, generation: "live", live: true)
        let updated = try await catalog.photos()
        XCTAssertEqual(updated.map(\.id), ["a", "b", "new", "unknown"])
    }
    func testFinderCreationWinsOverEmbeddedExifAndModification() async throws {
        let file = root.url.appendingPathComponent("dated.jpg")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "1999:01:01 12:00:00"]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_600_000_000), .modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: file.path)
        _ = try await scanner.reconcile(root: root, events: [event(file.path)])
        let photos = try await catalog.photos()
        XCTAssertEqual(photos.first?.createdAt, 1_600_000_000)
        XCTAssertEqual(photos.first?.modified, 1_700_000_000)
    }
    func testPointChangesRenameDeletionAndNoSiblingEnumeration() async throws {
        let a = root.url.appendingPathComponent("a.png")
        let unannounced = root.url.appendingPathComponent("unannounced.png")
        try png.write(to: a); try png.write(to: unannounced)
        let scopes = try await scanner.reconcile(root: root, events: [event(a.path)])
        XCTAssertTrue(scopes.isEmpty)
        let initial = try await catalog.photos()
        XCTAssertEqual(initial.map(\.name), ["a.png"])
        XCTAssertEqual(initial[0].createdAt, try a.resourceValues(forKeys: [.creationDateKey]).creationDate?.timeIntervalSince1970)
        let delta = try await catalog.drainChanges(); XCTAssertEqual(delta.photos.count, 1)
        _ = try await scanner.reconcile(root: root, events: [event(a.path)])
        let redundant = try await catalog.drainChanges(); XCTAssertTrue(redundant.isEmpty)
        let b = root.url.appendingPathComponent("renamed.png")
        try FileManager.default.moveItem(at: a, to: b)
        _ = try await scanner.reconcile(root: root, events: [event(a.path), event(b.path)])
        let renamed = try await catalog.photos()
        XCTAssertEqual(renamed.first?.id, initial.first?.id)
        XCTAssertEqual(renamed.first?.createdAt, initial.first?.createdAt)
        try FileManager.default.removeItem(at: b)
        _ = try await scanner.reconcile(root: root, events: [event(b.path)])
        let deleted = try await catalog.photos(); XCTAssertTrue(deleted.isEmpty)
        let directories = try await catalog.directoryPaths(); XCTAssertTrue(directories.contains(root.path))
    }
    func testLiveWriteCannotBeOverwrittenOrPrunedByOlderScans() async throws {
        let photo = PhotoEntry(id: "photo", identity: "photo", path: root.path + "/a.png", size: 1, modified: 1, arrival: 1, createdAt: 1)
        try await catalog.ingest([photo], rootID: root.id, generation: "old")
        await catalog.beginScan("slow"); await catalog.beginScan("overlap")
        var changed = photo; changed.modified = 2; changed.size = 9; changed.createdAt = 2
        try await catalog.ingest([changed], rootID: root.id, generation: "live", live: true)
        try await catalog.ingestDirectories([root.path], rootID: root.id, generation: "live")
        try await catalog.ingest([photo], rootID: root.id, generation: "slow")
        try await catalog.finishScan(rootID: root.id, scope: root.path, generation: "slow", failedPrefixes: [])
        let kept = try await catalog.photos(); XCTAssertEqual(kept, [changed])
        let directories = try await catalog.directoryPaths(); XCTAssertEqual(directories, [root.path])
        try await catalog.removeFile(path: photo.path, rootID: root.id)
        try await catalog.ingest([photo], rootID: root.id, generation: "overlap")
        let removed = try await catalog.photos(); XCTAssertTrue(removed.isEmpty)
        await catalog.endScan("slow"); await catalog.endScan("overlap")
    }
    func testIncompleteFileAndMetadataChangeArePublishedWithoutReadingImage() async throws {
        let file = root.url.appendingPathComponent("slow.png")
        try Data().write(to: file)
        _ = try await scanner.reconcile(root: root, events: [event(file.path)])
        let empty = try await catalog.photos(); XCTAssertEqual(empty.first?.size, 0)
        try png.write(to: file)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        _ = try await scanner.reconcile(root: root, events: [event(file.path, flags: kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemIsFile)])
        let ready = try await catalog.photos()
        XCTAssertEqual(ready.first?.id, empty.first?.id)
        XCTAssertEqual(ready.first?.size, Int64(png.count))
        XCTAssertEqual(ready.first?.createdAt, 1_600_000_000)
    }
    func testDirectoryEventsAndExcludedPaths() async throws {
        let cache = root.url.appendingPathComponent("Cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try png.write(to: cache.appendingPathComponent("cache.png"))
        try png.write(to: root.url.appendingPathComponent(".hidden.png"))
        let scanner = FolderScanner(catalog: catalog, excludedPaths: [cache.path])
        _ = try await scanner.reconcile(root: root, events: [event(cache.appendingPathComponent("cache.png").path), event(root.path + "/.hidden.png")])
        let empty = try await catalog.photos(); XCTAssertTrue(empty.isEmpty)
        _ = try await scanner.scan(root: root, scope: root.path)
        let stillEmpty = try await catalog.photos(); XCTAssertTrue(stillEmpty.isEmpty)
        let noScan = try await scanner.reconcile(root: root, events: [event(root.path, flags: kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified)])
        XCTAssertTrue(noScan.isEmpty)
        let recursive = try await scanner.reconcile(root: root, events: [event(root.path, flags: kFSEventStreamEventFlagMustScanSubDirs)])
        XCTAssertEqual(recursive, [root.path])
    }
    func testBackfillPreservesIdentityImportAndCursor() async throws {
        let file = root.url.appendingPathComponent("old.png"); try png.write(to: file)
        _ = try await scanner.reconcile(root: root, events: [event(file.path)])
        let existing = try await catalog.photos()
        var photo = try XCTUnwrap(existing.first); photo.createdAt = nil
        try await catalog.ingest([photo], rootID: root.id, generation: "old")
        try await catalog.markImported(photo)
        try await catalog.setCursor(rootID: root.id, cursor: 123, initialized: true)
        try await scanner.backfillCreationDates(root: root, progress: {})
        let result = try await catalog.photos()
        XCTAssertNotNil(result.first?.createdAt); XCTAssertEqual(result.first?.id, photo.id)
        XCTAssertEqual(result.first?.firstSeen, photo.firstSeen)
        let imported = try await catalog.wasImported(photo); XCTAssertTrue(imported)
        let roots = try await catalog.folders(); XCTAssertEqual(roots.first?.cursor, 123)
    }
    func testContentChangeInvalidatesEvenWhenSizeAndModificationArePreserved() async throws {
        let file = root.url.appendingPathComponent("same-metadata.png")
        try png.write(to: file)
        _ = try await scanner.reconcile(root: root, events: [event(file.path)])
        let before = try await catalog.photos()[0]
        let flags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        let modified = FileEvent(path: file.path, flags: flags, id: 12345)
        _ = try await scanner.reconcile(root: root, events: [modified])
        let after = try await catalog.photos()[0]
        XCTAssertEqual(after.id, before.id); XCTAssertEqual(after.modified, before.modified)
        XCTAssertEqual(after.size, before.size); XCTAssertNotEqual(after.version, before.version)
        _ = try await catalog.drainChanges()
        _ = try await scanner.reconcile(root: root, events: [modified])
        let duplicate = try await catalog.drainChanges()
        XCTAssertTrue(duplicate.isEmpty)
        _ = try await scanner.scan(root: root, scope: root.path)
        let rescanned = try await catalog.photos()[0]
        XCTAssertEqual(rescanned.version, after.version)
        let reopened = try Catalog(url: directory.appendingPathComponent("catalog.sqlite"))
        let restored = try await reopened.photos()[0]
        XCTAssertEqual(restored.version, after.version)
    }
    func testCreationBackfillDoesNotInvalidateExistingThumbnailVersion() async throws {
        let file = root.url.appendingPathComponent("legacy-cache.png")
        try png.write(to: file)
        _ = try await scanner.reconcile(root: root, events: [event(file.path)])
        var photo = try await catalog.photos()[0]
        photo.createdAt = nil
        try await catalog.ingest([photo], rootID: root.id, generation: "legacy")
        let originalVersion = photo.version
        try await scanner.backfillCreationDates(root: root, progress: {})
        let backfilled = try await catalog.photos()[0]
        XCTAssertNotNil(backfilled.createdAt)
        XCTAssertEqual(backfilled.version, originalVersion)
    }
    func testVersionTwoMigrationKeepsLegacyValuesWithoutUsingThemAsCreation() async throws {
        let url = directory.appendingPathComponent("legacy.sqlite")
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE photos(id TEXT PRIMARY KEY,identity TEXT NOT NULL UNIQUE,path TEXT NOT NULL,size INTEGER NOT NULL,modified REAL NOT NULL,arrival REAL NOT NULL,firstSeen REAL NOT NULL,cloud INTEGER NOT NULL,local INTEGER NOT NULL);
        INSERT INTO photos VALUES('legacy','identity','/old.png',1,200,300,400,0,1);
        PRAGMA user_version=2;
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(db)
        let migrated = try Catalog(url: url)
        try await migrated.saveFolder(root)
        let legacy = PhotoEntry(identity: "identity", path: "/old.png", size: 1, modified: 200, arrival: 999)
        try await migrated.ingest([legacy], rootID: root.id, generation: "migrated")
        let photos = try await migrated.photos()
        XCTAssertEqual(photos.first?.id, "legacy"); XCTAssertNil(photos.first?.createdAt)
        XCTAssertEqual(photos.first?.arrival, 300); XCTAssertEqual(photos.first?.firstSeen, 400)
        let reopened = try Catalog(url: url); let restored = try await reopened.photos()
        XCTAssertEqual(restored, photos)
    }
    func testMoveDestinationBeforeSourceDoesNotRetainStaleRootMembership() async throws {
        let destinationURL = directory.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        let destination = WatchedFolder(path: destinationURL.path, initialized: true)
        try await catalog.saveFolder(destination)
        let source = root.url.appendingPathComponent("moving.png"); try png.write(to: source)
        _ = try await scanner.reconcile(root: root, events: [event(source.path)])
        let target = destinationURL.appendingPathComponent("moved.png")
        try FileManager.default.moveItem(at: source, to: target)
        _ = try await scanner.reconcile(root: destination, events: [event(target.path)])
        _ = try await scanner.reconcile(root: root, events: [event(source.path)])
        try await catalog.removeFolder(destination.id)
        let remaining = try await catalog.photos(); XCTAssertTrue(remaining.isEmpty)
    }
    func testBurstPublishesBeforeEntireBatchAndOfflineRootPreservesEntries() async throws {
        var events: [FileEvent] = []
        for i in 0..<400 {
            let file = root.url.appendingPathComponent("burst-\(i).png"); try png.write(to: file)
            events.append(event(file.path))
        }
        let probe = ProgressProbe()
        let catalog = catalog!
        _ = try await scanner.reconcile(root: root, events: events) {
            let photos = try? await catalog.photos()
            await probe.record(photos?.count ?? 0)
        }
        let counts = await probe.counts
        XCTAssertTrue(counts.contains(where: { $0 > 0 && $0 < 400 }))
        try FileManager.default.moveItem(at: root.url, to: directory.appendingPathComponent("Offline"))
        let retry = try await scanner.reconcile(root: root, events: [event(events[0].path)])
        XCTAssertFalse(retry.isEmpty)
        let retained = try await catalog.photos(); XCTAssertEqual(retained.count, 400)
    }
    func testVerifiedUpgradeSnapshotsAndOfflineRoot() async throws {
        let image = root.url.appendingPathComponent("sample.png")
        try png.write(to:image)
        _ = try await scanner.reconcile(root:root,events:[event(image.path)])
        let copy = try await catalog.backupForUpdate(build:17)
        let before = try XCTUnwrap(Catalog.protectUpgrade(at:directory.appendingPathComponent("catalog.sqlite"),build:17))
        try FileManager.default.moveItem(at:root.url,to:directory.appendingPathComponent("Offline"))
        let report = try await scanner.scan(root:root,scope:root.path) { _ in }
        XCTAssertFalse(report.completed)
        for db in [catalog!,try Catalog(url:copy),try Catalog(url:before)] {
            let folders = try await db.folders()
            let photos = try await db.photos()
            XCTAssertEqual(folders.first?.id,root.id)
            XCTAssertEqual(photos.first?.path,image.path)
        }
    }

    func testRealWatcherLatencyWithFiftyThousandCatalogEntries() async throws {
        for batch in 0..<25 {
            let photos = (0..<2000).map { n in
                PhotoEntry(identity: "synthetic-\(batch)-\(n)", path: self.root.path + "/historical-\(batch)-\(n).jpg", size: 1, modified: 1, arrival: 1, createdAt: 1)
            }
            try await catalog.ingest(photos, rootID: root.id, generation: "seed")
        }
        _ = try await catalog.drainChanges()
        let stream = AsyncStream<FileChanges> { continuation in
            let watcher = try! FileWatcher(root: self.root.path, since: 0) { continuation.yield($0) }
            continuation.onTermination = { _ in watcher.stop() }
        }
        let probe = LatencyProbe()
        let scanner = scanner!; let catalog = catalog!; let root = root!
        let consumer = Task {
            for await changes in stream {
                let received = ProcessInfo.processInfo.systemUptime
                _ = try await scanner.reconcile(root: root, events: changes.events)
                let delta = try await catalog.drainChanges()
                await probe.record(delta.photos, received: received)
            }
        }
        defer { consumer.cancel() }
        for i in 0..<30 {
            let file = root.url.appendingPathComponent("new-\(i).png")
            await probe.start(file.path)
            try png.write(to: file)
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while !(await probe.contains(file.path)), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let found = await probe.contains(file.path); XCTAssertTrue(found, file.path)
        }
        let result = await probe.summary()
        print("BENCHMARK watcher_50000 \(result)")
    }
}
private actor LatencyProbe {
    var starts: [String: Double] = [:]
    var detected: [String: (Double, Double)] = [:]
    func start(_ path: String) { starts[path] = ProcessInfo.processInfo.systemUptime }
    func contains(_ path: String) -> Bool { detected[path] != nil }
    func record(_ photos: [PhotoEntry], received: Double) {
        for photo in photos {
            if let start = starts[photo.path], detected[photo.path] == nil {
                detected[photo.path] = (received - start, ProcessInfo.processInfo.systemUptime - start)
            }
        }
    }
    func summary() -> String {
        let events = detected.values.map { $0.0 }.sorted(); let catalog = detected.values.map { $0.1 }.sorted()
        guard !events.isEmpty else { return "NO EVENTS" }
        let index = Int(ceil(Double(events.count) * 0.95)) - 1
        return "n=\(events.count) event_p95_ms=\(events[index] * 1000) catalog_p95_ms=\(catalog[index] * 1000) max_ms=\(catalog.last! * 1000)"
    }
}

private actor ProgressProbe {
    var counts: [Int] = []
    func record(_ count: Int) { counts.append(count) }
}
