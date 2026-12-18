import Foundation
import Darwin

public struct ExcludedFolder: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var path: String
    public var bookmark: Data
    public var identity: String
    public var unavailable: Bool = false

    public init(url: URL) throws {
        let url = url.resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileResourceIdentifierKey, .volumeUUIDStringKey])
        guard values.isDirectory == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        id = UUID().uuidString; path = url.path
        identity = try PhotoFileSafety.identity(for: url, values: values)
        // A locator, not a new grant of access. Access still comes from watched roots.
        bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}

/// Synchronous checks are also used by image workers immediately before publishing.
/// The lock makes exclusion changes and cache commits mutually exclusive.
public final class ExclusionPolicy: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var records: [ExcludedFolder] = []
    private var previousPaths: [String: Set<String>] = [:]
    private var systemPaths: [String] = []
    private var epoch: UInt64 = 0
    public init() {}
    public var revision: UInt64 { locked { epoch } }
    public var folders: [ExcludedFolder] { locked { records.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending } } }
    public func locked<T>(_ work: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try work()
    }
    public func load(_ folders: [ExcludedFolder]) { locked { records = folders; epoch &+= 1 } }
    public func addSystemPaths(_ paths: [String]) { locked { systemPaths = PathScope.compact(systemPaths + paths) } }
    public func contains(_ path: String) -> Bool {
        locked {
            systemPaths.contains { PathScope.contains($0, path) }
                || records.contains { PathScope.contains($0.path, path) }
                || previousPaths.values.contains { $0.contains { PathScope.contains($0, path) } }
        }
    }
    public func upsert(_ folder: ExcludedFolder) {
        locked {
            if let index = records.firstIndex(where: { $0.id == folder.id }) {
                guard records[index] != folder else { return }
                if records[index].path != folder.path { previousPaths[folder.id, default: []].insert(records[index].path) }
                records[index] = folder
            } else { records.append(folder) }
            epoch &+= 1
        }
    }
    public func remove(_ id: String) { locked { records.removeAll { $0.id == id }; previousPaths.removeValue(forKey: id); epoch &+= 1 } }
    public func validate(_ path: String, revision: UInt64) throws {
        try locked { if epoch != revision || contains(path) { throw CancellationError() } }
    }
    /// Identify a renamed directory before enumerating it, including moves missed while closed.
    public func observeDirectory(_ url: URL) -> Bool {
        if contains(url.path) { return true }
        let snapshot = folders
        guard !snapshot.isEmpty,
              let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey, .volumeUUIDStringKey]),
              let identity = try? PhotoFileSafety.identity(for: url, values: values),
              var match = snapshot.first(where: { $0.identity == identity }) else { return false }
        match.path = url.path; match.unavailable = false
        if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) { match.bookmark = bookmark }
        // Do not resurrect a rule concurrently removed by the user.
        locked { if records.contains(where: { $0.id == match.id }) { upsert(match) } }
        return contains(url.path)
    }
    public func inspectAncestors(of path: String) -> Bool {
        if contains(path) { return true }
        guard !folders.isEmpty else { return false }
        var directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        while directory.path != "/" {
            if observeDirectory(directory) { return true }
            directory.deleteLastPathComponent()
        }
        return false
    }
    public func resolveBookmarks() {
        for var folder in folders {
            let original = folder
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: folder.bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale).resolvingSymlinksInPath()
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileResourceIdentifierKey, .volumeUUIDStringKey])
                guard values.isDirectory == true, try PhotoFileSafety.identity(for: url, values: values) == folder.identity else { throw CocoaError(.fileNoSuchFile) }
                folder.path = url.path; folder.unavailable = false
                if stale { folder.bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) }
            } catch {
                let last = URL(fileURLWithPath: folder.path)
                let values = try? last.resourceValues(forKeys: [.isDirectoryKey, .fileResourceIdentifierKey, .volumeUUIDStringKey])
                if let values, values.isDirectory == true, (try? PhotoFileSafety.identity(for: last, values: values)) == folder.identity {
                    folder.unavailable = false
                    if let bookmark = try? last.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) { folder.bookmark = bookmark }
                } else { folder.unavailable = true }
            }
            let resolved = folder
            locked { if records.first(where: { $0.id == resolved.id }) == original { upsert(resolved) } }
        }
    }
}

public struct WatchedFolder: Identifiable, Sendable, Equatable {
    public var id: String
    public var path: String
    public var bookmark: Data
    public var cursor: UInt64
    public var volumeID: String
    public var initialized: Bool
    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    public init(id: String = UUID().uuidString, path: String, bookmark: Data = Data(), cursor: UInt64 = 0, volumeID: String = "", initialized: Bool = false) {
        self.id = id; self.path = URL(fileURLWithPath: path).resolvingSymlinksInPath().path; self.bookmark = bookmark
        self.cursor = cursor; self.volumeID = volumeID; self.initialized = initialized
    }
}

