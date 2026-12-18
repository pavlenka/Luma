import AppKit
import SwiftUI
import CoreServices
import ImageIO

@main struct FullscreenHarness {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); print("FULLSCREEN_HARNESS_OK"); exit(0) }
            catch { print("FULLSCREEN_HARNESS_ERROR \(error)"); exit(1) }
        }
        app.run()
    }
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw NSError(domain: message, code: 1) }
        print("PASS \(message)")
    }
    @MainActor static func settle() async throws { try await Task.sleep(nanoseconds: 120_000_000) }
    @MainActor static func key(_ code: UInt16, _ chars: String, modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false) {
        guard let window = NSApp.keyWindow else {
            print("FULLSCREEN_HARNESS_ERROR no-key-window-before-key-\(code)"); exit(2)
        }
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: repeatKey, keyCode: code)!
        NSApp.sendEvent(event)
    }
    @MainActor static func waitForImage(_ controller: PhotoFullscreenController) async throws {
        let end = ProcessInfo.processInfo.systemUptime + 10
        while ProcessInfo.processInfo.systemUptime < end {
            if let contents = controller.canvas?.layer?.sublayers?.first?.contents, (contents as! CGImage).width > 384 { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw NSError(domain: "image-timeout", code: 1)
    }
    @MainActor static func capture(_ window: NSWindow, _ url: URL) throws {
        let view = window.contentView!
        view.layoutSubtreeIfNeeded()
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
    @MainActor static func run() async throws {
        let base = URL(fileURLWithPath: CommandLine.arguments[1])
        let photos = base.appendingPathComponent("Photos")
        let empty = photos.appendingPathComponent("Empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        setenv("PHOTO_FOLDERS_DATA", base.appendingPathComponent("Data").path, 1)
        UserDefaults.standard.set(true, forKey: "preparationPaused")
        for (index, size) in [NSSize(width: 6000, height: 4000), NSSize(width: 4000, height: 6000), NSSize(width: 6000, height: 1500), NSSize(width: 80, height: 50)].enumerated() {
            let image = NSImage(size: size)
            image.lockFocus()
            for band in 0..<6 {
                NSColor(calibratedHue: CGFloat(band) / 6, saturation: 0.65, brightness: 0.8, alpha: 1).setFill()
                NSRect(x: 0, y: CGFloat(band) * size.height / 6, width: size.width, height: size.height / 6).fill()
            }
            if index < 3 {
                ("PHOTO \(index + 1)" as NSString).draw(at: NSPoint(x: size.width * 0.25, y: size.height * 0.48), withAttributes: [.font: NSFont.systemFont(ofSize: size.width / 12), .foregroundColor: NSColor.white])
            }
            image.unlockFocus()
            let file = photos.appendingPathComponent("photo-\(index).png")
            let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
            try bitmap.representation(using: .png, properties: [:])!.write(to: file)
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: Double(1_700_000_000 - index * 60))], ofItemAtPath: file.path)
        }
        let catalog = try Catalog(url: base.appendingPathComponent("Data/Catalogo.sqlite"))
        let bookmark = try photos.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let root = WatchedFolder(path: photos.path, bookmark: bookmark, cursor: FSEventsGetCurrentEventId(), volumeID: "", initialized: true)
        try await catalog.saveFolder(root)
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        _ = try await catalog.drainChanges()
        let model = LibraryModel()
        let source = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1100, height: 760), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        source.isReleasedWhenClosed = false
        source.collectionBehavior = [.fullScreenPrimary]
        source.identifier = NSUserInterfaceItemIdentifier("main")
        source.title = "Luma — prueba de pantalla completa"
        source.contentView = NSHostingView(rootView: LibraryView(model: model))
        source.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        let bootDeadline = ProcessInfo.processInfo.systemUptime + 15
        while model.restoringAccess && ProcessInfo.processInfo.systemUptime < bootDeadline { try await settle() }
        try require(model.entries.count == 4, "isolated-catalog")
        for _ in 0..<40 {
            if source.isKeyWindow { break }
            source.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            try await settle()
        }
        try require(source.isKeyWindow, "initial-window-activated")
        let initialFrame = source.frame
        let initialPresentation = NSApp.presentationOptions
        let controller = model.fullScreenViewer
        key(3, "f"); try await settle()
        try require(model.photoFullscreen && controller.window?.isKeyWindow == true, "F-opens-viewer")
        try require(controller.window?.frame == source.screen?.frame, "covers-current-screen")
        try require(NSApp.presentationOptions.contains(.autoHideDock) && NSApp.presentationOptions.contains(.autoHideMenuBar), "system-chrome-hidden")
        try await waitForImage(controller)
        try require(controller.mode == .height && abs(controller.canvas!.displayedImageFrame.height - controller.canvas!.bounds.height) < 1, "first-F-fits-height")
        try capture(controller.window!, base.appendingPathComponent("04-height.png"))
        key(3, "f", repeatKey: true)
        try require(controller.mode == .height, "holding-F-does-not-cycle")
        key(3, "f"); try await settle(); try await waitForImage(controller)
        let native = controller.canvas!.layer!.sublayers!.first!.contents as! CGImage
        let originalSource = CGImageSourceCreateWithURL(model.selected!.url as CFURL, nil)!
        let properties = CGImageSourceCopyPropertiesAtIndex(originalSource, 0, nil)! as NSDictionary
        try require(native.width == (properties[kCGImagePropertyPixelWidth] as! NSNumber).intValue && native.height == (properties[kCGImagePropertyPixelHeight] as! NSNumber).intValue, "second-F-decodes-original-pixels")
        let actual = controller.canvas!.displayedImageFrame
        let scale = controller.window!.backingScaleFactor
        try require(controller.mode == .actualPixels && abs(actual.width * scale - CGFloat(native.width)) < 0.1 && abs(actual.height * scale - CGFloat(native.height)) < 0.1, "one-image-pixel-per-display-pixel")
        try require(abs(actual.minX * scale - (actual.minX * scale).rounded()) < 0.01, "native-pixels-aligned-to-display")
        try capture(controller.window!, base.appendingPathComponent("05-native-pixels.png"))
        key(124, "\u{F703}"); try await settle()
        try require(controller.mode == .actualPixels && model.selectionIndex == 1, "navigation-preserves-mode")
        key(123, "\u{F702}"); key(3, "f"); try await settle(); try await waitForImage(controller)
        try require(abs(controller.canvas!.displayedImageFrame.width - controller.canvas!.bounds.width) < 0.1, "landscape-fills-width")
        let backingWidth = controller.window!.backingScaleFactor * controller.canvas!.bounds.width
        let decoded = controller.canvas!.layer!.sublayers!.first!.contents as! CGImage
        try require(CGFloat(decoded.width) >= min(backingWidth - 2, 6000), "retina-resolution")
        try capture(controller.window!, base.appendingPathComponent("01-landscape.png"))
        try require(controller.mode == .width, "third-F-fits-width")
        key(3, "f"); try await settle()
        try require(!model.photoFullscreen && source.isKeyWindow, "fourth-F-exits")
        key(3, "f"); try await settle()
        try require(controller.mode == .height, "reentry-starts-at-height")
        key(53, "\u{1b}"); try await settle()
        try require(!model.photoFullscreen, "Escape-exits-height")
        key(3, "f"); key(3, "f"); key(53, "\u{1b}"); try await settle()
        try require(!model.photoFullscreen, "Escape-exits-native-during-load")
        key(3, "f"); key(3, "f"); key(3, "f"); try await settle(); try await waitForImage(controller)
        key(124, "\u{F703}"); try await settle(); try await waitForImage(controller)
        try require(model.selectionIndex == 1, "right-selects-next-once")
        let canvas = controller.canvas!
        let originalFrame = canvas.displayedImageFrame
        try require(originalFrame.height > canvas.bounds.height && abs(originalFrame.midY - canvas.bounds.midY) < 1, "portrait-starts-centered")
        let point = NSPoint(x: 300, y: 300)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: controller.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        canvas.mouseDown(with: down)
        let drag = NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 800, y: 20000), modifierFlags: [], timestamp: 1, windowNumber: controller.window!.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        canvas.mouseDragged(with: drag)
        try require(abs(canvas.displayedImageFrame.minY) < 1 && abs(canvas.displayedImageFrame.minX) < 1, "portrait-drag-clamps-at-bottom-and-no-horizontal-pan")
        try capture(controller.window!, base.appendingPathComponent("02-portrait-bottom.png"))
        let opposite = NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 800, y: -20000), modifierFlags: [], timestamp: 2, windowNumber: controller.window!.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!
        canvas.mouseDragged(with: opposite)
        try require(abs(canvas.displayedImageFrame.maxY - canvas.bounds.height) < 1, "portrait-drag-clamps-at-top")
        key(51, "\u{7f}"); key(5, "g", modifiers: .command); key(18, "1", modifiers: .command)
        try require(!model.trashing && !model.grid && model.selectionIndex == 1, "library-edit-shortcuts-blocked")
        key(124, "\u{F703}"); try await settle(); try await waitForImage(controller)
        try require(controller.canvas!.displayedImageFrame.height < controller.canvas!.bounds.height, "panorama-has-black-above-and-below")
        try capture(controller.window!, base.appendingPathComponent("03-panorama.png"))
        key(124, "\u{F703}"); try await settle()
        try require(model.selectionIndex == 3, "small-photo-selected")
        try require(abs(controller.canvas!.displayedImageFrame.width - controller.canvas!.bounds.width) < 1, "small-photo-upscaled")
        key(124, "\u{F703}"); try require(model.selectionIndex == 3, "last-photo-does-not-wrap")
        key(123, "\u{F702}"); key(123, "\u{F702}"); key(123, "\u{F702}"); key(123, "\u{F702}")
        try require(model.selectionIndex == 0, "first-photo-does-not-wrap")
        key(53, "\u{1b}"); try await settle()
        try require(!model.photoFullscreen && source.isKeyWindow && source.frame == initialFrame && !model.grid, "Escape-restores-viewer-window")
        try require(NSApp.presentationOptions == initialPresentation, "presentation-restored")
        model.grid = true; try await settle()
        key(3, "f"); try await settle(); key(124, "\u{F703}"); key(3, "f"); key(3, "f"); key(3, "f"); try await settle()
        try require(!model.photoFullscreen && model.grid && model.selectionIndex == 1, "F-toggle-restores-grid-and-new-selection")
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 30))
        source.contentView!.addSubview(field); source.makeFirstResponder(field)
        key(3, "f"); try await settle()
        try require(!model.photoFullscreen && field.stringValue == "f", "F-types-in-text-field")
        source.makeFirstResponder(source.contentView); field.removeFromSuperview()
        model.showingPhotoPath = true; try await settle(); key(3, "f")
        try require(!model.photoFullscreen, "F-does-not-open-over-sheet")
        model.showingPhotoPath = false; try await settle()
        source.makeKeyAndOrderFront(nil)
        key(3, "f"); key(53, "\u{1b}"); try await settle()
        try require(!model.photoFullscreen && controller.canvas == nil, "Escape-during-load")
        key(3, "f"); try await settle(); model.showingTrashQuit = true; try await settle()
        try require(!model.photoFullscreen, "quit-sheet-is-not-hidden-behind-photo")
        model.showingTrashQuit = false; try await settle(); source.makeKeyAndOrderFront(nil)
        key(3, "f"); try await settle(); model.selectFolder(empty.path); try await settle()
        try require(!model.photoFullscreen, "empty-selection-closes-viewer")
        key(3, "f"); try require(!model.photoFullscreen, "empty-selection-cannot-open")
        model.selectFolder(nil); try await settle()
        // Exercise entry from a native macOS full-screen Space, not just a maximized window.
        source.toggleFullScreen(nil)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try require(source.styleMask.contains(.fullScreen), "native-fullscreen-entered")
        let nativePresentation = NSApp.presentationOptions
        key(3, "f"); try await settle()
        try require(controller.window?.isKeyWindow == true, "photo-viewer-over-native-fullscreen")
        key(53, "\u{1b}"); try await settle()
        try require(source.styleMask.contains(.fullScreen) && source.isKeyWindow, "native-fullscreen-preserved-on-exit")
        try require(NSApp.presentationOptions == nativePresentation, "native-presentation-restored")
        source.toggleFullScreen(nil)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        source.close()
    }
}
