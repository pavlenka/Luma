import Foundation
import AppKit
import SwiftUI
import ImageIO
import CoreServices

@main struct MetadataSelectionHarness {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); print("METADATA_SELECTION_OK"); exit(0) }
            catch { print("METADATA_SELECTION_FAILED \(error)"); exit(1) }
        }
        NSApp.run()
    }
    static func require(_ condition: Bool, _ label: String) throws {
        if !condition { throw NSError(domain: label, code: 1) }
    }
    @MainActor static func wait(_ label: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try require(condition(), label)
    }
    @MainActor static func key(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) async throws {
        let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })!
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        try await wait("keyboard-window") { window.isKeyWindow }
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
    }
    @MainActor static func collection(in view: NSView) -> ResizingCollection? {
        if let result = view as? ResizingCollection { return result }
        return view.subviews.compactMap { collection(in: $0) }.first
    }
    @MainActor static func click(_ index: Int, in collection: ResizingCollection, modifiers: NSEvent.ModifierFlags = []) {
        let frame = collection.layoutAttributesForItem(at: IndexPath(item: index, section: 0))!.frame
        let point = collection.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let window = collection.window!
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime + 0.01, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
        NSApp.postEvent(up, atStart: true)
        NSApp.sendEvent(down)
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
        let files = base.appendingPathComponent("Photos")
        let data = base.appendingPathComponent("Data")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        setenv("PHOTO_FOLDERS_DATA", data.path, 1)
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R6"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifISOSpeedRatings: [400], kCGImagePropertyExifFocalLength: 50, kCGImagePropertyExifLensModel: "RF50mm F1.8 STM"]
        ]
        try require(CameraCaption.format(properties) == "Canon EOS R6 · 1/250 s · f/2.8 · ISO 400 · 50 mm · RF50mm F1.8 STM", "complete-format")
        try require(CameraCaption.format([:]).isEmpty, "empty-format")
        try require(CameraCaption.format([kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "NIKON CORPORATION", kCGImagePropertyTIFFModel: "NIKON D750"]]) == "NIKON D750", "compact-camera-model")
        try require(CameraCaption.format([kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 2.5, kCGImagePropertyExifFNumber: -1]]) == "2.5 s", "partial-invalid-format")
        for index in 0..<8 {
            let size = index == 1 ? NSSize(width: 600, height: 1000) : NSSize(width: 1200, height: 700)
            let image = NSImage(size: size)
            image.lockFocus()
            let hue = CGFloat(index) * 0.118
            let sky = NSColor(calibratedHue:hue+0.03,saturation:0.65,brightness:1,alpha:1)
            NSGradient(starting:sky,ending:.systemIndigo)!.draw(in:NSRect(origin:.zero,size:size),angle:90)
            NSColor(calibratedRed:1,green:0.89,blue:0.65,alpha:1).setFill()
            NSBezierPath(ovalIn:NSRect(x:size.width*0.58,y:size.height*0.45,width:170,height:170)).fill()
            for layer in 0..<6 {
                let path = NSBezierPath()
                path.move(to:.zero)
                var h = 0.0
                for x in 0...Int(size.width) {
                    let t = Double(x)*0.008 + Double(index+layer)*1.3
                    h = h*0.96 + Double.random(in:-3...3)
                    let y = 365.0 - Double(layer)*56.0 + 51.0*sin(t) + 32.0*cos(t*2.7) + h
                    path.line(to:NSPoint(x:Double(x),y:y))
                }
                path.line(to:NSPoint(x:size.width,y:0))
                NSColor(calibratedHue:0.69-hue*0.6,saturation:0.58,brightness:0.76-CGFloat(layer)*0.12,alpha:0.88).setFill()
                path.fill()
            }
            image.unlockFocus()
            let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
            let destination = CGImageDestinationCreateWithURL(files.appendingPathComponent("photo-\(index).jpg") as CFURL, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, cg, index < 2 ? properties as CFDictionary : [:] as CFDictionary)
            try require(CGImageDestinationFinalize(destination), "fixture")
        }
        let catalog = try Catalog(url: data.appendingPathComponent("Catalogo.sqlite"))
        let bookmark = try files.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let root = WatchedFolder(path: files.path, bookmark: bookmark, cursor: FSEventsGetCurrentEventId(), volumeID: try files.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? "", initialized: true)
        try await catalog.saveFolder(root)
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        let model = LibraryModel(trashOperation: { photo, roots in
            if photo.name == "photo-1.jpg" { throw CocoaError(.fileWriteNoPermission) }
            try await TrashFileOperation.send(photo, roots: roots)
        })
        try await wait("bootstrap") { !model.restoringAccess && model.entries.count == 8 }
        let original = model.entries
        model.select(original[2].id)
        model.move(2, extending: true)
        try require(model.selectedIDs == Set(original[2...4].map(\.id)), "extend")
        model.move(-1, extending: true)
        try require(model.selectedIDs == Set(original[2...3].map(\.id)), "contract")
        model.move(-2, extending: true)
        try require(model.selectedIDs == Set(original[1...2].map(\.id)), "cross-anchor")
        model.move(-100, extending: true)
        try require(model.selectedIDs == Set(original[0...2].map(\.id)), "start-boundary")
        model.move(0)
        try require(model.selectedIDs.count == 1, "plain-arrow-collapses")
        model.select(original[3].id, toggling: true)
        try require(model.selectedIDs == [original[0].id, original[3].id], "toggle-add")
        model.select(original[3].id, toggling: true)
        try require(model.selectedIDs == [original[0].id], "toggle-remove")
        model.select(original[2].id, extending: true)
        let retained = model.selectedIDs
        model.grid.toggle(); model.grid.toggle()
        try require(model.selectedIDs == retained, "mode-preserves")
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1100, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("main")
        window.contentView = NSHostingView(rootView: LibraryView(model: model))
        if ProcessInfo.processInfo.environment["LUMA_METADATA_VISUAL_ONLY"] == "1" {
            for (name, output) in [("photo-0.jpg", "01-dark-metadata.png"), ("photo-1.jpg", "02-light-portrait.png")] {
                let photo = original.first(where: { $0.name == name })!
                let caption = try await ImagePipeline.shared.cameraCaption(for: photo)
                try require(caption.contains("50 mm · RF50mm F1.8 STM"), "lens-from-file")
                model.select(photo.id)
                window.orderFrontRegardless()
                try await Task.sleep(nanoseconds: 1_000_000_000)
                try capture(window, base.appendingPathComponent(output))
            }
            model.grid = true
            model.select(original[3].id, extending:true)
            try await Task.sleep(nanoseconds:1_500_000_000)
            try capture(window, base.appendingPathComponent("grid.png"))
            window.orderOut(nil)
            print("METADATA_VISUAL_OK")
            return
        }
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        try await wait("key-window") { window.isKeyWindow }
        model.select(original[0].id)
        try await key(124, .shift); try await key(124, .shift)
        try require(model.selectedIDs == Set(original[0...2].map(\.id)), "keyboard-shift-right")
        try await key(123, .shift)
        try require(model.selectedIDs.count == 2, "keyboard-contract")
        let frozen = model.selectedIDs
        model.trashSelected()
        try await wait("confirmation") { window.attachedSheet != nil }
        window.endSheet(window.attachedSheet!, returnCode: .alertSecondButtonReturn)
        try await wait("cancelled") { !model.trashing }
        try require(model.selectedIDs == frozen && model.entries.count == 8, "cancel-preserves-selection")
        let cameraPhoto = original.first(where: { $0.name == "photo-0.jpg" })!
        model.select(cameraPhoto.id)
        let caption = try await ImagePipeline.shared.cameraCaption(for: cameraPhoto)
        try require(caption == "Canon EOS R6 · 1/250 s · f/2.8 · ISO 400 · 50 mm · RF50mm F1.8 STM", "real-file-metadata")
        try await Task.sleep(nanoseconds: 700_000_000)
        try capture(window, base.appendingPathComponent("01-dark-metadata.png"))
        let portrait = original.first(where: { $0.name == "photo-1.jpg" })!
        model.select(portrait.id)
        try await Task.sleep(nanoseconds: 700_000_000)
        try capture(window, base.appendingPathComponent("02-light-portrait.png"))
        model.select(original[0].id); model.grid = true
        try await Task.sleep(nanoseconds: 400_000_000)
        let columns = model.selectionColumns
        try await key(125, .shift)
        try require(model.selectedIDs.count == min(columns + 1, original.count), "keyboard-row")
        try capture(window, base.appendingPathComponent("03-grid-selection.png"))
        let gridView = collection(in: window.contentView!)!
        click(1, in: gridView)
        try require(model.selectedIDs == [original[1].id], "mouse-single")
        click(3, in: gridView, modifiers: .shift)
        try require(model.selectedIDs == Set(original[1...3].map(\.id)), "mouse-range")
        click(2, in: gridView, modifiers: .command)
        try require(model.selectedIDs == [original[1].id, original[3].id], "mouse-toggle")
        let beforeRefresh = model.selectedIDs
        model.rescan()
        try await Task.sleep(nanoseconds: 500_000_000)
        try require(model.selectedIDs == beforeRefresh, "refresh-preserves-selection")
        model.selectFolder(files.path)
        try require(model.selectedIDs.count == 1, "folder-resets-selection")
        model.selectFolder(nil)
        // The confirmation captures its targets even if the active photo changes.
        model.select(cameraPhoto.id); model.select(portrait.id, toggling: true)
        model.trashSelected()
        try await wait("batch-confirmation") { window.attachedSheet != nil }
        let other = original.first(where: { $0.id != cameraPhoto.id && $0.id != portrait.id })!
        model.select(other.id)
        window.endSheet(window.attachedSheet!, returnCode: .alertFirstButtonReturn)
        try await wait("batch-finished") { !model.trashing && model.pendingTrashCount == 0 && model.entries.count == 7 }
        try require(!FileManager.default.fileExists(atPath: cameraPhoto.path), "batch-success")
        try require(FileManager.default.fileExists(atPath: portrait.path) && model.entries.contains(where: { $0.id == portrait.id }), "batch-failure-restored")
        try require(FileManager.default.fileExists(atPath: other.path) && model.selectedID == other.id, "frozen-targets")
        try require(model.trashNotice != nil && FileManager.default.fileExists(atPath: files.path), "failure-notice-folder-preserved")
        window.orderOut(nil)
        print("SCENARIOS metadata,range,keyboard,rows,toggle,cancel,frozen-batch,partial-failure,visual=passed")
    }
}
