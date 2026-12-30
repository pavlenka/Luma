import Foundation
#if SWIFT_PACKAGE
import CSQLite
#else
import SQLite3
#endif

public enum CatalogError: LocalizedError {
    case sqlite(String)
    public var errorDescription: String? { if case .sqlite(let s) = self { return s }; return nil }
}

public actor Catalog {
    public nonisolated let exclusions = ExclusionPolicy()
    private var persistedExclusionRevision: UInt64 = 0
    private var db: OpaquePointer?
    private var changedIDs = Set<String>()
    private var changedDirectories = Set<String>()
    private var touchedDirectories: [String: Set<String>] = [:]
    private var activeScans: [String: Set<String>] = [:]

    public func beginScan(_ generation: String) { activeScans[generation] = []; touchedDirectories[generation] = [] }
    public func endScan(_ generation: String) { activeScans.removeValue(forKey: generation); touchedDirectories.removeValue(forKey: generation) }
    private func protect(_ paths: [String]) {
        for generation in Array(activeScans.keys) { activeScans[generation]?.formUnion(paths) }
    }
    private func protected(_ path: String, generation: String) -> Bool {
        activeScans[generation]?.contains(where: { PathScope.contains($0, path) }) == true
    }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = String(cString: sqlite3_errmsg(db)); sqlite3_close(db)
            throw CatalogError.sqlite(error)
        }
        sqlite3_busy_timeout(db, 5000)
        var versionStatement: OpaquePointer?
        sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &versionStatement, nil)
        let previousVersion = sqlite3_step(versionStatement) == SQLITE_ROW ? sqlite3_column_int(versionStatement, 0) : 0
        sqlite3_finalize(versionStatement)
        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA foreign_keys=ON;
        CREATE TABLE IF NOT EXISTS excluded_folders(id TEXT PRIMARY KEY,payload BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS excluded_cache(photo TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS roots(id TEXT PRIMARY KEY,path TEXT NOT NULL,bookmark BLOB NOT NULL,cursor INTEGER NOT NULL DEFAULT 0,volume TEXT NOT NULL DEFAULT '',initialized INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS photos(id TEXT PRIMARY KEY,identity TEXT NOT NULL UNIQUE,path TEXT NOT NULL,size INTEGER NOT NULL,modified REAL NOT NULL,arrival REAL NOT NULL,firstSeen REAL NOT NULL,cloud INTEGER NOT NULL,local INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS photo_path ON photos(path);
        CREATE INDEX IF NOT EXISTS photo_arrival ON photos(arrival DESC,id);
        CREATE TABLE IF NOT EXISTS membership(photo TEXT NOT NULL REFERENCES photos(id) ON DELETE CASCADE,root TEXT NOT NULL REFERENCES roots(id) ON DELETE CASCADE,generation TEXT NOT NULL,PRIMARY KEY(photo,root));
        CREATE INDEX IF NOT EXISTS membership_root ON membership(root,generation);
        CREATE TABLE IF NOT EXISTS imports(photo TEXT NOT NULL,version TEXT NOT NULL,imported REAL NOT NULL,PRIMARY KEY(photo,version));
        CREATE TABLE IF NOT EXISTS tombstones(photo TEXT PRIMARY KEY REFERENCES photos(id) ON DELETE CASCADE,removed REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS directories(root TEXT NOT NULL REFERENCES roots(id) ON DELETE CASCADE,path TEXT NOT NULL,generation TEXT NOT NULL,PRIMARY KEY(root,path));
        CREATE TABLE IF NOT EXISTS content_fingerprints(identity TEXT NOT NULL,stamp TEXT NOT NULL,digest TEXT NOT NULL,PRIMARY KEY(identity,stamp));
        CREATE TABLE IF NOT EXISTS sd_sessions(id TEXT PRIMARY KEY,payload BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS sd_transfers(digest TEXT NOT NULL,destination TEXT NOT NULL,target TEXT NOT NULL,complete INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(digest,destination));
        CREATE TABLE IF NOT EXISTS sd_staging(path TEXT PRIMARY KEY,destination TEXT NOT NULL,identity TEXT NOT NULL);

        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            let error = String(cString: sqlite3_errmsg(db)); sqlite3_close(db); db = nil
            throw CatalogError.sqlite(error)
        }
        if previousVersion < 3 {
            let migration = "BEGIN IMMEDIATE; ALTER TABLE photos ADD COLUMN createdAt REAL; CREATE INDEX photo_created ON photos(createdAt DESC,id); PRAGMA user_version=3; COMMIT;"
            guard sqlite3_exec(db, migration, nil, nil, nil) == SQLITE_OK else {
                let error = String(cString: sqlite3_errmsg(db)); sqlite3_exec(db, "ROLLBACK", nil, nil, nil); sqlite3_close(db); db = nil
                throw CatalogError.sqlite(error)
            }
        }
        if previousVersion < 4 {
            let migration = "BEGIN IMMEDIATE; ALTER TABLE photos ADD COLUMN contentRevision INTEGER NOT NULL DEFAULT 0; PRAGMA user_version=4; COMMIT;"
            guard sqlite3_exec(db, migration, nil, nil, nil) == SQLITE_OK else {
                let error = String(cString: sqlite3_errmsg(db)); sqlite3_exec(db, "ROLLBACK", nil, nil, nil); sqlite3_close(db); db = nil
                throw CatalogError.sqlite(error)
            }
        }
        if previousVersion < 5, sqlite3_exec(db, "PRAGMA user_version=5", nil, nil, nil) != SQLITE_OK {
            throw CatalogError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        if previousVersion < 6, sqlite3_exec(db, "PRAGMA user_version=6", nil, nil, nil) != SQLITE_OK {
            throw CatalogError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        var excluded: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT payload FROM excluded_folders", -1, &excluded, nil) == SQLITE_OK else {
            throw CatalogError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(excluded) }
        var folders: [ExcludedFolder] = []
        while sqlite3_step(excluded) == SQLITE_ROW {
            if let blob = sqlite3_column_blob(excluded, 0) {
                folders.append(try JSONDecoder().decode(ExcludedFolder.self, from: Data(bytes: blob, count: Int(sqlite3_column_bytes(excluded, 0)))))
            }
        }
        exclusions.load(folders)
        persistedExclusionRevision = exclusions.revision
        // Existing catalogs must discover empty directories once, even without new FSEvents.
        if previousVersion < 2, sqlite3_exec(db, "UPDATE roots SET cursor=0", nil, nil, nil) != SQLITE_OK {
            let error = String(cString: sqlite3_errmsg(db)); sqlite3_close(db); db = nil
            throw CatalogError.sqlite(error)
        }
    }
    deinit { sqlite3_close(db) }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error() }
        return stmt
    }
    private func error() -> CatalogError { .sqlite(String(cString: sqlite3_errmsg(db))) }
    private func text(_ s: OpaquePointer, _ column: Int32) -> String {
        guard let p = sqlite3_column_text(s, column) else { return "" }
        return String(cString: p)
    }
    private func bind(_ s: OpaquePointer, _ i: Int32, _ v: String) { sqlite3_bind_text(s, i, v, -1, Self.transient) }
    private func exec(_ sql: String) throws { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() } }
    private func done(_ s: OpaquePointer) throws { guard sqlite3_step(s) == SQLITE_DONE else { throw error() } }

    public func fingerprint(identity: String, stamp: String) throws -> String? {
        let s = try prepare("SELECT digest FROM content_fingerprints WHERE identity=? AND stamp=?"); defer { sqlite3_finalize(s) }
        bind(s, 1, identity); bind(s, 2, stamp)
        return sqlite3_step(s) == SQLITE_ROW ? text(s, 0) : nil
    }
    public func saveFingerprint(identity: String, stamp: String, digest: String) throws {
        let s = try prepare("INSERT OR REPLACE INTO content_fingerprints VALUES(?,?,?)"); defer { sqlite3_finalize(s) }
        bind(s, 1, identity); bind(s, 2, stamp); bind(s, 3, digest); try done(s)
    }
    public func transferTarget(digest: String, destination: String) throws -> String? {
        // Includes planned publications: a crash between rename and the success record
        // is recovered only after the worker verifies the final file again.
        let s = try prepare("SELECT target FROM sd_transfers WHERE digest=? AND destination=?"); defer { sqlite3_finalize(s) }
        bind(s, 1, digest); bind(s, 2, destination)
        return sqlite3_step(s) == SQLITE_ROW ? text(s, 0) : nil
    }
    public func saveTransfer(digest: String, destination: String, target: String, complete: Bool) throws {
        let s = try prepare("INSERT OR REPLACE INTO sd_transfers VALUES(?,?,?,?)"); defer { sqlite3_finalize(s) }
        bind(s, 1, digest); bind(s, 2, destination); bind(s, 3, target)
        sqlite3_bind_int(s, 4, complete ? 1 : 0); try done(s)
    }
    public func saveSDSession(_ session: SDImportSession) throws {
        let data = try JSONEncoder().encode(session)
        let s = try prepare("INSERT OR REPLACE INTO sd_sessions VALUES(?,?)"); defer { sqlite3_finalize(s) }
        bind(s, 1, session.id)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(s, 2, $0.baseAddress, Int32(data.count), Self.transient) }; try done(s)
    }
    public func saveStaging(path: String, destination: String, identity: String) throws {
        let s = try prepare("INSERT OR REPLACE INTO sd_staging VALUES(?,?,?)"); defer { sqlite3_finalize(s) }
        bind(s, 1, path); bind(s, 2, destination); bind(s, 3, identity); try done(s)
    }
    public func staging(destination: String) throws -> [(String, String)] {
        let s = try prepare("SELECT path,identity FROM sd_staging WHERE destination=?"); defer { sqlite3_finalize(s) }
        bind(s, 1, destination); var result: [(String, String)] = []
        while sqlite3_step(s) == SQLITE_ROW { result.append((text(s, 0), text(s, 1))) }; return result
    }
    public func removeStaging(_ path: String) throws {
        let s = try prepare("DELETE FROM sd_staging WHERE path=?"); defer { sqlite3_finalize(s) }
        bind(s, 1, path); try done(s)
    }
    public func sdSessions() throws -> [SDImportSession] {
        let s = try prepare("SELECT payload FROM sd_sessions ORDER BY rowid DESC LIMIT 30"); defer { sqlite3_finalize(s) }
        var sessions: [SDImportSession] = []
        while sqlite3_step(s) == SQLITE_ROW {
            if let blob = sqlite3_column_blob(s, 0) {
                sessions.append(try JSONDecoder().decode(SDImportSession.self, from: Data(bytes: blob, count: Int(sqlite3_column_bytes(s, 0)))))
            }
        }
        return sessions
    }

    private func writeExclusion(_ folder: ExcludedFolder) throws {
        let data = try JSONEncoder().encode(folder)
        let s = try prepare("INSERT OR REPLACE INTO excluded_folders VALUES(?,?)")
        defer { sqlite3_finalize(s) }
        bind(s, 1, folder.id)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(s, 2, $0.baseAddress, Int32($0.count), Self.transient) }
        try done(s)
    }
    public func excludeFolder(at url: URL) throws -> ExcludedFolder {
        var folder = try ExcludedFolder(url: url)
        if let existing = exclusions.folders.first(where: { $0.identity == folder.identity }) {
            if existing.path == folder.path && !existing.unavailable { return existing }
            folder.id = existing.id
        }
        try writeExclusion(folder)
        exclusions.upsert(folder)
        try synchronizeExclusions()
        return folder
    }
    public func excludedPhotoIDs() throws -> Set<String> {
        let pending = try prepare("SELECT photo FROM excluded_cache"); defer { sqlite3_finalize(pending) }
        var ids = Set<String>()
        while sqlite3_step(pending) == SQLITE_ROW { ids.insert(text(pending, 0)) }
        guard !exclusions.folders.isEmpty else { return ids }
        let s = try prepare("SELECT id,path FROM photos"); defer { sqlite3_finalize(s) }
        while sqlite3_step(s) == SQLITE_ROW {
            if exclusions.contains(text(s, 1)) { ids.insert(text(s, 0)) }
        }
        return ids
    }
    public func acknowledgePurgedPhotos(_ ids: Set<String>) throws {
        let s = try prepare("DELETE FROM excluded_cache WHERE photo=?"); defer { sqlite3_finalize(s) }
        try exec("BEGIN IMMEDIATE")
        do {
            for id in ids { sqlite3_reset(s); bind(s, 1, id); try done(s) }
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
    public func includeFolder(_ id: String) throws {
        let s = try prepare("DELETE FROM excluded_folders WHERE id=?")
        defer { sqlite3_finalize(s) }; bind(s, 1, id); try done(s)
        exclusions.remove(id)
        try synchronizeExclusions()
    }
    public func resolveExclusions() throws {
        exclusions.resolveBookmarks()
        try synchronizeExclusions()
    }
    /// Persist relocations learned by a scanner; invalidate the visible journal once per change.
    public func synchronizeExclusions() throws {
        let snapshot = exclusions.locked { (exclusions.revision, exclusions.folders) }
        guard snapshot.0 != persistedExclusionRevision else { return }
        var ids = Set<String>(); var directories = Set<String>()
        try exec("BEGIN IMMEDIATE")
        do {
            for folder in snapshot.1 { try writeExclusion(folder) }
            let photos = try prepare("SELECT id,path FROM photos")
            let remove = try prepare("DELETE FROM membership WHERE photo=?")
            let evict = try prepare("INSERT OR IGNORE INTO excluded_cache VALUES(?)")
            defer { sqlite3_finalize(photos); sqlite3_finalize(remove); sqlite3_finalize(evict) }
            while sqlite3_step(photos) == SQLITE_ROW {
                let id = text(photos, 0); ids.insert(id)
                if exclusions.contains(text(photos, 1)) {
                    sqlite3_reset(remove); bind(remove, 1, id); try done(remove)
                    sqlite3_reset(evict); bind(evict, 1, id); try done(evict)
                }
            }
            let dirs = try prepare("SELECT DISTINCT path FROM directories")
            defer { sqlite3_finalize(dirs) }
            var excludedPaths: [String] = []
            while sqlite3_step(dirs) == SQLITE_ROW {
                let path = text(dirs, 0); directories.insert(path)
                if exclusions.contains(path) { excludedPaths.append(path) }
            }
            let removeDir = try prepare("DELETE FROM directories WHERE path=?")
            defer { sqlite3_finalize(removeDir) }
            for path in excludedPaths { sqlite3_reset(removeDir); bind(removeDir, 1, path); try done(removeDir) }
            try exec("INSERT OR IGNORE INTO tombstones SELECT id,strftime('%s','now') FROM photos WHERE NOT EXISTS(SELECT 1 FROM membership WHERE photo=photos.id)")
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
        changedIDs.formUnion(ids); changedDirectories.formUnion(directories)
        persistedExclusionRevision = snapshot.0
    }

    public func folders() throws -> [WatchedFolder] {
        let s = try prepare("SELECT id,path,bookmark,cursor,volume,initialized FROM roots ORDER BY path"); defer { sqlite3_finalize(s) }
        var result: [WatchedFolder] = []
        while sqlite3_step(s) == SQLITE_ROW {
            let blob = sqlite3_column_blob(s, 2)
            let data = blob.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(s, 2))) } ?? Data()
            result.append(WatchedFolder(id: text(s, 0), path: text(s, 1), bookmark: data, cursor: UInt64(bitPattern: sqlite3_column_int64(s, 3)), volumeID: text(s, 4), initialized: sqlite3_column_int(s, 5) != 0))
        }
        return result
    }
    public func saveFolder(_ root: WatchedFolder) throws {
        let s = try prepare("INSERT INTO roots VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET path=excluded.path,bookmark=excluded.bookmark,cursor=excluded.cursor,volume=excluded.volume,initialized=excluded.initialized")
        defer { sqlite3_finalize(s) }
        bind(s, 1, root.id); bind(s, 2, root.path)
        _ = root.bookmark.withUnsafeBytes { ptr in
            if ptr.isEmpty { sqlite3_bind_zeroblob(s, 3, 0) }
            else { sqlite3_bind_blob(s, 3, ptr.baseAddress, Int32(ptr.count), Self.transient) }
        }
        sqlite3_bind_int64(s, 4, Int64(bitPattern: root.cursor)); bind(s, 5, root.volumeID)
        sqlite3_bind_int(s, 6, root.initialized ? 1 : 0); try done(s)
    }
    public func setCursor(rootID: String, cursor: UInt64, initialized: Bool) throws {
        let s = try prepare("UPDATE roots SET cursor=MAX(cursor,?),initialized=? WHERE id=?"); defer { sqlite3_finalize(s) }
        sqlite3_bind_int64(s, 1, Int64(bitPattern: cursor)); sqlite3_bind_int(s, 2, initialized ? 1 : 0); bind(s, 3, rootID); try done(s)
    }
    public func removeFolder(_ id: String) throws {
        let s = try prepare("DELETE FROM roots WHERE id=?"); defer { sqlite3_finalize(s) }
        bind(s, 1, id); try done(s)
        try exec("DELETE FROM photos WHERE NOT EXISTS(SELECT 1 FROM membership WHERE photo=photos.id)")
    }
    private func readPhoto(_ s: OpaquePointer) -> PhotoEntry {
        PhotoEntry(id: text(s, 0), identity: text(s, 1), path: text(s, 2), size: sqlite3_column_int64(s, 3), modified: sqlite3_column_double(s, 4), arrival: sqlite3_column_double(s, 5), firstSeen: sqlite3_column_double(s, 6), createdAt: sqlite3_column_type(s, 9) == SQLITE_NULL ? nil : sqlite3_column_double(s, 9), contentRevision: UInt64(bitPattern: sqlite3_column_int64(s, 10)), cloud: sqlite3_column_int(s, 7) != 0, local: sqlite3_column_int(s, 8) != 0)
    }
    public func photos() throws -> [PhotoEntry] {
        try synchronizeExclusions()
        let s = try prepare("SELECT id,identity,path,size,modified,arrival,firstSeen,cloud,local,createdAt,contentRevision FROM photos WHERE EXISTS(SELECT 1 FROM membership WHERE photo=photos.id) ORDER BY createdAt DESC,id")
        defer { sqlite3_finalize(s) }
        var result: [PhotoEntry] = []; result.reserveCapacity(50_000)
        while sqlite3_step(s) == SQLITE_ROW {
            let photo = readPhoto(s)
            if !exclusions.contains(photo.path) { result.append(photo) }
        }
        return result
    }

    public func directoryPaths() throws -> [String] {
        let s = try prepare("SELECT DISTINCT path FROM directories ORDER BY path"); defer { sqlite3_finalize(s) }
        var paths: [String] = []
        while sqlite3_step(s) == SQLITE_ROW { let path = text(s, 0); if !exclusions.contains(path) { paths.append(path) } }
        return paths
    }
    public func ingestDirectories(_ paths: [String], rootID: String, generation: String) throws {
        try Task.checkCancellation()
        let s = try prepare("INSERT INTO directories VALUES(?,?,?) ON CONFLICT(root,path) DO UPDATE SET generation=excluded.generation")
        defer { sqlite3_finalize(s) }
        try exec("BEGIN IMMEDIATE")
        do {
            let exists = try prepare("SELECT 1 FROM directories WHERE path=? LIMIT 1")
            defer { sqlite3_finalize(exists) }
            for path in paths where !exclusions.contains(path) {
                if generation == "live" {
                    for key in Array(touchedDirectories.keys) { touchedDirectories[key]?.insert(path) }
                } else if touchedDirectories[generation]?.contains(path) == true { continue }
                sqlite3_reset(exists); bind(exists, 1, path)
                if sqlite3_step(exists) != SQLITE_ROW { changedDirectories.insert(path) }
                sqlite3_reset(s); bind(s, 1, rootID); bind(s, 2, path); bind(s, 3, generation); try done(s)
            }
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
    public func removeTrashedPhoto(_ photo: PhotoEntry) throws {
        protect([photo.path]); changedIDs.insert(photo.id)
        // Remove this photo from every overlapping root, never the root itself.
        let s = try prepare("DELETE FROM membership WHERE photo IN (SELECT id FROM photos WHERE id=? AND identity=? AND path=?)")
        defer { sqlite3_finalize(s) }
        bind(s, 1, photo.id); bind(s, 2, photo.identity); bind(s, 3, photo.path); try done(s)
        try exec("INSERT OR IGNORE INTO tombstones SELECT id,strftime('%s','now') FROM photos WHERE NOT EXISTS(SELECT 1 FROM membership WHERE photo=photos.id)")
    }

    public func ingest(_ photos: [PhotoEntry], rootID: String, generation: String, live: Bool = false) throws {
        try Task.checkCancellation()
        try exec("BEGIN IMMEDIATE")
        do {
            let lookup = try prepare("SELECT id,identity,path,size,modified,arrival,firstSeen,cloud,local,createdAt,contentRevision,EXISTS(SELECT 1 FROM membership WHERE photo=photos.id) FROM photos WHERE identity=? OR path=? ORDER BY (identity=?) DESC LIMIT 1")
            defer { sqlite3_finalize(lookup) }
            let write = try prepare("INSERT INTO photos(id,identity,path,size,modified,arrival,firstSeen,cloud,local,createdAt,contentRevision) VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET identity=excluded.identity,path=excluded.path,size=excluded.size,modified=excluded.modified,cloud=excluded.cloud,local=excluded.local,createdAt=excluded.createdAt,contentRevision=excluded.contentRevision")
            defer { sqlite3_finalize(write) }
            let member = try prepare("INSERT INTO membership VALUES(?,?,?) ON CONFLICT(photo,root) DO UPDATE SET generation=excluded.generation")
            defer { sqlite3_finalize(member) }
            let resurrect = try prepare("DELETE FROM tombstones WHERE photo=?")
            defer { sqlite3_finalize(resurrect) }
            for var photo in photos {
                if exclusions.contains(photo.path) { continue }
                if !live && protected(photo.path, generation: generation) { continue }
                var old: PhotoEntry?
                var visible = false
                sqlite3_reset(lookup); sqlite3_clear_bindings(lookup)
                bind(lookup, 1, photo.identity); bind(lookup, 2, photo.path); bind(lookup, 3, photo.identity)
                if sqlite3_step(lookup) == SQLITE_ROW {
                    old = readPhoto(lookup); visible = sqlite3_column_int(lookup, 11) != 0
                    photo.id = old!.id; photo.arrival = old!.arrival; photo.firstSeen = old!.firstSeen
                    // Keep legacy cache keys until content changes. Replayed/overlapping
                    // events share an ID, so they invalidate a given version only once.
                    photo.contentRevision = max(photo.contentRevision, old!.contentRevision)
                    if old!.identity != photo.identity { photo.contentRevision = max(photo.contentRevision, old!.contentRevision + 1) }
                }
                if live { protect([photo.path] + (old.map { [$0.path] } ?? [])) }
                if let old, old.path != photo.path {
                    // Destination events may precede source events. Remove stale memberships now.
                    let roots = try prepare("SELECT roots.id,roots.path FROM roots JOIN membership ON membership.root=roots.id WHERE membership.photo=?")
                    bind(roots, 1, photo.id)
                    var outside: [String] = []
                    while sqlite3_step(roots) == SQLITE_ROW {
                        if !PathScope.contains(text(roots, 1), photo.path) { outside.append(text(roots, 0)) }
                    }
                    sqlite3_finalize(roots)
                    let remove = try prepare("DELETE FROM membership WHERE photo=? AND root=?")
                    for root in outside { sqlite3_reset(remove); bind(remove, 1, photo.id); bind(remove, 2, root); try done(remove) }
                    sqlite3_finalize(remove)
                }
                if old != photo || !visible { changedIDs.insert(photo.id) }
                sqlite3_reset(write); sqlite3_clear_bindings(write)
                bind(write, 1, photo.id); bind(write, 2, photo.identity); bind(write, 3, photo.path)
                sqlite3_bind_int64(write, 4, photo.size); sqlite3_bind_double(write, 5, photo.modified)
                sqlite3_bind_double(write, 6, photo.arrival); sqlite3_bind_double(write, 7, photo.firstSeen)
                sqlite3_bind_int(write, 8, photo.cloud ? 1 : 0); sqlite3_bind_int(write, 9, photo.local ? 1 : 0)
                if let created = photo.createdAt { sqlite3_bind_double(write, 10, created) } else { sqlite3_bind_null(write, 10) }
                sqlite3_bind_int64(write, 11, Int64(bitPattern: photo.contentRevision))
                try done(write)
                sqlite3_reset(member); sqlite3_clear_bindings(member)
                bind(member, 1, photo.id); bind(member, 2, rootID); bind(member, 3, generation); try done(member)
                sqlite3_reset(resurrect); bind(resurrect, 1, photo.id); try done(resurrect)
            }
            try exec("COMMIT")
            if live { for photo in photos { DetectionMetrics.mark("catalog", path: photo.path) } }
        } catch { try? exec("ROLLBACK"); throw error }
    }

    /// Prune only successfully inspected subtrees. A permission error is never a deletion.
    public func finishScan(rootID: String, scope: String, generation: String, failedPrefixes: [String]) throws {
        try Task.checkCancellation()
        let query = try prepare("SELECT photos.id,photos.path FROM photos JOIN membership ON membership.photo=photos.id WHERE membership.root=? AND membership.generation<>?")
        defer { sqlite3_finalize(query) }
        bind(query, 1, rootID); bind(query, 2, generation)
        var removed: [String] = []
        while sqlite3_step(query) == SQLITE_ROW {
            let path = text(query, 1)
            if PathScope.contains(scope, path), !protected(path, generation: generation), !failedPrefixes.contains(where: { PathScope.contains($0, path) }) { removed.append(text(query, 0)) }
        }
        let directoryQuery = try prepare("SELECT path FROM directories WHERE root=? AND generation<>?")
        defer { sqlite3_finalize(directoryQuery) }
        bind(directoryQuery, 1, rootID); bind(directoryQuery, 2, generation)
        var removedDirectories: [String] = []
        while sqlite3_step(directoryQuery) == SQLITE_ROW {
            let path = text(directoryQuery, 0)
            if PathScope.contains(scope, path), touchedDirectories[generation]?.contains(path) != true, !failedPrefixes.contains(where: { PathScope.contains($0, path) }) { removedDirectories.append(path) }
        }
        try exec("BEGIN IMMEDIATE")
        do {
            let directoryDelete = try prepare("DELETE FROM directories WHERE root=? AND path=?")
            defer { sqlite3_finalize(directoryDelete) }
            changedDirectories.formUnion(removedDirectories)
            changedIDs.formUnion(removed)
            for path in removedDirectories { sqlite3_reset(directoryDelete); bind(directoryDelete, 1, rootID); bind(directoryDelete, 2, path); try done(directoryDelete) }
            let s = try prepare("DELETE FROM membership WHERE photo=? AND root=?"); defer { sqlite3_finalize(s) }
            for id in removed { sqlite3_reset(s); bind(s, 1, id); bind(s, 2, rootID); try done(s) }
            // Keep invisible identities briefly: rename/move events can arrive in different
            // batches or roots. Reappearance must recover the original arrival and selection.
            try exec("INSERT OR IGNORE INTO tombstones SELECT id,strftime('%s','now') FROM photos WHERE NOT EXISTS(SELECT 1 FROM membership WHERE photo=photos.id)")
            try exec("DELETE FROM photos WHERE id IN (SELECT photo FROM tombstones WHERE removed < strftime('%s','now') - 2592000)")
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
    public func removeFile(path: String, rootID: String) throws {
        protect([path])
        let ids = try prepare("SELECT id FROM photos WHERE path=?")
        defer { sqlite3_finalize(ids) }; bind(ids, 1, path)
        while sqlite3_step(ids) == SQLITE_ROW { changedIDs.insert(text(ids, 0)) }
        let s = try prepare("DELETE FROM membership WHERE root=? AND photo IN (SELECT id FROM photos WHERE path=?)")
        defer { sqlite3_finalize(s) }; bind(s, 1, rootID); bind(s, 2, path); try done(s)
        try exec("INSERT OR IGNORE INTO tombstones SELECT id,strftime('%s','now') FROM photos WHERE NOT EXISTS(SELECT 1 FROM membership WHERE photo=photos.id)")
    }
    public func containsFile(path: String) throws -> Bool {
        let s = try prepare("SELECT 1 FROM photos WHERE path=? LIMIT 1")
        defer { sqlite3_finalize(s) }; bind(s, 1, path)
        return sqlite3_step(s) == SQLITE_ROW
    }
    public func hasDirectory(path: String, rootID: String) throws -> Bool {
        let s = try prepare("SELECT 1 FROM directories WHERE path=? AND root=?")
        defer { sqlite3_finalize(s) }; bind(s, 1, path); bind(s, 2, rootID)
        return sqlite3_step(s) == SQLITE_ROW
    }
    public func missingCreationDates(rootID: String) throws -> [PhotoEntry] {
        let s = try prepare("SELECT id,identity,path,size,modified,arrival,firstSeen,cloud,local,createdAt,contentRevision FROM photos WHERE createdAt IS NULL AND EXISTS(SELECT 1 FROM membership WHERE photo=photos.id AND root=?)")
        defer { sqlite3_finalize(s) }; bind(s, 1, rootID)
        var result: [PhotoEntry] = []
        while sqlite3_step(s) == SQLITE_ROW { let photo = readPhoto(s); if !exclusions.contains(photo.path) { result.append(photo) } }
        return result
    }
    public func updateCreationDate(_ photo: PhotoEntry, date: Double) throws {
        guard !exclusions.contains(photo.path) else { return }
        let s = try prepare("UPDATE photos SET createdAt=? WHERE id=? AND identity=? AND path=? AND createdAt IS NULL")
        defer { sqlite3_finalize(s) }; sqlite3_bind_double(s, 1, date)
        bind(s, 2, photo.id); bind(s, 3, photo.identity); bind(s, 4, photo.path); try done(s)
        if sqlite3_changes(db) > 0 { changedIDs.insert(photo.id) }
    }
    public func drainChanges() throws -> CatalogDelta {
        try synchronizeExclusions()
        var delta = CatalogDelta()
        let s = try prepare("SELECT id,identity,path,size,modified,arrival,firstSeen,cloud,local,createdAt,contentRevision FROM photos WHERE id=? AND EXISTS(SELECT 1 FROM membership WHERE photo=photos.id)")
        defer { sqlite3_finalize(s) }
        for id in changedIDs {
            sqlite3_reset(s); bind(s, 1, id)
            if sqlite3_step(s) == SQLITE_ROW, !exclusions.contains(text(s, 2)) { delta.photos.append(readPhoto(s)) }
            else { delta.removedIDs.insert(id) }
        }
        let d = try prepare("SELECT 1 FROM directories WHERE path=? LIMIT 1")
        defer { sqlite3_finalize(d) }
        for path in changedDirectories {
            sqlite3_reset(d); bind(d, 1, path)
            if sqlite3_step(d) == SQLITE_ROW, !exclusions.contains(path) { delta.addedDirectories.insert(path) }
            else { delta.removedDirectories.insert(path) }
        }
        changedIDs.removeAll(keepingCapacity: true); changedDirectories.removeAll(keepingCapacity: true)
        return delta
    }
    public func wasImported(_ photo: PhotoEntry) throws -> Bool {
        let s = try prepare("SELECT 1 FROM imports WHERE photo=? AND version=?"); defer { sqlite3_finalize(s) }
        bind(s, 1, photo.id); bind(s, 2, photo.version); return sqlite3_step(s) == SQLITE_ROW
    }
    public func markImported(_ photo: PhotoEntry) throws {
        let s = try prepare("INSERT OR REPLACE INTO imports VALUES(?,?,?)"); defer { sqlite3_finalize(s) }
        bind(s, 1, photo.id); bind(s, 2, photo.version); sqlite3_bind_double(s, 3, Date().timeIntervalSince1970); try done(s)
    }
}

extension Catalog {
    /// Run before Catalog.init can migrate an existing database, including WAL frames.
    @discardableResult
    public static func protectUpgrade(at url: URL, build: Int) throws -> URL? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let target = backupURL(url, name: "before-launch-\(build)")
        if FileManager.default.fileExists(atPath: target.path) { return target }
        var source: OpaquePointer?
        defer { sqlite3_close(source) }
        guard sqlite3_open_v2(url.path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw CatalogError.sqlite("No se pudo leer el catálogo anterior.")
        }
        try snapshot(source, target)
        return target
    }

    private static func backupURL(_ url: URL, name: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("Backups").appendingPathComponent(name+".sqlite")
    }

    @discardableResult
    public func backupForUpdate(build: Int) throws -> URL {
        guard let filename = sqlite3_db_filename(db, "main") else { throw CatalogError.sqlite("Catálogo no disponible") }
        let target = Self.backupURL(URL(fileURLWithPath:String(cString:filename)),name:"before-update-\(build)")
        try Self.snapshot(db, target)
        return target
    }

    private static func snapshot(_ source: OpaquePointer?, _ target: URL) throws {
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        var copy: OpaquePointer?
        defer {
            sqlite3_close(copy)
            for suffix in ["","-wal","-shm","-journal"] { try? fm.removeItem(atPath:tmp.path+suffix) }
        }
        let failure = CatalogError.sqlite("No se pudo guardar una copia verificada del catálogo. Comprueba el espacio disponible y los permisos.")
        guard sqlite3_open(tmp.path,&copy) == SQLITE_OK, let task = sqlite3_backup_init(copy,"main",source,"main") else { throw failure }
        let result = sqlite3_backup_step(task,-1)
        guard sqlite3_backup_finish(task) == SQLITE_OK, result == SQLITE_DONE,
              sqlite3_exec(copy,"PRAGMA journal_mode=DELETE",nil,nil,nil) == SQLITE_OK else { throw failure }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(copy,"PRAGMA quick_check",-1,&stmt,nil) == SQLITE_OK else { throw failure }
        let valid = sqlite3_step(stmt) == SQLITE_ROW && String(cString:sqlite3_column_text(stmt,0)) == "ok"
        sqlite3_finalize(stmt)
        guard valid, sqlite3_close(copy) == SQLITE_OK else { throw failure }
        copy = nil
        guard rename(tmp.path,target.path) == 0 else { throw failure }
    }
}
