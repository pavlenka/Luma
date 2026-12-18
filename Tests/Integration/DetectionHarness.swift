import Foundation
import AppKit
import SwiftUI
import CoreServices

@main struct DetectionHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run() } catch { print("HARNESS_ERROR \(error)"); exit(1) }
        }
        app.run()
    }
    @MainActor static func run() async throws {
        let base = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let data = base.appendingPathComponent("Data")
        let files = base.appendingPathComponent("Photos")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        setenv("PHOTO_FOLDERS_DATA", data.path, 1)
        UserDefaults.standard.set(true, forKey: "preparationPaused")
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jp1sAAAAASUVORK5CYII=")!
        print("HARNESS preparing 50000 files")
        try await Task.detached {
            for i in 0..<50_000 {
                let folder = files.appendingPathComponent("Folder-\(i / 5)")
                if i % 5 == 0 { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                let file = folder.appendingPathComponent("baseline-\(i).png")
                if !FileManager.default.fileExists(atPath: file.path) { try png.write(to: file) }
            }
        }.value
        let catalog = try Catalog(url: data.appendingPathComponent("Catalogo.sqlite"))
        let bookmark = try files.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let root = WatchedFolder(id: "benchmark", path: files.path, bookmark: bookmark, cursor: FSEventsGetCurrentEventId(), volumeID: try files.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? "", initialized: true)
        try await catalog.saveFolder(root)
        _ = try await FolderScanner(catalog: catalog).scan(root: root, scope: root.path)
        try await catalog.setCursor(rootID: root.id, cursor: FSEventsGetCurrentEventId(), initialized: true)
        if ProcessInfo.processInfo.environment["LUMA_TEST_EXCLUSIONS"] == "1" {
            let hidden = files.appendingPathComponent("Excluida")
            try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
            try png.write(to: hidden.appendingPathComponent("private.png"))
            _ = try await catalog.excludeFolder(at: hidden)
        }
        _ = try await catalog.drainChanges()
        print("HARNESS seeded")
        let model = LibraryModel()
        model.preparationPaused = true
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1050, height: 740), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Luma — pruebas de detección"
        window.contentView = NSHostingView(rootView: PhotoCollection(model: model, grid: true))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        while model.restoringAccess { try await Task.sleep(nanoseconds: 20_000_000) }
        print("HARNESS started count=\(model.entries.count) errors=\(model.rootProblems)")
        guard model.entries.count >= 50_000, model.rootProblems.isEmpty else { throw NSError(domain: "bootstrap", code: 1) }
        let selected = model.selectedID
        for phase in ["idle", "scan"] {
            if phase == "scan" { model.rescan() }
            for i in 0..<30 {
                let file = files.appendingPathComponent("measure-\(phase)-\(i)-\(UUID().uuidString).png")
                if phase == "scan" { print("HARNESS_SCAN_ACTIVE \(model.scanning)") }
                DetectionMetrics.mark("created", path: file.path)
                try png.write(to: file)
                let deadline = ProcessInfo.processInfo.systemUptime + 5
                while !model.entries.contains(where: { $0.path == file.path }) && ProcessInfo.processInfo.systemUptime < deadline {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                guard model.entries.contains(where: { $0.path == file.path }) else { throw NSError(domain: "missing-photo", code: 2) }
                guard model.selectedID == selected else { throw NSError(domain: "selection-changed", code: 3) }
                try await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        // A newly detected old photo must stay in chronological order; New selects it, Recent doesn't.
        let old = files.appendingPathComponent("old-created-today-detected-\(UUID().uuidString).png")
        try png.write(to: old)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: old.path)
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !model.entries.contains(where: { $0.path == old.path && $0.createdAt == 1_000_000 }) && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        guard model.entries.last?.path == old.path else { throw NSError(domain: "creation-order", code: 4) }
        let sorted = model.entries.sorted(by: PhotoEntry.creationOrder)
        guard sorted.map(\.id) == model.entries.map(\.id) else { throw NSError(domain: "sort-mismatch", code: 5) }
        model.showRecent()
        let newest = model.selectedID
        model.showNew()
        guard model.selectedID == newest, model.newCount == 0 else { throw NSError(domain: "new-selection", code: 6) }
        // A later old discovery must be reachable through New, without moving it to the beginning.
        let old2 = files.appendingPathComponent("new-button-old-date-\(UUID().uuidString).png")
        try png.write(to: old2)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 2_000_000)], ofItemAtPath: old2.path)
        let until = ProcessInfo.processInfo.systemUptime + 5
        while !model.entries.contains(where: { $0.path == old2.path && $0.createdAt == 2_000_000 }) && ProcessInfo.processInfo.systemUptime < until { try await Task.sleep(nanoseconds: 10_000_000) }
        model.showNew()
        guard model.selected?.path == old2.path else { throw NSError(domain: "new-button", code: 7) }
        guard model.entries.first?.path != old2.path else { throw NSError(domain: "old-promoted", code: 8) }
        // Continuous arrivals must become visible before the producer stops.
        let burstPrefix = "burst-" + UUID().uuidString
        let writer = Task.detached {
            for i in 0..<200 {
                try png.write(to: files.appendingPathComponent("\(burstPrefix)-\(i).png"))
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        guard model.entries.contains(where: { $0.name.hasPrefix(burstPrefix) }) else { throw NSError(domain: "burst-starved", code: 9) }
        try await writer.value
        let burstDeadline = ProcessInfo.processInfo.systemUptime + 10
        while model.entries.filter({ $0.name.hasPrefix(burstPrefix) }).count != 200 && ProcessInfo.processInfo.systemUptime < burstDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        guard model.entries.filter({ $0.name.hasPrefix(burstPrefix) }).count == 200 else { throw NSError(domain: "burst-lost", code: 10) }
        // Retry ImageIO automatically when an empty local photo completes a slow write.
        let slow = files.appendingPathComponent("slow-copy-\(UUID().uuidString).png")
        try Data().write(to: slow)
        let slowDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !model.entries.contains(where: { $0.path == slow.path }) && ProcessInfo.processInfo.systemUptime < slowDeadline { try await Task.sleep(nanoseconds: 10_000_000) }
        guard let slowEntry = model.entries.first(where: { $0.path == slow.path }) else { throw NSError(domain: "slow-invisible", code: 11) }
        // A warm catalog must never read originals before bookmarks finish restoring.
        do {
            _ = try await ImagePipeline.shared.image(for: slowEntry, pixels: 387, allowOriginal: false)
            throw NSError(domain: "opened-before-access", code: 17)
        } catch PhotoError.pending {}
        let finishWrite = Task.detached {
            try await Task.sleep(nanoseconds: 700_000_000)
            try png.write(to: slow)
        }
        _ = try await ImagePipeline.shared.image(for: slowEntry)
        try await finishWrite.value
        let nestedFolder = files.appendingPathComponent("New/Nested")
        try FileManager.default.createDirectory(at: nestedFolder, withIntermediateDirectories: true)
        let nestedPhoto = nestedFolder.appendingPathComponent("nested.png"); try png.write(to: nestedPhoto)
        let nestedDeadline = ProcessInfo.processInfo.systemUptime + 10
        while !model.entries.contains(where: { $0.path == nestedPhoto.path }) && ProcessInfo.processInfo.systemUptime < nestedDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        guard model.folders.first?.count == model.entries.count else { throw NSError(domain: "folder-counts", code: 12) }
        let newNode = model.folders.first?.children?.first(where: { $0.id == files.appendingPathComponent("New").path })
        guard newNode?.children?.first?.count == 1 else { throw NSError(domain: "new-folder-tree", code: 13) }
        try FileManager.default.removeItem(at: nestedPhoto)
        let deleteDeadline = ProcessInfo.processInfo.systemUptime + 10
        while model.entries.contains(where: { $0.path == nestedPhoto.path }) && ProcessInfo.processInfo.systemUptime < deleteDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        guard !model.entries.contains(where: { $0.name == "nested.png" }) else { throw NSError(domain: "deleted-photo-retained", code: 14) }
        guard model.folders.first?.count == model.entries.count else { throw NSError(domain: "removed-folder-counts", code: 15) }
        guard model.entries.count == 50_263 else { throw NSError(domain: "unexpected-final-count", code: 16) }
        print("HARNESS_SUCCESS count=\(model.entries.count) selection_and_order=true")
        fflush(stdout)
        NSApp.terminate(nil)
    }
}
