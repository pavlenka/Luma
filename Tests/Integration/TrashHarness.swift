import Foundation
import AppKit
import SwiftUI
import CoreServices
import SQLite3

actor TrashGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var starts: [String] = []
    private(set) var maximumActive = 0
    private var active = 0
    func send(_ photo: PhotoEntry, roots: [String]) async throws {
        active += 1; maximumActive = max(maximumActive, active); starts.append(photo.name)
        defer { active -= 1 }
        await withCheckedContinuation { waiter = $0 }
        if photo.name == "deny.png" { throw CocoaError(.fileWriteNoPermission) }
        try await TrashFileOperation.send(photo, roots: roots)
    }
    func release() { waiter?.resume(); waiter = nil }
    var started: Int { starts.count }
}

@main struct TrashHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); print("TRASH_HARNESS_SUCCESS"); exit(0) }
            catch { print("TRASH_HARNESS_FAILURE \(error)"); exit(1) }
        }
        app.run()
    }
    @MainActor static func require(_ result: Bool, _ label: String) throws {
        if !result { throw NSError(domain: label, code: 1) }
    }
    @MainActor static func wait(_ label: String, until condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while !condition() && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try require(condition(), label)
    }
    @MainActor static func run() async throws {
        let base = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let data = base.appendingPathComponent("Data")
        let files = base.appendingPathComponent("Photos")
        try FileManager.default.createDirectory(at: files.appendingPathComponent("Single"), withIntermediateDirectories: true)
        setenv("PHOTO_FOLDERS_DATA", data.path, 1)
        let previousPause = UserDefaults.standard.object(forKey: "preparationPaused")
        UserDefaults.standard.set(true, forKey: "preparationPaused")
        defer { if let previousPause { UserDefaults.standard.set(previousPause, forKey: "preparationPaused") } else { UserDefaults.standard.removeObject(forKey: "preparationPaused") } }
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp1sAAAAASUVORK5CYII=")!
        for name in ["first.png", "second.png", "third.png", "deny.png", "replace.png", "catalog.png", "Single/only.png"] { try png.write(to: files.appendingPathComponent(name)) }
        let catalog = try Catalog(url: data.appendingPathComponent("Catalogo.sqlite"))
        let bookmark = try files.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let root = WatchedFolder(path: files.path, bookmark: bookmark, cursor: FSEventsGetCurrentEventId(), volumeID: try files.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? "", initialized: true)
        try await catalog.saveFolder(root)
        let scanner = FolderScanner(catalog: catalog)
        _ = try await scanner.scan(root: root, scope: root.path)
        let nestedURL = files.appendingPathComponent("Single")
        let nestedBookmark = try nestedURL.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let overlapping = WatchedFolder(path: nestedURL.path, bookmark: nestedBookmark, cursor: root.cursor, volumeID: root.volumeID, initialized: true)
        try await catalog.saveFolder(overlapping)
        _ = try await scanner.scan(root: overlapping, scope: overlapping.path)
        // A warm 50,000-photo catalog without decoding 50,000 originals.
        let visual = ProcessInfo.processInfo.environment["LUMA_TRASH_VISUAL"] == "1"
        let syntheticCount = visual ? 0 : 50_000
        let synthetic = (0..<syntheticCount).map { PhotoEntry(identity: "synthetic-\($0)", path: files.path + "/Cached/\($0).png", size: 100, modified: 1, arrival: 1, createdAt: 1) }
        try await catalog.ingest(synthetic, rootID: root.id, generation: "fixture")
        let gate = TrashGate()
        let model = LibraryModel(trashOperation: { photo, roots in
            if visual {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                try await TrashFileOperation.send(photo, roots: roots)
            } else { try await gate.send(photo, roots: roots) }
        })
        do { try await wait("bootstrap") { !model.restoringAccess && model.entries.count == syntheticCount + 7 } }
        catch {
            print("TRASH_BOOTSTRAP_DIAGNOSTIC entries=\(model.entries.count) all=\(model.allEntries.count) restoring=\(model.restoringAccess) scanning=\(model.scanning) status=\(model.status) error=\(model.errorMessage ?? "none") roots=\(model.rootProblems)")
            throw error
        }
        func photo(_ name: String) throws -> PhotoEntry {
            guard let p = model.allEntries.first(where: { $0.path == files.appendingPathComponent(name).path }) else { throw NSError(domain: "missing-\(name)", code: 2) }
            return p
        }
        let window = NSWindow(contentRect: NSRect(x: 90, y: 100, width: 1100, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("main")
        window.title = "Luma — prueba de borrado"
        window.contentView = NSHostingView(rootView: LibraryView(model: model))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        let delegate = AppDelegate()
        delegate.library = model
        delegate.reopenMainWindow = { window.makeKeyAndOrderFront(nil) }
        if visual {
            NSApp.delegate = delegate
            model.onTrashQueueDrained = { delegate.finishTrashQuit() }
            print("TRASH_VISUAL_READY"); fflush(stdout)
            while true { try await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        let first = try photo("first.png"), second = try photo("second.png")
        model.select(first.id)
        _ = try await ImagePipeline.shared.image(for: second, pixels: 1800, priority: 3)
        let before = ProcessInfo.processInfo.systemUptime
        model.trashConfirmed(first)
        let latency = (ProcessInfo.processInfo.systemUptime - before) * 1000
        print("TRASH_UI_LATENCY_MS \(latency) catalog=50007")
        try require(latency < 150 && !model.entries.contains(where: { $0.id == first.id }), "instant-hide-large-library")
        try require(model.pendingTrashCount == 1 && model.selectedID != first.id, "advance-before-filesystem")
        try require(FileManager.default.fileExists(atPath: first.path), "physical-file-still-waiting")
        try await wait("worker-start") { model.activeTrashID == first.id }
        model.select(second.id); model.trashConfirmed(second); model.trashConfirmed(second)
        try require(model.pendingTrashCount == 2, "queue-deduplicates-and-allows-next")
        try require(model.folders.first(where: { $0.id == root.path })?.count == model.entries.count, "pending-folder-counts")
        try require(model.hasPendingTrash(in: root.path), "root-is-protected")
        model.removeRoot(root.id)
        await model.changeExclusion(path: root.path, including: nil)
        try require(model.roots.count == 2 && model.excludedFolders.isEmpty, "pending-root-cannot-change")
        model.rescan()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try require(!model.entries.contains(where: { $0.id == first.id || $0.id == second.id }), "scan-cannot-resurrect-pending")
        try require(await gate.started == 1, "serial-filesystem-work")
        try require(delegate.applicationShouldTerminate(NSApp) == .terminateCancel && model.showingTrashQuit, "command-q-prompts")
        model.cancelTrashQuit()
        try require(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp) && model.showingTrashQuit, "last-window-prompts")
        model.cancelTrashQuit()
        let selected = model.selectedID
        var quitCount = 0
        model.onTrashQueueDrained = { quitCount += 1 }
        model.waitForTrashBeforeQuitting(cancelQueued: false)
        try require(model.waitingToQuit && quitCount == 0, "wait-does-not-quit-early")
        model.cancelTrashQuit()
        try require(!model.waitingToQuit, "continue-in-luma")
        model.waitForTrashBeforeQuitting(cancelQueued: true)
        try require(model.pendingTrashCount == 1 && model.entries.contains(where: { $0.id == second.id }), "cancel-only-queued")
        try require(model.selectedID == selected && quitCount == 0, "cancel-keeps-selection-and-active")
        await gate.release()
        try await wait("first-completed") { model.pendingTrashCount == 0 }
        try require(quitCount == 1 && !FileManager.default.fileExists(atPath: first.path), "quit-after-active-completion")
        try require(FileManager.default.fileExists(atPath: second.path), "cancelled-original-preserved")
        model.cancelTrashQuit()
        // Failure must restore the photo without moving the current selection.
        let denied = try photo("deny.png")
        model.select(denied.id); model.trashConfirmed(denied)
        try await wait("denied-start") { model.activeTrashID == denied.id }
        model.select(second.id)
        await gate.release()
        try await wait("denied-finished") { model.pendingTrashCount == 0 }
        try require(model.entries.contains(where: { $0.id == denied.id }) && model.selectedID == second.id && model.trashNotice != nil && model.errorMessage == nil, "nonmodal-failure-restores-without-jump")
        // Replacing a queued original must never trash the replacement.
        let replaced = try photo("replace.png")
        model.select(replaced.id); model.trashConfirmed(replaced)
        try await wait("replacement-start") { model.activeTrashID == replaced.id }
        try FileManager.default.moveItem(at: replaced.url, to: base.appendingPathComponent("original-replace.png"))
        try png.write(to: replaced.url)
        await gate.release()
        try await wait("replacement-finished") { model.pendingTrashCount == 0 }
        try require(FileManager.default.fileExists(atPath: replaced.path), "replacement-not-deleted")
        try require(model.entries.first(where: { $0.id == replaced.id })?.identity != replaced.identity, "replacement-metadata-restored")
        // Inject a catalog write failure AFTER the physical move. Retrying must
        // reconcile metadata only, never repeat the filesystem operation.
        let catalogPhoto = try photo("catalog.png")
        var db: OpaquePointer?
        try require(sqlite3_open(data.appendingPathComponent("Catalogo.sqlite").path, &db) == SQLITE_OK, "open-trigger-db")
        sqlite3_busy_timeout(db, 5000)
        defer { sqlite3_exec(db, "DROP TRIGGER IF EXISTS fail_trash_test", nil, nil, nil); sqlite3_close(db) }
        let trigger = "CREATE TRIGGER fail_trash_test BEFORE DELETE ON membership WHEN OLD.photo='\(catalogPhoto.id)' BEGIN SELECT RAISE(FAIL,'injected catalog failure'); END;"
        try require(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK, "create-failure-trigger: " + String(cString: sqlite3_errmsg(db)))
        let startsBeforeFailure = await gate.started
        model.select(catalogPhoto.id); model.trashConfirmed(catalogPhoto)
        try await wait("catalog-failure-start") { model.activeTrashID == catalogPhoto.id }
        await gate.release()
        try await wait("catalog-failure-completed") { model.pendingTrashCount == 0 }
        try require(!FileManager.default.fileExists(atPath: catalogPhoto.path) && !model.entries.contains(where: { $0.id == catalogPhoto.id }), "catalog-failure-stays-hidden")
        try require(model.trashNotice?.contains("catálogo") == true, "catalog-failure-notice")
        try require(sqlite3_exec(db, "DROP TRIGGER fail_trash_test", nil, nil, nil) == SQLITE_OK, "drop-failure-trigger")
        model.rescan()
        let reconcileDeadline = ProcessInfo.processInfo.systemUptime + 10
        while try await catalog.photos().contains(where: { $0.id == catalogPhoto.id }) && ProcessInfo.processInfo.systemUptime < reconcileDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try require(!(try await catalog.photos()).contains(where: { $0.id == catalogPhoto.id }), "catalog-reconciled")
        try require(await gate.started == startsBeforeFailure + 1, "catalog-failure-never-retrashes")
        // Last and only item, both presentation modes, and a retained empty folder.
        model.grid = true; model.selectFolder(files.appendingPathComponent("Single").path)
        let only = try photo("Single/only.png")
        model.select(only.id); model.trashConfirmed(only)
        try require(model.entries.isEmpty && model.selectedID == nil, "only-photo-empty-state")
        try await wait("only-start") { model.activeTrashID == only.id }
        await gate.release()
        try await wait("only-finished") { model.pendingTrashCount == 0 }
        try require(FileManager.default.fileExists(atPath: only.folder), "empty-folder-preserved")
        try require(!(try await catalog.photos()).contains(where: { $0.id == only.id }), "trash-removes-all-overlapping-memberships")
        model.grid = false; model.selectFolder(nil)
        let last = model.entries.last!, previous = model.entries[model.entries.count - 2]
        model.select(last.id); model.trashConfirmed(last)
        try require(model.selectedID == previous.id, "last-selects-previous")
        model.cancelQueuedTrash()
        try require(model.pendingTrashCount == 0, "cancel-before-worker-start")
        // Two successful queued operations must both complete and stay absent.
        model.select(second.id); model.trashConfirmed(second)
        let third = try photo("third.png")
        model.select(third.id); model.trashConfirmed(third)
        try await wait("second-start") { model.activeTrashID == second.id }
        await gate.release()
        try await wait("third-start") { model.activeTrashID == third.id }
        await gate.release()
        try await wait("queue-drained") { model.pendingTrashCount == 0 }
        try require(await gate.maximumActive == 1, "single-active-operation")
        try require(!model.entries.contains(where: { [first.id, second.id, third.id].contains($0.id) }), "successful-removals-stay-hidden")
        try require(delegate.applicationShouldTerminate(NSApp) == .terminateNow, "empty-queue-can-quit")
        let reopenedCatalog = try Catalog(url: data.appendingPathComponent("Catalogo.sqlite"))
        let reopened = try await reopenedCatalog.photos()
        try require(reopened.contains(where: { $0.id == denied.id }) && !reopened.contains(where: { $0.id == second.id }), "reopen-keeps-failed-and-removes-success")
        print("TRASH_SCENARIOS instant,serial,duplicate,refresh,cancel,quit,failure,replacement,last,only,reopen=passed")
    }
}
