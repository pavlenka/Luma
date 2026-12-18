import XCTest
import Darwin
@testable import PhotoCore

private actor SDResults {
    var items: [SDPhoto] = []
    func append(_ item: SDPhoto) { items.append(item) }
    func append(_ batch: [SDPhoto]) { items += batch }
}
private actor SDBlockedRead {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async { await withCheckedContinuation { continuations.append($0) } }
    func release() { continuations.forEach { $0.resume() }; continuations = [] }
}

final class SDImportTests: XCTestCase {
    private var base: URL!
    private var source: URL!
    private var destination: URL!
    private var catalog: Catalog!
    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("Luma-SD-tests-" + UUID().uuidString)
        source = base.appendingPathComponent("Card"); destination = base.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        catalog = try Catalog(url: base.appendingPathComponent("Catalog.sqlite"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }
    private func entry(_ url: URL) throws -> PhotoEntry {
        let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey, .volumeUUIDStringKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey])
        return PhotoEntry(identity: try PhotoFileSafety.identity(for: url, values: values), path: url.path, size: Int64(values.fileSize!), modified: values.contentModificationDate!.timeIntervalSince1970, arrival: 0, createdAt: values.creationDate?.timeIntervalSince1970)
    }
    private func file(_ name: String, bytes: String = "photo-content", in folder: URL? = nil) throws -> SDPhoto {
        let url = (folder ?? source!).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: url)
        return SDPhoto(photo: try entry(url))
    }
    private func compare(_ photos: [SDPhoto], library: [PhotoEntry] = [], complete: Bool = true) async throws -> [SDPhoto] {
        let results = SDResults()
        try await SDComparison.compare(photos, library: library, source: source.path, catalog: catalog, coverageComplete: complete) { await results.append($0) }
        return await results.items
    }
    func testRAWFormatIncludesCameraFamiliesAndExcludesRenderedImages() throws {
        for ext in ["NEF", "nrw", "cr2", "CR3", "arw", "dng", "raf", "orf", "rw2", "pef", "srw"] {
            let item = try file("camera.\(ext)")
            XCTAssertTrue(item.isRAW, ext)
            XCTAssertTrue(SDPhotoFormat.raw.includes(item), ext)
            XCTAssertFalse(SDPhotoFormat.nonRAW.includes(item), ext)
            XCTAssertTrue(SDPhotoFormat.all.includes(item), ext)
        }
        for ext in ["JPG", "jpeg", "heic", "png", "tiff"] {
            let item = try file("rendered.\(ext)")
            XCTAssertFalse(item.isRAW, ext)
            XCTAssertFalse(SDPhotoFormat.raw.includes(item), ext)
            XCTAssertTrue(SDPhotoFormat.nonRAW.includes(item), ext)
            XCTAssertTrue(SDPhotoFormat.all.includes(item), ext)
        }
    }
    func testCaptureDayUsesCameraDayAndCreationFallback() {
        XCTAssertEqual(SDFile.day(exif: "2020:12:31 23:59:59+13:00", created: nil), "2020-12-31")
        XCTAssertNil(SDFile.day(exif: "2023:02:30 10:00:00", created: nil))
        XCTAssertNil(SDFile.day(exif: nil, created: nil))
        XCTAssertNotNil(SDFile.day(exif: "garbage", created: Date(timeIntervalSince1970: 1_000_000)))
    }
    func testRenamedDuplicateAndSameSizeDifferentContent() async throws {
        let existing = try file("renamed.jpg", bytes: "AAA", in: destination)
        let duplicate = try file("IMG_0001.jpg", bytes: "AAA")
        let different = try file("renamed.jpg", bytes: "BBB")
        let result = try await compare([duplicate, different], library: [existing.photo])
        XCTAssertEqual(result.map(\.state), [.duplicate, .new])
    }
    func testCardDuplicatesAndRAWJPEGRemainDistinct() async throws {
        let jpg = try file("photo.jpg", bytes: "jpeg")
        let raw = try file("photo.cr3", bytes: "raw!")
        let copy = try file("copy.jpg", bytes: "jpeg")
        let result = try await compare([jpg, raw, copy])
        XCTAssertEqual(result.map(\.state), [.new, .new, .duplicate])
    }
    func testOfflineCandidatesAndIncompleteCoverageStayPending() async throws {
        let existing = try file("offline.jpg", bytes: "aaa", in: destination)
        try FileManager.default.removeItem(at: existing.photo.url)
        let candidate = try file("new.jpg", bytes: "bbb")
        let offline = try await compare([candidate], library: [existing.photo])
        XCTAssertEqual(offline.first?.state, .pending)
        let incomplete = try await compare([candidate], complete: false)
        XCTAssertEqual(incomplete.first?.state, .pending)
    }
    func testExcludedCopiesAndSourceCardDoNotCountAsLibrary() async throws {
        let existing = try file("excluded.jpg", in: destination)
        _ = try await catalog.excludeFolder(at: destination)
        let candidate = try file("new.jpg")
        let result = try await compare([candidate], library: [existing.photo, candidate.photo])
        XCTAssertEqual(result.first?.state, .new)
    }
    func testFingerprintInvalidatesEvenIfSizeAndMtimeAreRestored() async throws {
        let first = try file("photo.jpg", bytes: "AAA")
        let digest = try await SDFile.digest(first.photo, catalog: catalog)
        try Data("BBB".utf8).write(to: first.photo.url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: first.photo.modified)], ofItemAtPath: first.photo.path)
        let changed = try entry(first.photo.url)
        let next = try await SDFile.digest(changed, catalog: catalog)
        XCTAssertNotEqual(digest, next)
    }
    func testCopyVerificationToleratesMetadataChangesButSourceHashDoesNot() throws {
        let item = try file("photo.jpg", bytes: "original bytes")
        let expected = try SDFile.hash(item.photo.url)
        let before = try SDFile.stamp(item.photo.url)
        let actual = try SDFile.readHash(item.photo.url, includingMetadataChanges: false) {
            XCTAssertEqual(chmod(item.photo.path, 0o600), 0)
        }
        XCTAssertNotEqual(try SDFile.stamp(item.photo.url), before)
        XCTAssertEqual(actual, expected)
        try SDFile.verifyCopy(item.photo.url, digest: expected)
        XCTAssertThrowsError(try SDFile.readHash(item.photo.url, includingMetadataChanges: true) {
            XCTAssertEqual(chmod(item.photo.path, 0o644), 0)
        })
    }
    func testCopyVerificationRejectsChangedBytesEvenWithRestoredSizeAndMtime() throws {
        let item = try file("photo.jpg", bytes: "AAA")
        let expected = try SDFile.hash(item.photo.url)
        let date = Date(timeIntervalSince1970: item.photo.modified)
        let handle = try FileHandle(forWritingTo: item.photo.url)
        try handle.write(contentsOf: Data("BBB".utf8)); try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: item.photo.path)
        XCTAssertThrowsError(try SDFile.verifyCopy(item.photo.url, digest: expected))
    }
    func testCopyVerificationRejectsReplacementDuringRead() throws {
        let item = try file("photo.jpg", bytes: "AAA")
        XCTAssertThrowsError(try SDFile.readHash(item.photo.url, includingMetadataChanges: false) {
            try Data("AAA".utf8).write(to: item.photo.url, options: .atomic)
        })
    }
    func testEnumerationSkipsHiddenPackagesAndSymlinks() async throws {
        _ = try file("DCIM/a.jpg"); _ = try file("outside.jpg", in: destination)
        _ = try file(".hidden.jpg"); _ = try file("library.photoslibrary/inside.jpg")
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("linked.jpg"), withDestinationURL: destination.appendingPathComponent("outside.jpg"))
        let results = SDResults()
        let failures = try await SDFile.enumerate(source, policy: catalog.exclusions) { await results.append($0) }
        let photos = await results.items
        XCTAssertEqual(photos.map { $0.photo.name }, ["a.jpg"]); XCTAssertTrue(failures.isEmpty)
        let permanent = try await catalog.photos(); XCTAssertTrue(permanent.isEmpty)
    }
    func testEnumerationNormalizesMacOSPrivateAliases() async throws {
        let folder = URL(fileURLWithPath: "/tmp").appendingPathComponent("Luma-alias-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try file("alias.jpg", in: folder)
        let result = SDResults()
        _ = try await SDFile.enumerate(folder, policy: catalog.exclusions) { await result.append($0) }
        let photos = await result.items
        XCTAssertEqual(photos.count, 1)
        let digest = try await SDFile.digest(photos[0].photo, catalog: catalog)
        XCTAssertEqual(digest, try SDFile.hash(folder.appendingPathComponent("alias.jpg")))
    }
    func testResumeOnlyRequiresSpaceForRemainingFiles() async throws {
        let photo = try file("saved.jpg")
        _ = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        let retry = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog, availableBytes: 0) { _ in }
        XCTAssertEqual(retry.skipped, 1)
    }
    func testAnotherImporterCannotCleanOrWriteAnActiveDestination() async throws {
        let photo = try file("photo.jpg")
        let fd = open(destination.appendingPathComponent(".luma-import.lock").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { flock(fd, LOCK_UN); close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        do {
            _ = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
            XCTFail("active destination must reject a second importer")
        } catch { XCTAssertTrue(error.localizedDescription.contains("importación")) }
    }
    func testBlockedLibraryReadsHaveADeadlineAndBoundedConcurrency() async throws {
        let photo = try file("photo.jpg")
        let blocked = SDBlockedRead()
        let reader = SDLibraryReader(limit: 2, timeoutNanoseconds: 30_000_000, operation: { _, _ in
            await blocked.wait(); return "finished"
        })
        for _ in 0..<2 {
            do { _ = try await reader.digest(photo.photo, catalog: catalog); XCTFail("must time out") }
            catch { XCTAssertTrue(error.localizedDescription.contains("pendiente")) }
        }
        let start = Date()
        do { _ = try await reader.digest(photo.photo, catalog: catalog); XCTFail("must limit blocked workers") }
        catch { XCTAssertTrue(error.localizedDescription.contains("pendiente")) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        await blocked.release()
    }
    func testCopyPreservesBytesCreationDateAndNeverOverwrites() async throws {
        var original = try file("IMG_0001.jpg", bytes: "AAA")
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: original.photo.path)
        original.photo = try entry(original.photo.url)
        let day = SDFile.day(exif: nil, created: date)!.replacingOccurrences(of: "-", with: "/")
        let folder = destination.appendingPathComponent(day)
        _ = try file("IMG_0001.jpg", bytes: "BBB", in: folder)
        let result = try await SDImporter.run([original], source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(result.state, "complete"); XCTAssertEqual(result.completed, 1)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("IMG_0001.jpg")), "BBB")
        let copied = folder.appendingPathComponent("IMG_0001 (2).jpg")
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: original.photo.url))
        XCTAssertEqual(try copied.resourceValues(forKeys: [.creationDateKey]).creationDate?.timeIntervalSince1970 ?? 0, date.timeIntervalSince1970, accuracy: 1)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".luma-import-") })
    }
    func testRetryVerifiesExistingCopiesAndCrashBeforeSuccessRecord() async throws {
        let photo = try file("IMG_0002.jpg")
        let first = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(first.completed, 1)
        let digest = try SDFile.hash(photo.photo.url)
        let target = try await catalog.transferTarget(digest: digest, destination: destination.path)!
        try await catalog.saveTransfer(digest: digest, destination: destination.path, target: target, complete: false)
        let reopened = try Catalog(url: base.appendingPathComponent("Catalog.sqlite"))
        let retry = try await SDImporter.run([photo], source: source, destination: destination, catalog: reopened) { _ in }
        XCTAssertEqual(retry.skipped, 1); XCTAssertEqual(retry.completed, 0)
        XCTAssertEqual(try String(contentsOfFile: target), "photo-content")
    }
    func testCameraProtectedPhotoImportsWithoutUnlockingOriginal() async throws {
        let photo = try file("protected.jpg")
        XCTAssertEqual(chflags(photo.photo.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(photo.photo.path, 0) }
        let result = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(result.completed, 1); XCTAssertTrue(result.failures.isEmpty)
        var sourceInfo = stat(); XCTAssertEqual(lstat(photo.photo.path, &sourceInfo), 0)
        XCTAssertNotEqual(sourceInfo.st_flags & UInt32(UF_IMMUTABLE), 0)
        let digest = try SDFile.hash(photo.photo.url)
        let path = try await catalog.transferTarget(digest: digest, destination: destination.path)!
        try SDFile.verifyCopy(URL(fileURLWithPath: path), digest: digest)
        XCTAssertEqual(try URL(fileURLWithPath: path).resourceValues(forKeys: [.creationDateKey]).creationDate?.timeIntervalSince1970 ?? 0, photo.photo.createdAt ?? 0, accuracy: 1)
        XCTAssertFalse(try FileManager.default.subpathsOfDirectory(atPath: destination.path).contains { $0.contains(".luma-import-") })
    }
    func testMissingSuccessfulTargetCanBeImportedAgain() async throws {
        let photo = try file("photo.jpg")
        _ = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        let digest = try SDFile.hash(photo.photo.url)
        let target = try await catalog.transferTarget(digest: digest, destination: destination.path)!
        try FileManager.default.removeItem(atPath: target)
        let retry = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(retry.completed, 1); XCTAssertEqual(retry.skipped, 0)
    }
    func testCancellationKeepsCompletedCopiesAndResumeSkipsThem() async throws {
        let photos = try [file("a.jpg", bytes: "aaa"), file("b.jpg", bytes: "bbb")]
        let source = source!, destination = destination!, catalog = catalog!
        let task = Task {
            try await SDImporter.run(photos, source: source, destination: destination, catalog: catalog) { session in
                if session.completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let interrupted = try await task.value
        XCTAssertEqual(interrupted.completed, 1); XCTAssertEqual(interrupted.state, "cancelled")
        let retry = try await SDImporter.run(photos, source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(retry.completed, 1); XCTAssertEqual(retry.skipped, 1)
    }
    func testOutOfSpaceRejectsBeforeCopyAndSourceDestinationIsRejected() async throws {
        let photo = try file("a.jpg")
        do {
            _ = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog, availableBytes: 0) { _ in }
            XCTFail("must reject")
        } catch { XCTAssertTrue(error.localizedDescription.contains("espacio")) }
        XCTAssertThrowsError(try SDImporter.validateDestination(source, source: source, policy: catalog.exclusions))
        let files = try FileManager.default.contentsOfDirectory(atPath: destination.path); XCTAssertTrue(files.isEmpty)
    }
    func testExcludedDestinationAndSymlinkedDateDirectoryAreRejected() async throws {
        let photo = try file("photo.jpg")
        let day = SDFile.day(exif: nil, created: photo.photo.createdAt.map(Date.init(timeIntervalSince1970:)))!
        let year = String(day.prefix(4))
        try FileManager.default.createSymbolicLink(at: destination.appendingPathComponent(year), withDestinationURL: source)
        let result = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(result.failures.count, 1); XCTAssertEqual(result.completed, 0)
        _ = try await catalog.excludeFolder(at: destination)
        XCTAssertThrowsError(try SDImporter.validateDestination(destination, source: source, policy: catalog.exclusions))
    }
    func testMissingOrChangedOriginalNeverRecordsSuccess() async throws {
        var photo = try file("photo.jpg", bytes: "AAA")
        photo.digest = try SDFile.hash(photo.photo.url)
        try Data("BBB".utf8).write(to: photo.photo.url)
        let changed = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(changed.completed, 0); XCTAssertEqual(changed.failures.count, 1)
        try FileManager.default.removeItem(at: photo.photo.url)
        let missing = try await SDImporter.run([photo], source: source, destination: destination, catalog: catalog) { _ in }
        XCTAssertEqual(missing.completed, 0); XCTAssertEqual(missing.state, "partial")
        let sessions = try await catalog.sdSessions(); XCTAssertEqual(sessions.count, 2)
    }
    func testStagingRecoveryOnlyRemovesOwnFileIdentity() async throws {
        let own = try file(".luma-import-owned", in: destination)
        try await catalog.saveStaging(path: own.photo.path, destination: destination.path, identity: own.photo.identity)
        XCTAssertEqual(chflags(own.photo.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(own.photo.path, 0) }
        let replaced = try file(".luma-import-replaced", in: destination)
        try await catalog.saveStaging(path: replaced.photo.path, destination: destination.path, identity: "wrong-identity")
        try await SDImporter.cleanStaging(destination: destination, catalog: catalog)
        XCTAssertFalse(FileManager.default.fileExists(atPath: own.photo.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: replaced.photo.path))
    }
    func testComparisonWithFiftyThousandCatalogCandidates() async throws {
        let item = try file("photo.jpg", bytes: "new")
        let candidates = (0..<50_000).map { PhotoEntry(identity: "synthetic-\($0)", path: destination.path + "/\($0).jpg", size: 1000, modified: 1, arrival: 0) }
        let start = Date()
        let result = try await compare([item], library: candidates)
        XCTAssertEqual(result.first?.state, .new)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}