public struct PhotoEntry: Identifiable, Sendable, Equatable {
    public var id: String
    public var identity: String
    public var path: String
    public var size: Int64
    public var modified: Double
    public var createdAt: Double?
    public var contentRevision: UInt64
    public var arrival: Double
    public var firstSeen: Double
    public var cloud: Bool
    public var local: Bool
    public var url: URL { URL(fileURLWithPath: path, isDirectory: false) }
    public var name: String { (path as NSString).lastPathComponent }
    public var folder: String { (path as NSString).deletingLastPathComponent }
    public static func creationOrder(_ lhs: PhotoEntry, _ rhs: PhotoEntry) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            guard let left = lhs.createdAt else { return false }
            guard let right = rhs.createdAt else { return true }
            return left > right
        }
        return lhs.id < rhs.id
    }
    public var version: String { "\(id)-\(size)-\(modified)" + (contentRevision == 0 ? "" : "-content-\(contentRevision)") }
    public init(id: String = UUID().uuidString, identity: String, path: String, size: Int64, modified: Double, arrival: Double, firstSeen: Double = Date().timeIntervalSince1970, createdAt: Double? = nil, contentRevision: UInt64 = 0, cloud: Bool = false, local: Bool = true) {
        self.id = id; self.identity = identity; self.path = path; self.size = size
        self.createdAt = createdAt; self.contentRevision = contentRevision
        self.modified = modified; self.arrival = arrival; self.firstSeen = firstSeen
        self.cloud = cloud; self.local = local
    }
}

public enum PathScope {
    public static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }
    public static func compact(_ paths: [String]) -> [String] {
        var result: [String] = []
        for path in Set(paths).sorted(by: { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }) {
            if !result.contains(where: { contains($0, path) }) { result.append(path) }
        }
        return result
    }
}

public struct ScanReport: Sendable {
    public var count: Int = 0
    public var failures: [String: String] = [:]
    public var completed: Bool = false
    public init() {}
}


public enum PhotoFileSafety {
    public enum ValidationError: LocalizedError {
        case notPhotoFile, changedFile, outsideWatchedFolders
        public var errorDescription: String? {
            switch self {
            case .notPhotoFile: return "La ruta ya no corresponde a un archivo de imagen. No se ha borrado nada."
            case .changedFile: return "La foto ha cambiado o se ha movido desde que se seleccionó. Actualiza la carpeta y vuelve a intentarlo."
            case .outsideWatchedFolders: return "La foto ya no pertenece a una carpeta vigilada. No se ha borrado nada."
            }
        }
    }
    public static func identity(for url: URL, values: URLResourceValues, fallbackVolume: String = "") throws -> String {
        if let resource = values.fileResourceIdentifier as? NSData {
            return (values.volumeUUIDString ?? fallbackVolume) + ":" + (resource as Data).base64EncodedString()
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return "\(attrs[.systemNumber] ?? ""):\(attrs[.systemFileNumber] ?? url.path)"
    }
    /// Recheck the exact file immediately before a coordinated move to the Trash.
    /// Never accept a directory or a substituted file at a stale catalog path.
    public static func validate(_ photo: PhotoEntry, at url: URL, roots: [String]) throws {
        let path = url.standardizedFileURL.path
        guard roots.contains(where: { path != $0 && PathScope.contains($0, path) }) else {
            throw ValidationError.outsideWatchedFolders
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileResourceIdentifierKey, .volumeUUIDStringKey, .fileSizeKey, .contentModificationDateKey])
        guard values.isRegularFile == true, values.isDirectory != true, values.isSymbolicLink != true,
              values.isPackage != true, url.resolvingSymlinksInPath().path == path else {
            throw ValidationError.notPhotoFile
        }
        guard try identity(for: url, values: values) == photo.identity,
              Int64(values.fileSize ?? 0) == photo.size,
              values.contentModificationDate?.timeIntervalSince1970 == photo.modified else {
            throw ValidationError.changedFile
        }
    }
}

/// A single-consumer journal for the application view; file identity is stable across moves.
public struct CatalogDelta: Sendable {
    public var photos: [PhotoEntry] = []
    public var removedIDs: Set<String> = []
    public var addedDirectories: Set<String> = []
    public var removedDirectories: Set<String> = []
    public var isEmpty: Bool { photos.isEmpty && removedIDs.isEmpty && addedDirectories.isEmpty && removedDirectories.isEmpty }
}

/// Opt-in local diagnostics for reproducible latency checks; disabled in ordinary use.
public enum DetectionMetrics {
    private static let enabled = ProcessInfo.processInfo.environment["LUMA_MEASURE_DETECTION"] == "1"
    private static let lock = NSLock()
    public static func mark(_ stage: String, path: String) {
        guard enabled else { return }
        let line = "LUMA_METRIC\t\(stage)\t\(ProcessInfo.processInfo.systemUptime)\t\(path)\n"
        lock.lock(); defer { lock.unlock() }
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}

/// A single local path, never a shell command or a remote URL.
public enum PhotoPathInput {
    public static func normalize(_ input: String) throws -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw invalid("Pega la ruta de una foto.") }
        guard !value.contains("\n"), !value.contains("\r"), !value.contains("\0") else {
            throw invalid("Pega una sola ruta de foto.")
        }
        if let first = value.first, (first == "\"" || first == "'"), value.last == first, value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        let url: URL
        if value.lowercased().hasPrefix("file:") {
            guard let candidate = URL(string: value), candidate.isFileURL,
                  candidate.host == nil || candidate.host == "" || candidate.host == "localhost",
                  candidate.query == nil, candidate.fragment == nil, candidate.path.hasPrefix("/") else {
                throw invalid("La ruta debe ser una dirección file:// local.")
            }
            url = candidate
        } else {
            if value.hasPrefix("~/") {
                // Foundation's home URL points at the app container when sandboxed.
                guard let home = getpwuid(getuid())?.pointee.pw_dir else { throw invalid("No se puede resolver la carpeta de usuario.") }
                value = String(cString: home) + String(value.dropFirst())
            }
            guard value.hasPrefix("/") else { throw invalid("Usa una ruta absoluta o una ruta que empiece por ~/.") }
            url = URL(fileURLWithPath: value)
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }
    private static func invalid(_ message: String) -> NSError {
        NSError(domain: "Luma.PhotoPath", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
