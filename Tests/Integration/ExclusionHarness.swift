import Foundation
import AppKit
import SwiftUI
import CoreServices

@main struct ExclusionHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); print("EXCLUSION_HARNESS_OK"); exit(0) }
            catch { print("EXCLUSION_HARNESS_ERROR \(error)"); exit(1) }
        }
        app.run()
    }
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: message, code: 1) }
    }
    @MainActor static func capture(_ window: NSWindow, to url: URL) throws {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw NSError(domain: "capture", code: 1) }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw NSError(domain: "png", code: 1) }
        try png.write(to: url)
    }
    @MainActor static func run() async throws {
        let base = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let data = base.appendingPathComponent("Data")
        let files = base.appendingPathComponent("Home de prueba")
        let screenshots = base.appendingPathComponent("Screenshots")
        try FileManager.default.createDirectory(at: screenshots, withIntermediateDirectories: true)
        setenv("PHOTO_FOLDERS_DATA", data.path, 1)
        UserDefaults.standard.set(true, forKey: "preparationPaused")
        for (path, title, color) in [("Familia/paisaje.png", "Familia", NSColor.systemTeal), ("Privadas/retrato.png", "Privadas", NSColor.systemOrange), ("Privadas/Documentos/archivo.png", "Documentos", NSColor.systemIndigo)] {
            let url = files.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let image = NSImage(size: NSSize(width: 1800, height: 1200))
            image.lockFocus()
            color.setFill(); NSRect(x: 0, y: 0, width: 1800, height: 1200).fill()
            NSColor.white.withAlphaComponent(0.15).setFill()
            NSBezierPath(ovalIn: NSRect(x: 700, y: 350, width: 800, height: 800)).fill()
            (title as NSString).draw(at: NSPoint(x: 120, y: 160), withAttributes: [.font: NSFont.systemFont(ofSize: 100, weight: .medium), .foregroundColor: NSColor.white])
            image.unlockFocus()
            let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
            try bitmap.representation(using: .png, properties: [:])!.write(to: url)
        }
        try FileManager.default.createDirectory(at: files.appendingPathComponent("Vacía/Subcarpeta"), withIntermediateDirectories: true)
        let catalog = try Catalog(url: data.appendingPathComponent("Catalogo.sqlite"))
        let bookmark = try files.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let root = WatchedFolder(path: files.path, bookmark: bookmark, cursor: FSEventsGetCurrentEventId(), volumeID: try files.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? "", initialized: true)
        try await catalog.saveFolder(root)
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        _ = try await catalog.drainChanges()
        let originalPhotos = try await catalog.photos()
        let model = LibraryModel()
        model.goToPhoto(files.appendingPathComponent("Privadas/retrato.png").path)
        model.goToPhoto(files.appendingPathComponent("Familia/paisaje.png").path)
        let window = NSWindow(contentRect: NSRect(x: 70, y: 80, width: 1100, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Luma — pruebas de exclusión"
        window.identifier = NSUserInterfaceItemIdentifier("main")
        window.contentView = NSHostingView(rootView: LibraryView(model: model))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        while model.restoringAccess { try await Task.sleep(nanoseconds: 20_000_000) }
        try require(model.allEntries.count == 3 && model.errorMessage == nil, "bootstrap")
        try require(model.folders.first?.children?.contains { $0.title == "Vacía" } == true, "empty-folder-still-watched")
        try require(model.visibleFolders.first?.visibleChildren?.contains { $0.title == "Vacía" } == false, "empty-folder-hidden")
        try require(model.visibleFolders.first?.visibleChildren?.contains { $0.title == "Privadas" } == true, "nonempty-folder-visible")
        try require(model.selected?.path == files.appendingPathComponent("Familia/paisaje.png").path, "latest-bootstrap-path")
        let privatePath = files.appendingPathComponent("Privadas").path
        model.selectFolder(privatePath)
        model.grid = true
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.writeObjects([files.appendingPathComponent("Familia/paisaje.png") as NSURL])
        model.pastePhotoPath(from: pasteboard)
        try require(model.selectedFolder == nil && !model.grid && model.selected?.path.contains("Familia") == true, "finder-paste-navigation")
        let previousID = model.selectedID
        let previousRoots = model.roots.count
        for input in ["/tmp/outside.jpg", "/tmp/a.jpg\n/tmp/b.jpg", "invalid"] {
            model.goToPhoto(input)
            try require(model.notice != nil && model.selectedID == previousID && model.roots.count == previousRoots, "invalid-path-preserves-selection")
        }
        pasteboard.clearContents()
        pasteboard.writeObjects([files.appendingPathComponent("Familia/paisaje.png") as NSURL, files.appendingPathComponent("Privadas/retrato.png") as NSURL])
        model.pastePhotoPath(from: pasteboard)
        try require(model.notice != nil && model.selectedID == previousID, "multiple-finder-files")
        pasteboard.releaseGlobally()
        model.notice = nil
        model.selectFolder(privatePath)
        for photo in originalPhotos { _ = try await ImagePipeline.shared.image(for: photo) }
        try await Task.sleep(nanoseconds: 400_000_000)
        try capture(window, to: screenshots.appendingPathComponent("01-before.png"))
        // A legacy historical thumbnail cannot be mapped to an ID and must be removed too.
        let legacy = data.appendingPathComponent("Miniaturas-v2")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: legacy.appendingPathComponent("historical.png"))
        let selected = model.selected!
        // Metadata can describe an older location when a cached photo has moved.
        try "/previous/location.png".write(to: data.appendingPathComponent("Miniaturas-v3/" + selected.id + "/path.txt"), atomically: true, encoding: .utf8)
        let publicPhoto = originalPhotos.first { $0.path.contains("Familia") }!
        let olderPublicRequest = Task { try await ImagePipeline.shared.image(for: publicPhoto, pixels: 1700) }
        let pending = Task { try await ImagePipeline.shared.image(for: selected, pixels: 5000) }
        await model.changeExclusion(path: privatePath, including: nil)
        _ = try? await pending.value
        _ = try? await olderPublicRequest.value
        _ = try await ImagePipeline.shared.image(for: publicPhoto, pixels: 1700)
        try await Task.sleep(nanoseconds: 300_000_000)
        try require(model.errorMessage == nil, "exclude-error: \(model.errorMessage ?? "")")
        try require(model.selectedFolder == nil && model.allEntries.count == 1 && model.entries.count == 1, "visibility-and-selection")
        try require(model.selected?.path.contains("Familia") == true, "remaining-selected")
        try require(model.excludedFolders.count == 1, "exclusion-list")
        let publicSelection = model.selectedID
        model.goToPhoto(privatePath + "/retrato.png")
        try require(model.selectedID == publicSelection && model.notice?.contains("excluida") == true, "excluded-path-navigation")
        model.notice = nil
        try require(!FileManager.default.fileExists(atPath: legacy.path), "legacy-cache")
        for photo in originalPhotos where photo.path.hasPrefix(privatePath + "/") {
            try require(!FileManager.default.fileExists(atPath: data.appendingPathComponent("Miniaturas-v3/" + photo.id).path), "private-cache-remains")
            try require(FileManager.default.fileExists(atPath: photo.path), "original-removed")
            do { _ = try await ImagePipeline.shared.image(for: photo); throw NSError(domain: "excluded-decode", code: 1) }
            catch is CancellationError {}
        }
        let publicID = originalPhotos.first { $0.path.contains("Familia") }!.id
        try require(FileManager.default.fileExists(atPath: data.appendingPathComponent("Miniaturas-v3/" + publicID).path), "public-cache-removed")
        try capture(window, to: screenshots.appendingPathComponent("02-excluded.png"))
        model.showingExclusions = true
        try await Task.sleep(nanoseconds: 400_000_000)
        guard let sheet = window.attachedSheet else { throw NSError(domain: "missing-sheet", code: 1) }
        try capture(sheet, to: screenshots.appendingPathComponent("03-exclusion-list.png"))
        model.showingExclusions = false
        try await Task.sleep(nanoseconds: 300_000_000)
        let excluded = model.excludedFolders[0]
        await model.changeExclusion(path: excluded.path, including: excluded.id)
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while model.allEntries.count != 3 && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try require(model.allEntries.count == 3 && model.excludedFolders.isEmpty, "restore")
        model.grid = true
        try await Task.sleep(nanoseconds: 400_000_000)
        try capture(window, to: screenshots.appendingPathComponent("04-restored.png"))
        model.rootProblems[root.id] = "Simulated inaccessible subtree"
        await model.changeExclusion(path: root.path, including: nil)
        try require(model.folders.isEmpty && model.entries.isEmpty && model.rootProblems.isEmpty, "excluded-root-state")
        let rootExclusion = model.excludedFolders[0]
        await model.changeExclusion(path: rootExclusion.path, including: rootExclusion.id)
        let restoredDeadline = ProcessInfo.processInfo.systemUptime + 10
        while model.allEntries.count != 3 && ProcessInfo.processInfo.systemUptime < restoredDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try require(model.allEntries.count == 3 && model.excludedFolders.isEmpty, "restore-root")
        print("Validated UI, catalog, selection, historical/current caches, stale cache locations, in-flight decode, unaffected image requests, root/subtree restoration, and unchanged originals")
    }
}
