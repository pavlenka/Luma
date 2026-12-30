import Foundation
import AppKit

// Isolated integration executable. Never run against a production container.
@main struct AccessUpgrade {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await exercise(); exit(0) }
            catch { print("FAIL", error); exit(1) }
        }
        app.run()
    }

    @MainActor static func exercise() async throws {
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("es.prasoft.LumaAccessLab"),
              let build = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""),
              ProcessInfo.processInfo.environment["PHOTO_FOLDERS_DATA"] == nil else { exit(11) }
        let base = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
        guard base.path.contains("/Containers/"+id+"/") else { exit(12) }
        let db = base.appendingPathComponent("FotosDeCarpetas/Catalogo.sqlite")
        let mode = CommandLine.arguments.last!
        if mode == "seed" {
            let access = base.appendingPathComponent("Lab/access")
            guard !FileManager.default.fileExists(atPath:db.path) else { exit(13) }
            let bookmark = try Data(contentsOf:access)
            var stale = false
            let folder = try URL(resolvingBookmarkData:bookmark,options:[.withSecurityScope,.withoutUI],relativeTo:nil,bookmarkDataIsStale:&stale)
            let catalog = try Catalog(url:db)
            try await catalog.saveFolder(WatchedFolder(path:folder.path,bookmark:bookmark))
        }
        let library = LibraryModel()
        for _ in 0..<300 {
            if mode == "denied" {
                if !library.lostAccess.isEmpty && library.allEntries.count == 1 { break }
            } else if library.allEntries.count == 1 && library.roots.first?.initialized == true && !library.restoringAccess { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        guard library.allEntries.count == 1, library.roots.count == 1 else { exit(14) }
        print("Build",build,"roots",library.roots.count,"photos",library.allEntries.count,"lost",library.lostAccess.count)
        if mode == "denied" {
            guard library.lostAccess.count == 1 else { exit(15) }
        } else {
            guard library.lostAccess.isEmpty else { exit(16) }
            print("Read", try Data(contentsOf:URL(fileURLWithPath:library.allEntries[0].path)).count)
            if mode == "seed" { try await library.protectUpdate(build:build+1) }
            if mode == "upgrade" {
                for prefix in ["before-update-", "before-launch-"] {
                    let copy = try Catalog(url:db.deletingLastPathComponent().appendingPathComponent("Backups/"+prefix+String(build)+".sqlite"))
                    guard try await copy.photos().count == 1 else { exit(17) }
                    print("Verified",prefix,build)
                }
            }
        }
    }
}
