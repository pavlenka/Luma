import XCTest
import Foundation
import CoreServices
@testable import PhotoCore

final class ExclusionTests: XCTestCase {
    var base: URL!
    var catalog: Catalog!
    var root: WatchedFolder!
    let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp1sAAAAASUVORK5CYII=")!
    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("Luma-exclusion-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Home"), withIntermediateDirectories: true)
        catalog = try Catalog(url: base.appendingPathComponent("catalog.sqlite"))
        root = WatchedFolder(path: base.appendingPathComponent("Home").path)
        try await catalog.saveFolder(root)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: base) }
    @discardableResult func photo(_ relative: String) throws -> URL {
        let url = root.url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: url); return url
    }
    func scan(_ catalog: Catalog? = nil) async throws {
        _ = try await FolderScanner(catalog: catalog ?? self.catalog).scan(root: root, scope: root.path)
    }
    func testImmediateGlobalExclusionPersistsAndKeepsSiblingAndOriginals() async throws {
        let privatePhoto = try photo("Private/deep/a.png")
        let sibling = try photo("Private copy/b.png")
        let privateURL = root.url.appendingPathComponent("Private")
        let overlap = WatchedFolder(path: privateURL.path)
        try await catalog.saveFolder(overlap)
        try await scan()
        _ = try await FolderScanner(catalog: catalog).scan(root: overlap, scope: overlap.path)
        _ = try await catalog.drainChanges()
        _ = try await catalog.excludeFolder(at: privateURL)
        let photos = try await catalog.photos()
        let directories = try await catalog.directoryPaths()
        XCTAssertEqual(photos.map(\.path), [sibling.path])
        XCTAssertFalse(directories.contains { PathScope.contains(privateURL.path, $0) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: privatePhoto.path))
        let reopened = try Catalog(url: base.appendingPathComponent("catalog.sqlite"))
        let again = try await reopened.photos()
        XCTAssertEqual(again.map(\.path), [sibling.path])
        XCTAssertEqual(reopened.exclusions.folders.count, 1)
        try photo("Private/new.png")
        try await scan(reopened)
        _ = try await FolderScanner(catalog: reopened).scan(root: overlap, scope: overlap.path)
        let after = try await reopened.photos()
        XCTAssertEqual(after.map(\.path), [sibling.path])
    }
    func testNestedExclusionSurvivesIncludingParent() async throws {
        let visible = try photo("Private/a.png")
        try photo("Private/Deep/b.png")
        try await scan()
        _ = try await catalog.excludeFolder(at: root.url.appendingPathComponent("Private/Deep"))
        let parent = try await catalog.excludeFolder(at: root.url.appendingPathComponent("Private"))
        try await catalog.includeFolder(parent.id)
        try await scan()
        let photos = try await catalog.photos()
        XCTAssertEqual(photos.map(\.path), [visible.path])
        XCTAssertEqual(catalog.exclusions.folders.count, 1)
    }
    func testRenamedFolderStaysExcludedThroughSecondRestart() async throws {
        try photo("Private/a.png"); try photo("Visible/b.png")
        try await scan()
        let privateID = try await catalog.photos().first { $0.path.contains("Private") }!.id
        _ = try await catalog.excludeFolder(at: root.url.appendingPathComponent("Private"))
        let destination = root.url.appendingPathComponent("Renamed")
        try FileManager.default.moveItem(at: root.url.appendingPathComponent("Private"), to: destination)
        let reopened = try Catalog(url: base.appendingPathComponent("catalog.sqlite"))
        try await scan(reopened)
        XCTAssertEqual(reopened.exclusions.folders.first?.path, destination.path)
        let twice = try Catalog(url: base.appendingPathComponent("catalog.sqlite"))
        let photos = try await twice.photos()
        XCTAssertEqual(photos.count, 1)
        XCTAssertTrue(photos.allSatisfy { $0.path.contains("Visible") })
        let pendingPurge = try await twice.excludedPhotoIDs()
        XCTAssertTrue(pendingPurge.contains(privateID), "A crash before cache cleanup must retain old IDs after a folder moves")
    }
    func testIdentityFallbackWithoutUsableBookmarkAndCrossRootMove() async throws {
        try photo("Private/a.png")
        try await scan()
        var excluded = try await catalog.excludeFolder(at: root.url.appendingPathComponent("Private"))
        excluded.bookmark = Data([0, 1, 2]); catalog.exclusions.upsert(excluded)
        try await catalog.synchronizeExclusions()
        let other = base.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let otherRoot = WatchedFolder(path: other.path)
        try await catalog.saveFolder(otherRoot)
        let destination = other.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: root.url.appendingPathComponent("Private"), to: destination)
        // A point file event must recognize the excluded ancestor before ingesting the file.
        let event = FileEvent(path: destination.appendingPathComponent("a.png").path, flags: UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile), id: 42)
        _ = try await FolderScanner(catalog: catalog).reconcile(root: otherRoot, events: [event])
        let photos = try await catalog.photos()
        XCTAssertTrue(photos.isEmpty)
        XCTAssertEqual(catalog.exclusions.folders.first?.path, destination.path)
        XCTAssertFalse(catalog.exclusions.folders.first!.unavailable)
    }
    func testMissingFolderKeepsRuleAndIndependentCopyIsVisible() async throws {
        try photo("Private/a.png")
        let privateURL = root.url.appendingPathComponent("Private")
        let copy = root.url.appendingPathComponent("Copy")
        try FileManager.default.copyItem(at: privateURL, to: copy)
        _ = try await catalog.excludeFolder(at: privateURL)
        try FileManager.default.removeItem(at: privateURL)
        try await scan()
        let photos = try await catalog.photos()
        XCTAssertEqual(photos.map(\.path), [copy.appendingPathComponent("a.png").path])
        XCTAssertEqual(catalog.exclusions.folders.count, 1)
        XCTAssertTrue(catalog.exclusions.folders[0].unavailable)
    }
    func testOlderBatchesCannotRestoreExcludedEntriesOrDirectories() async throws {
        try photo("Private/a.png")
        try await scan()
        let old = try await catalog.photos()
        await catalog.beginScan("old")
        _ = try await catalog.excludeFolder(at: root.url.appendingPathComponent("Private"))
        try await catalog.ingest(old, rootID: root.id, generation: "old")
        try await catalog.ingest(old, rootID: root.id, generation: "live", live: true)
        try await catalog.ingestDirectories([root.path + "/Private", root.path + "/Private/deep"], rootID: root.id, generation: "live")
        let photos = try await catalog.photos()
        let directories = try await catalog.directoryPaths()
        let delta = try await catalog.drainChanges()
        XCTAssertTrue(photos.isEmpty)
        XCTAssertTrue(delta.photos.isEmpty)
        XCTAssertFalse(directories.contains { $0.contains("Private") })
        await catalog.endScan("old")
    }
    func testExclusionDuringProgressStopsFurtherPublication() async throws {
        for i in 0..<350 { try photo("Private/\(i).png") }
        let catalog = catalog!; let url = root.url.appendingPathComponent("Private")
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path) { count in
            if count > 0 { _ = try? await catalog.excludeFolder(at: url) }
        }
        let photos = try await catalog.photos()
        XCTAssertTrue(photos.isEmpty)
        XCTAssertEqual(catalog.exclusions.folders.count, 1)
        let reopened = try Catalog(url: base.appendingPathComponent("catalog.sqlite"))
        let after = try await reopened.photos()
        XCTAssertTrue(after.isEmpty)
    }
    func testIncludingReusesIdentityAndImportHistory() async throws {
        try photo("Private/a.png")
        try await scan()
        let before = try await catalog.photos()[0]
        try await catalog.markImported(before)
        let excluded = try await catalog.excludeFolder(at: root.url.appendingPathComponent("Private"))
        try await catalog.includeFolder(excluded.id)
        try await scan()
        let after = try await catalog.photos()[0]
        XCTAssertEqual(after.id, before.id)
        let imported = try await catalog.wasImported(after)
        XCTAssertTrue(imported)
    }
    func testExcludingRenamedKnownFolderUpdatesExistingRule() async throws {
        try photo("Private/a.png")
        let original = root.url.appendingPathComponent("Private")
        let first = try await catalog.excludeFolder(at: original)
        let moved = root.url.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: original, to: moved)
        let second = try await catalog.excludeFolder(at: moved)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(second.path, moved.path)
        XCTAssertEqual(catalog.exclusions.folders.count, 1)
        try await scan()
        let photos = try await catalog.photos()
        XCTAssertTrue(photos.isEmpty)
    }
    func testEmptyRootCanBeExcludedAndRestored() async throws {
        try await scan()
        let excluded = try await catalog.excludeFolder(at: root.url)
        let directories = try await catalog.directoryPaths()
        XCTAssertTrue(directories.isEmpty)
        try await catalog.includeFolder(excluded.id)
        try await scan()
        let restored = try await catalog.directoryPaths()
        XCTAssertEqual(restored, [root.path])
    }
}
