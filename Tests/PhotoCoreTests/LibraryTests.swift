import XCTest
import Foundation
@testable import PhotoCore

final class LibraryTests: XCTestCase {
    var directory: URL!
    var catalog: Catalog!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoFoldersTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        catalog = try Catalog(url: directory.appendingPathComponent("catalog.sqlite"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func root(_ name: String = "Photos") async throws -> WatchedFolder {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let root = WatchedFolder(path: url.path)
        try await catalog.saveFolder(root)
        return root
    }
    @discardableResult private func photo(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp1sAAAAASUVORK5CYII=")!
        try png.write(to: url)
        return url
    }
    func testInitialScanRenameNewArrivalAndRemoval() async throws {
        var root = try await root()
        try photo(root.path + "/a.png")
        let scanner = FolderScanner(catalog: catalog)
        let initial = try await scanner.scan(root: root, scope: root.path)
        XCTAssertTrue(initial.completed)
        let before = try await catalog.photos()
        XCTAssertEqual(before.count, 1)
        root.initialized = true
        try FileManager.default.moveItem(atPath: root.path + "/a.png", toPath: root.path + "/renamed.png")
        _ = try await scanner.scan(root: root, scope: root.path)
        let renamed = try await catalog.photos()
        XCTAssertEqual(renamed[0].id, before[0].id)
        XCTAssertEqual(renamed[0].arrival, before[0].arrival)
        XCTAssertTrue(renamed[0].path.hasSuffix("renamed.png"))
        try photo(root.path + "/new.png")
        _ = try await scanner.scan(root: root, scope: root.path)
        let added = try await catalog.photos()
        XCTAssertEqual(added.count, 2)
        XCTAssertEqual(added.first?.name, "new.png")
        try FileManager.default.removeItem(atPath: root.path + "/renamed.png")
        _ = try await scanner.scan(root: root, scope: root.path)
        let removed = try await catalog.photos()
        XCTAssertEqual(removed.map(\.name), ["new.png"])
    }
    func testIncrementalScopeDoesNotDeleteSiblingAndMissingRootPreservesCatalog() async throws {
        let root = try await root()
        try photo(root.path + "/One/a.png"); try photo(root.path + "/Two/b.png")
        let scanner = FolderScanner(catalog: catalog)
        _ = try await scanner.scan(root: root, scope: root.path)
        try FileManager.default.removeItem(atPath: root.path + "/One")
        _ = try await scanner.scan(root: root, scope: root.path + "/One")
        let remaining = try await catalog.photos()
        XCTAssertEqual(remaining.map(\.name), ["b.png"])
        try FileManager.default.moveItem(atPath: root.path, toPath: root.path + "-disconnected")
        let failed = try await scanner.scan(root: root, scope: root.path)
        XCTAssertFalse(failed.completed)
        let offline = try await catalog.photos()
        XCTAssertEqual(offline, remaining)
    }
    func testOverlappingRootsAndIndependentCopies() async throws {
        let parent = try await root()
        try photo(parent.path + "/Sub/a.png")
        try FileManager.default.copyItem(atPath: parent.path + "/Sub/a.png", toPath: parent.path + "/copy.png")
        let child = WatchedFolder(path: parent.path + "/Sub")
        try await catalog.saveFolder(child)
        let scanner = FolderScanner(catalog: catalog)
        _ = try await scanner.scan(root: parent, scope: parent.path)
        _ = try await scanner.scan(root: child, scope: child.path)
        let both = try await catalog.photos()
        XCTAssertEqual(both.count, 2)
        try await catalog.removeFolder(parent.id)
        let childOnly = try await catalog.photos()
        XCTAssertEqual(childOnly.map(\.name), ["a.png"])
    }
    func testFailedSubtreeCannotBePruned() async throws {
        let root = try await root()
        let entries = ["Protected/a.jpg", "Accessible/b.jpg"].map { PhotoEntry(identity: $0, path: root.path + "/" + $0, size: 100, modified: 1, arrival: 1) }
        try await catalog.ingest(entries, rootID: root.id, generation: "old")
        try await catalog.finishScan(rootID: root.id, scope: root.path, generation: "new", failedPrefixes: [root.path + "/Protected"])
        let kept = try await catalog.photos()
        XCTAssertEqual(kept.map(\.name), ["a.jpg"])
    }
    func testMoveAcrossRootsKeepsIdentityEvenWhenRemovalArrivesFirst() async throws {
        let source = try await root("Source")
        var destination = try await root("Destination")
        destination.initialized = true
        try photo(source.path + "/original.png")
        let scanner = FolderScanner(catalog: catalog)
        _ = try await scanner.scan(root: source, scope: source.path)
        let old = try await catalog.photos()[0]
        try FileManager.default.moveItem(atPath: source.path + "/original.png", toPath: destination.path + "/moved.png")
        _ = try await scanner.scan(root: source, scope: source.path)
        let between = try await catalog.photos()
        XCTAssertTrue(between.isEmpty)
        _ = try await scanner.scan(root: destination, scope: destination.path)
        let new = try await catalog.photos()[0]
        XCTAssertEqual(new.id, old.id)
        XCTAssertEqual(new.arrival, old.arrival)
    }
    func testPackagesHiddenFilesAndSymlinkLoopsAreExcluded() async throws {
        let root = try await root()
        try photo(root.path + "/visible.png")
        try photo(root.path + "/.hidden/secret.png")
        try photo(root.path + "/Library.photoslibrary/original.png")
        try FileManager.default.createSymbolicLink(atPath: root.path + "/loop", withDestinationPath: root.path)
        let report = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        XCTAssertTrue(report.completed)
        let found = try await catalog.photos()
        XCTAssertEqual(found.map(\.name), ["visible.png"])
    }
    func testRemovingLastPhotoPreservesEmptyFolderAndSiblingAcrossRestart() async throws {
        let root = try await root()
        let first = try photo(root.path + "/One/only.png")
        try photo(root.path + "/Two/keep.png")
        let scanner = FolderScanner(catalog: catalog)
        _ = try await scanner.scan(root: root, scope: root.path)
        let entries = try await catalog.photos()
        let target = try XCTUnwrap(entries.first(where: { $0.name == "only.png" }))
        try PhotoFileSafety.validate(target, at: first.resolvingSymlinksInPath(), roots: [root.path])
        try FileManager.default.removeItem(at: first)
        try await catalog.removeTrashedPhoto(target)
        _ = try await scanner.scan(root: root, scope: root.path + "/One")
        let remaining = try await catalog.photos()
        let directories = try await catalog.directoryPaths()
        let roots = try await catalog.folders()
        XCTAssertEqual(remaining.map(\.name), ["keep.png"])
        XCTAssertTrue(directories.contains(root.path + "/One"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path + "/One"))
        XCTAssertEqual(roots.map(\.id), [root.id])
        let reopened = try Catalog(url: directory.appendingPathComponent("catalog.sqlite"))
        let reopenedDirectories = try await reopened.directoryPaths()
        XCTAssertTrue(reopenedDirectories.contains(root.path + "/One"))
    }
    func testTrashValidationRejectsDirectoryAtStalePhotoPath() async throws {
        let root = try await root()
        let original = try photo(root.path + "/photo.png")
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        let target = try await catalog.photos()[0]
        try FileManager.default.removeItem(at: original)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try photo(original.path + "/must-survive.png")
        XCTAssertThrowsError(try PhotoFileSafety.validate(target, at: target.url, roots: [root.path]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path + "/must-survive.png"))
    }
    func testTrashValidationRejectsReplacedFileAndWatchedRoot() async throws {
        let root = try await root()
        let original = try photo(root.path + "/photo.png")
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        let target = try await catalog.photos()[0]
        try FileManager.default.moveItem(at: original, to: original.appendingPathExtension("moved"))
        try photo(original.path)
        XCTAssertThrowsError(try PhotoFileSafety.validate(target, at: target.url, roots: [root.path]))
        XCTAssertThrowsError(try PhotoFileSafety.validate(target, at: root.url, roots: [root.path]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    }
    func testDeletedDirectoryIsPrunedButFailedDirectoryIsRetained() async throws {
        let root = try await root()
        let scanner = FolderScanner(catalog: catalog)
        try FileManager.default.createDirectory(atPath: root.path + "/Empty", withIntermediateDirectories: true)
        _ = try await scanner.scan(root: root, scope: root.path)
        try await catalog.finishScan(rootID: root.id, scope: root.path, generation: "failed", failedPrefixes: [root.path + "/Empty"])
        let protected = try await catalog.directoryPaths()
        XCTAssertTrue(protected.contains(root.path + "/Empty"))
        try FileManager.default.removeItem(atPath: root.path + "/Empty")
        _ = try await scanner.scan(root: root, scope: root.path + "/Empty")
        let removed = try await catalog.directoryPaths()
        XCTAssertFalse(removed.contains(root.path + "/Empty"))
    }
    func testPathBoundaries() {
        XCTAssertFalse(PathScope.contains("/Photos", "/Photos-other/a.jpg"))
        XCTAssertEqual(PathScope.compact(["/Photos/Sub", "/Photos", "/Other"]), ["/Other", "/Photos"])
    }
    func testImportLedgerTracksContentVersion() async throws {
        var photo = PhotoEntry(identity: "1", path: "/a.jpg", size: 5, modified: 1, arrival: 1)
        try await catalog.markImported(photo)
        let imported = try await catalog.wasImported(photo)
        XCTAssertTrue(imported)
        photo.modified = 2
        let changed = try await catalog.wasImported(photo)
        XCTAssertFalse(changed)
    }
    func testRestartRetainsCatalogAndCheckpoint() async throws {
        let root = try await root()
        try photo(root.path + "/a.png")
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        try await catalog.setCursor(rootID: root.id, cursor: 12445, initialized: true)
        let reopened = try Catalog(url: directory.appendingPathComponent("catalog.sqlite"))
        let roots = try await reopened.folders()
        let photos = try await reopened.photos()
        XCTAssertEqual(roots.first?.cursor, 12445)
        XCTAssertEqual(roots.first?.initialized, true)
        XCTAssertEqual(photos.count, 1)
    }
    func testFiftyThousandCatalogWarmRead() async throws {
        let root = try await root()
        let generation = UUID().uuidString
        for batch in 0..<25 {
            let entries = (0..<2000).map { index in
                let n = batch * 2000 + index
                return PhotoEntry(identity: "volume:\(n)", path: root.path + "/Folder\(n / 100)/IMG_\(n).jpg", size: 4_000_000, modified: Double(n), arrival: Double(50_000 - n), createdAt: Double(n))
            }
            try await catalog.ingest(entries, rootID: root.id, generation: generation)
        }
        let start = Date()
        let photos = try await catalog.photos()
        let seconds = Date().timeIntervalSince(start)
        print("BENCHMARK warm_catalog_50000_seconds=\(seconds)")
        XCTAssertEqual(photos.count, 50_000)
        XCTAssertEqual(photos.first?.name, "IMG_49999.jpg")
        XCTAssertLessThan(seconds, 2.0)
    }
}

private actor PoolProbe {
    var active = 0
    var maximum = 0
    var runs = 0
    func run() async throws -> Int {
        active += 1; maximum = max(maximum, active); runs += 1
        defer { active -= 1 }
        try await Task.sleep(nanoseconds: 80_000_000)
        return 42
    }
}
final class WorkPoolTests: XCTestCase {
    func testBoundedConcurrencyAndDeduplication() async throws {
        let pool = WorkPool<Int>(limit: 2)
        let probe = PoolProbe()
        let values = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<20 { group.addTask { try await pool.value(key: "\(i % 5)", priority: 1) { try await probe.run() } } }
            var result: [Int] = []
            for try await value in group { result.append(value) }
            return result
        }
        XCTAssertEqual(values.count, 20)
        let maximum = await probe.maximum; let runs = await probe.runs
        XCTAssertEqual(maximum, 2); XCTAssertEqual(runs, 5)
    }
    func testCancellingOneConsumerDoesNotCancelOtherConsumer() async throws {
        let pool = WorkPool<Int>(limit: 1)
        let probe = PoolProbe()
        let one = Task { try await pool.value(key: "same", priority: 0) { try await probe.run() } }
        try await Task.sleep(nanoseconds: 10_000_000)
        let two = Task { try await pool.value(key: "same", priority: 3) { try await probe.run() } }
        try await Task.sleep(nanoseconds: 10_000_000)
        one.cancel()
        do { _ = try await one.value; XCTFail("Cancelled request should throw") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        let value = try await two.value
        XCTAssertEqual(value, 42)
        let runs = await probe.runs; XCTAssertEqual(runs, 1)
    }
}
