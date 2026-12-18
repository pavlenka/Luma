import AppKit
import SwiftUI
import ImageIO
import CoreServices

@main struct SDImportHarness {
    @MainActor static func main() {
        let app = NSApplication.shared; app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); print("SD_IMPORT_HARNESS_OK"); exit(0) }
            catch { print("SD_IMPORT_HARNESS_FAILURE \(error)"); exit(1) }
        }
        app.run()
    }
    @MainActor static func require(_ value: Bool, _ label: String) throws { if !value { throw NSError(domain: label, code: 1) } }
    @MainActor static func wait(_ label: String, until condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try require(condition(), label)
    }
    @MainActor static func capture(_ window: NSWindow, to url: URL) throws {
        let view = window.contentView!; view.layoutSubtreeIfNeeded()
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
    @MainActor static func run() async throws {
        let preferenceKeys = ["sdImportFormat", "sdSearchLibrary"]
        let savedPreferences = preferenceKeys.map { UserDefaults.standard.object(forKey: $0) }
        for key in preferenceKeys { UserDefaults.standard.removeObject(forKey: key) }
        defer {
            for (key, value) in zip(preferenceKeys, savedPreferences) {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let base = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let source = base.appendingPathComponent("SD/DCIM/100LUMA"), card = base.appendingPathComponent("SD")
        let existing = base.appendingPathComponent("Biblioteca"), destination = base.appendingPathComponent("Importadas")
        for folder in [source, existing, destination] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for index in 0..<14 {
            let image = NSImage(size: NSSize(width: 900, height: 600))
            image.lockFocus()
            NSColor(calibratedHue: CGFloat(index) / 12, saturation: 0.35, brightness: 0.68, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 900, height: 600)).fill()
            NSColor.white.withAlphaComponent(0.4).setFill()
            NSBezierPath(ovalIn: NSRect(x: 80 + index * 28, y: 120, width: 380, height: 380)).fill()
            let title = "Luma · \(index + 1)" as NSString
            title.draw(at: NSPoint(x: 55, y: 45), withAttributes: [.font: NSFont.systemFont(ofSize: 40, weight: .medium), .foregroundColor: NSColor.white])
            image.unlockFocus()
            let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
            // Two synthetic stand-ins exercise extension-based RAW selection;
            // actual RAW decoding is checked separately on the physical card.
            let ext = index == 12 ? "NEF" : (index == 13 ? "CR3" : "png")
            let url = source.appendingPathComponent(String(format: "IMG_%04d", index + 1) + "." + ext)
            try rep.representation(using: .png, properties: [:])!.write(to: url)
        }
        try FileManager.default.copyItem(at: source.appendingPathComponent("IMG_0001.png"), to: existing.appendingPathComponent("Otra copia con otro nombre.png"))
        setenv("PHOTO_FOLDERS_DATA", base.appendingPathComponent("Data").path, 1)
        let pause = UserDefaults.standard.object(forKey: "preparationPaused")
        UserDefaults.standard.set(true, forKey: "preparationPaused")
        defer { if let pause { UserDefaults.standard.set(pause, forKey: "preparationPaused") } else { UserDefaults.standard.removeObject(forKey: "preparationPaused") } }
        let catalog = try Catalog(url: base.appendingPathComponent("Data/Catalogo.sqlite"))
        let bookmark = try existing.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let root = WatchedFolder(path: existing.path, bookmark: bookmark, cursor: FSEventsGetCurrentEventId(), volumeID: try existing.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? "", initialized: true)
        try await catalog.saveFolder(root)
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        let library = LibraryModel()
        try await wait("library ready", until: { !library.restoringAccess && !library.scanning && library.allEntries.count == 1 })
        let originalSelection = library.selectedID
        let model = library.devices
        let device = SDDevice(id: "test-card", name: "LUMACAM SD", url: card)
        model.useTestDevices([device]); model.useTestDestination(destination)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1220, height: 820), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("main"); window.title = "Luma · Prueba SD"
        window.contentView = NSHostingView(rootView: LibraryView(model: library))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        model.announcement = device
        try await Task.sleep(nanoseconds: 350_000_000)
        try capture(window, to: base.appendingPathComponent("01-aviso.png"))
        model.open(device)
        try await wait("card compared", until: { !model.scanning && !model.comparing && model.photos.count == 14 })
        print("SD_STATES \(model.photos.map { $0.photo.name + ":" + $0.state.rawValue + ":" + $0.detail }.joined(separator: " | "))")
        print("SD_LIBRARY_PROBLEMS \(library.rootProblems) scanning=\(library.scanning) restoring=\(library.restoringAccess)")
        try require(model.photos.filter { $0.state == .new }.count == 13, "thirteen new photos")
        try require(model.photos.filter { $0.state == .duplicate }.count == 1, "renamed duplicate")
        try require(model.marked.count == 13, "new photos marked")
        model.setFormat(.raw)
        try require(model.displayed.count == 2 && model.selectedPhotos.count == 2, "only RAW visible and importable")
        let raw = model.displayed[0]
        model.toggle(raw)
        model.preview = true
        model.setFormat(.nonRAW)
        try require(model.displayed.count == 12 && model.selectedPhotos.count == 11, "hidden RAW excluded from import")
        try require(model.selected?.isRAW == false, "preview follows format")
        try require(model.selectedBytes == model.selectedPhotos.reduce(0, { $0 + $1.photo.size }), "size follows format")
        model.filter = .duplicate
        try require(model.displayed.count == 1, "format combines with duplicate filter")
        model.filter = nil
        model.selectNew()
        model.setFormat(.raw)
        try require(model.selectedPhotos.count == 1 && !model.marked.contains(raw.id), "manual RAW choice survives other format selection")
        model.selectNew()
        model.setFormat(.all)
        try require(model.selectedPhotos.count == 13, "all restores both formats")
        model.setFormat(.nonRAW); model.preview = false
        try require(library.selectedID == originalSelection && library.allEntries.count == 1, "library untouched while browsing")
        library.trashSelected()
        try require(!library.trashing && library.pendingTrashCount == 0, "delete disabled on card")
        try await Task.sleep(nanoseconds: 800_000_000)
        try capture(window, to: base.appendingPathComponent("02-tarjeta.png"))
        let item = model.formatPhotos.first { $0.state == .new }!
        model.toggle(item); try require(model.selectedPhotos.count == 10, "checkbox deselection")
        model.toggle(item); try require(model.selectedPhotos.count == 11, "checkbox selection")
        model.selectedID = item.id; model.preview = true
        try await Task.sleep(nanoseconds: 500_000_000)
        try capture(window, to: base.appendingPathComponent("03-visor.png"))
        model.preview = false; model.startImport()
        try await wait("import complete", until: { !model.importing && model.session != nil })
        try require(model.session?.completed == 11 && model.session?.state == "complete", "eleven verified copies")
        try require(model.photos.filter { $0.isRAW }.allSatisfy { $0.state == .new }, "hidden RAW never imported")
        try await wait("catalog sees imports", until: { library.allEntries.count == 12 && !library.scanning })
        try require(library.allEntries.allSatisfy { !PathScope.contains(card.path, $0.path) }, "card never becomes catalog root")
        try await Task.sleep(nanoseconds: 300_000_000)
        try capture(window, to: base.appendingPathComponent("04-importadas.png"))
        model.backToLibrary(); try require(library.selectedID == originalSelection, "selection restored")
        model.open(device)
        try await wait("reinsert compared", until: { !model.scanning && !model.comparing && model.photos.count == 14 })
        try require(model.formatPhotos.allSatisfy { $0.state == .duplicate }, "reinsert imports nothing twice")
        try require(model.selectedPhotos.isEmpty, "no duplicate preselected")
        model.setFormat(.raw)
        try require(model.selectedPhotos.count == 2, "RAW still available after non-RAW import")
        try await Task.sleep(nanoseconds: 300_000_000)
        try capture(window, to: base.appendingPathComponent("07-solo-raw.png"))
        model.setFormat(.nonRAW)
        try await Task.sleep(nanoseconds: 300_000_000)
        try capture(window, to: base.appendingPathComponent("05-reinsercion.png"))
        window.setContentSize(NSSize(width: 850, height: 580))
        try await Task.sleep(nanoseconds: 300_000_000)
        try capture(window, to: base.appendingPathComponent("06-ventana-pequena.png"))
        model.selectAll()
        try require(model.selectedPhotos.count == 12, "select all includes known duplicates in chosen format")
        model.selectNone()
        try require(model.selectedPhotos.isEmpty, "select none clears chosen format")
        model.compare(); model.selectNone()
        try await wait("comparison after none", until: { !model.comparing })
        try require(model.selectedPhotos.isEmpty, "comparison respects select none")
        model.setSearchLibrary(false)
        model.open(device)
        try await wait("card without comparison", until: { !model.scanning && model.photos.count == 14 })
        try require(!model.comparing && model.photos.allSatisfy { $0.state == .unchecked && $0.digest == nil }, "disabled search skips card hashes and library lookup")
        try require(model.selectedPhotos.count == 12, "unchecked photos are importable")
        model.selectNone(); try require(model.selectedPhotos.isEmpty, "unchecked select none")
        model.selectAll(); try require(model.selectedPhotos.count == 12, "unchecked select all")
        let restored = SDLibraryModel(library: library, catalog: catalog)
        try require(restored.format == .nonRAW && !restored.searchLibrary, "format and library search survive model restart")
        model.setSearchLibrary(true)
        model.setSearchLibrary(false)
        try await Task.sleep(nanoseconds: 350_000_000)
        try require(!model.comparing && model.photos.allSatisfy { $0.state == .unchecked }, "cancelled comparison cannot replace unchecked state")
        try capture(window, to: base.appendingPathComponent("08-sin-busqueda.png"))
        model.setFormat(.raw); model.selectAll(); model.startImport()
        try await wait("unchecked import complete", until: { !model.importing && model.session != nil })
        try require(model.session?.completed == 2 && model.session?.state == "complete", "unchecked RAW copies still verified")
        model.setSearchLibrary(true)
        try await wait("reenabled comparison", until: { !model.comparing && !library.scanning && library.allEntries.count == 14 })
        model.compare()
        try await wait("final comparison", until: { !model.comparing })
        try require(model.photos.allSatisfy { $0.state == .duplicate }, "reenabling search finds imported copies")
        model.useTestDevices([]); model.backToLibrary()
        window.orderOut(nil)
    }
}
