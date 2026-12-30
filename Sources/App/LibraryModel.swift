import AppKit
import SwiftUI
import Photos
import CoreServices

struct FolderNode: Identifiable {
    var id: String
    var title: String
    var count: Int
    var children: [FolderNode]?

    // Counts include descendants. Keep empty branches cataloged for future arrivals.
    var visibleChildren: [FolderNode]? {
        let visible = children?.filter { $0.count > 0 } ?? []
        return visible.isEmpty ? nil : visible
    }
}

@MainActor final class LibraryModel: ObservableObject {
    @Published var deviceID: String?
    lazy var devices = SDLibraryModel(library: self, catalog: catalog)
    @Published var roots: [WatchedFolder] = []
    @Published var excludedFolders: [ExcludedFolder] = []
    @Published var showingExclusions = false
    @Published var showingPhotoPath = false
    @Published var photoPathText = ""
    @Published private(set) var photoNavigationRevision = 0
    private var pendingPhotoPath: String?
    @Published var changingExclusions = false
    @Published var exclusionNotice: String?
    private var appliedExclusionRevision: UInt64 = .max
    var exclusionPolicy: ExclusionPolicy? { catalog?.exclusions }
    @Published var entries: [PhotoEntry] = []
    @Published var folders: [FolderNode] = []
    var visibleFolders: [FolderNode] { folders.filter { $0.count > 0 } }
    @Published var selectedID: String? {
        didSet {
            if selectedID != oldValue {
                selectedIDs = Set(selectedID.map { [$0] } ?? [])
                selectionAnchor = selectedID
            }
        }
    }
    @Published private(set) var selectedIDs: Set<String> = []
    private var selectionAnchor: String?
    var selectionColumns = 1
    @Published var selectedFolder: String?
    @Published var grid = false
    @Published var photoFullscreen = false
    lazy var fullScreenViewer = PhotoFullscreenController(model: self)
    @Published var status = "Abriendo catálogo…"
    @Published var rootProblems: [String: String] = [:]
    @Published var scanning = false
    @Published var preparing = false
    @Published var preparationPaused = false
    @Published var preparationStatus = ""
    @Published var preparationFailures = 0
    @Published var newCount = 0
    @Published var importing = false
    // `trashing` only protects the confirmation sheet, never the background queue.
    @Published var trashing = false
    @Published private(set) var pendingTrashCount = 0
    @Published var trashNotice: String?
    @Published private(set) var waitingToQuit = false
    @Published var showingTrashQuit = false
    private var catalogTrashFailures: [String: String] = [:]
    var onTrashQueueDrained: (() -> Void)?
    private var trashQueue: [PhotoEntry] = []
    private var pendingTrash: [String: PhotoEntry] = [:]
    private var hiddenTrashIdentities = Set<String>()
    private var trashWorker: Task<Void, Never>?
    private(set) var activeTrashID: String?
    private let trashOperation: @Sendable (PhotoEntry, [String]) async throws -> Void
    @Published var importStatus = "Añadiendo…"
    @Published var notice: String?
    @Published var errorMessage: String?
    @Published var revision = 0
    @Published private(set) var accessRevision = 0
    @Published private(set) var restoringAccess = true
    private(set) var allEntries: [PhotoEntry] = []
    private(set) var indices: [String: Int] = [:]
    var scrollPositions: [String: CGPoint] = [:]
    private var folderSelections: [String: String] = [:]
    private let catalog: Catalog?
    @Published var lostAccess = Set<String>()

    func protectUpdate(build: Int) async throws {
        guard let catalog else { throw CatalogError.sqlite("Catálogo no disponible") }
        try await catalog.backupForUpdate(build:build)
    }
    private let scanner: FolderScanner?
    private var checkpoints: [String: UInt64] = [:]
    private var watchers: [String: FileWatcher] = [:]
    private var accessURLs: [String: URL] = [:]
    private var scanTasks: [String: Task<Void, Never>] = [:]
    private var scanGenerations: [String: UUID] = [:]
    private var retryScopes: [String: [String]] = [:]
    private var pending: [String: (scopes: [String], cursor: UInt64)] = [:]
    private var debounce: [String: Task<Void, Never>] = [:]
    private var eventGenerations: [String: UUID] = [:]
    private var eventTasks: [String: Task<Void, Never>] = [:]
    private var eventBatches: [String: [FileChanges]] = [:]
    private var backfillPending = Set<String>()
    private var backfillGenerations: [String: UUID] = [:]
    private var backfillTasks: [String: Task<Void, Never>] = [:]
    private var newPhotoIDs = Set<String>()
    private var photosByID: [String: PhotoEntry] = [:]
    private var folderCounts: [String: Int] = [:]
    private var folderChildren: [String: Set<String>] = [:]
    private var snapshotLoaded = false
    private var refreshing = false
    private var refreshRequested = false
    private var preparationTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var prepared = Set<String>()
    private var failedPreparation = Set<String>()
    private var lastRefresh = Date.distantPast
    private var refreshTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var bootstrapped = false
    private var folderPanel: NSOpenPanel?
    private var rootTimer: Timer?
    private var checkingRoots = false
    private var deleteKeyMonitor: Any?
    private var knownFolderPaths = Set<String>()
    private var refreshGeneration = 0

    var selected: PhotoEntry? { selectedID.flatMap { indices[$0] }.map { entries[$0] } }
    var selectionIndex: Int? { selectedID.flatMap { indices[$0] } }
    var countLabel: String { entries.count.formatted(.number.locale(Locale(identifier: "es_ES"))) }
    var folderTitle: String { selectedFolder.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Todas las fotos" }

    init(trashOperation: @escaping @Sendable (PhotoEntry, [String]) async throws -> Void = { photo, roots in try await TrashFileOperation.send(photo, roots: roots) }) {
        self.trashOperation = trashOperation
        preparationPaused = UserDefaults.standard.bool(forKey: "preparationPaused")
        do {
            let directory = ProcessInfo.processInfo.environment["PHOTO_FOLDERS_DATA"].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FotosDeCarpetas", isDirectory: true)
            let catalogURL = directory.appendingPathComponent("Catalogo.sqlite")
            if let build = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") {
                try Catalog.protectUpgrade(at:catalogURL, build:build)
            }
            let catalog = try Catalog(url: catalogURL)
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("es.pavlenka.FotosDeCarpetas")
            self.catalog = catalog; self.scanner = FolderScanner(catalog: catalog, excludedPaths: [directory.path, cache.path])
        } catch { catalog = nil; scanner = nil; errorMessage = "No se puede abrir el catálogo: \(error.localizedDescription)" }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkUnavailableRoots() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkUnavailableRoots() }
        })
        rootTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkUnavailableRoots() }
        }
        deleteKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.deviceID != nil { return event }
            if self?.fullScreenViewer.handleKey(event) == true { return nil }
            if event.keyCode == 9,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               NSApp.keyWindow?.identifier?.rawValue == "main",
               NSApp.keyWindow?.attachedSheet == nil, NSApp.modalWindow == nil,
               !(NSApp.keyWindow?.firstResponder is NSTextView),
               !(NSApp.keyWindow?.firstResponder is NSTextField) {
                if !event.isARepeat { self?.pastePhotoPath() }
                return nil
            }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if let self, !self.photoFullscreen,
               [123, 124, 125, 126].contains(event.keyCode),
               modifiers.isEmpty || modifiers == .shift,
               NSApp.keyWindow?.identifier?.rawValue == "main",
               NSApp.keyWindow?.attachedSheet == nil, NSApp.modalWindow == nil,
               !(NSApp.keyWindow?.firstResponder is NSTextView),
               !(NSApp.keyWindow?.firstResponder is NSTextField),
               !(NSApp.keyWindow?.firstResponder is NSOutlineView),
               !(NSApp.keyWindow?.firstResponder is NSTableView),
               self.grid || event.keyCode == 123 || event.keyCode == 124 {
                let delta = event.keyCode == 123 ? -1 : event.keyCode == 124 ? 1 : event.keyCode == 125 ? self.selectionColumns : -self.selectionColumns
                self.move(delta, extending: modifiers == .shift)
                return nil
            }
            guard event.keyCode == 51,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  NSApp.keyWindow?.identifier?.rawValue == "main",
                  NSApp.keyWindow?.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  !(NSApp.keyWindow?.firstResponder is NSTextView) else { return event }
            if !event.isARepeat { self?.trashSelected() }
            return nil
        }
        Task { await bootstrap() }
        devices.start()
    }
    private func bootstrap() async {
        defer {
            restoringAccess = false; revision += 1; startPreparation()
            if let path = pendingPhotoPath { pendingPhotoPath = nil; goToPhoto(path) }
        }
        guard let catalog else { status = "Catálogo no disponible"; return }
        do {
            try await ImagePipeline.shared.setPolicy(catalog.exclusions)
            roots = try await catalog.folders()
            checkpoints = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0.cursor) })
            rebuildFolders()
            await refresh(initial: true)
            status = "Comprobando carpetas…"
            try await catalog.resolveExclusions()
            for root in roots { await activate(root) }
            bootstrapped = true
            if roots.isEmpty { status = "Elige tus carpetas para empezar" }
            else if !lostAccess.isEmpty { status = "Hay carpetas sin acceso" }
            else if scanTasks.isEmpty { status = "Actualizado" }
            startPreparation()
        } catch { errorMessage = error.localizedDescription }
    }
    func chooseFolders(replacing rootID: String? = nil) {
        if let rootID, let root = roots.first(where: { $0.id == rootID }), hasPendingTrash(in: root.path) { return }
        guard folderPanel == nil else { folderPanel?.makeKeyAndOrderFront(nil); return }
        let panel = NSOpenPanel()
        folderPanel = panel
        panel.title = rootID == nil ? "Carpetas que quieres tener a la vista" : "Restablecer acceso a la carpeta"
        panel.message = "Incluiremos las imágenes de estas carpetas y sus subcarpetas. También puedes elegir carpetas de iCloud Drive."
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = rootID == nil
        panel.prompt = rootID == nil ? "Vigilar carpeta" : "Restablecer acceso"
        if let rootID, let root = roots.first(where: { $0.id == rootID }) { panel.directoryURL = root.url }
        panel.begin { [weak self] response in
            self?.folderPanel = nil
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                for url in urls { await self?.addFolder(url, replacing: rootID) }
            }
        }
    }
    private func addFolder(_ url: URL, replacing rootID: String?) async {
        guard let catalog else { return }
        let chosenPath = url.resolvingSymlinksInPath().path
        if let rootID {
            guard let existing = roots.first(where: { $0.id == rootID }), !hasPendingTrash(in: existing.path), existing.path == chosenPath else {
                errorMessage = "Para restablecer el acceso, elige la misma carpeta que aparece en la barra lateral. Para vigilar otra carpeta, usa Añadir carpeta."
                return
            }
        }
        // Legacy duplicate rows must not prevent renewing the displayed folder's access.
        if rootID == nil && roots.contains(where: { $0.path == chosenPath }) {
            errorMessage = "Esta carpeta ya está vigilada. Selecciónala en la barra lateral."
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            let values = try url.resourceValues(forKeys: [.volumeUUIDStringKey])
            try await Task.detached { _ = try FileManager.default.contentsOfDirectory(atPath:chosenPath) }.value
            let root = WatchedFolder(id: rootID ?? UUID().uuidString, path: chosenPath, bookmark: bookmark, volumeID: values.volumeUUIDString ?? "")
            try await catalog.saveFolder(root)
            if let rootID, let index = roots.firstIndex(where: { $0.id == rootID }) {
                stopRoot(rootID)
                roots[index] = root
            } else {
                roots.append(root)
            }
            rebuildFolders()
            await activate(root)
        } catch { errorMessage = "No se puede añadir la carpeta: \(error.localizedDescription)" }
    }
    func ensureImportDestination(_ url: URL) async throws {
        guard let catalog else { throw SDImportError.message("El catálogo no está disponible.") }
        guard !catalog.exclusions.contains(url.path) else { throw SDImportError.message("El destino está excluido de Luma.") }
        if roots.contains(where: { PathScope.contains($0.path, url.path) && rootProblems[$0.id] == nil }) { return }
        let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let values = try url.resourceValues(forKeys: [.volumeUUIDStringKey])
        let existing = roots.first { $0.path == url.path }
        let root = WatchedFolder(id: existing?.id ?? UUID().uuidString, path: url.path, bookmark: bookmark, volumeID: values.volumeUUIDString ?? "")
        try await catalog.saveFolder(root)
        if let index = roots.firstIndex(where: { $0.id == root.id }) { roots[index] = root } else { roots.append(root) }
        rebuildFolders(); await activate(root)
    }
    private func activate(_ original: WatchedFolder) async {
        guard let catalog else { return }
        do {
            var root = original
            root.cursor = max(root.cursor, checkpoints[root.id] ?? 0)
            var stale = false
            let url = try URL(resolvingBookmarkData: root.bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            let granted = url.startAccessingSecurityScopedResource()
            if Bundle.main.bundleIdentifier != nil && !granted && !FileManager.default.isReadableFile(atPath:url.path) {
                throw PhotoError.unavailable
            }
            accessURLs[root.id]?.stopAccessingSecurityScopedResource(); accessURLs[root.id] = url
            let moved = root.path != url.path
            root.path = url.resolvingSymlinksInPath().path
            if stale { root.bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) }
            let rootURL = url
            let volume = try await Task.detached(priority: .utility) {
                _ = try FileManager.default.contentsOfDirectory(atPath: rootURL.path)
                return try rootURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ?? ""
            }.value
            let needsFull = !root.initialized || root.cursor == 0 || root.volumeID != volume || moved
            root.volumeID = volume
            if let index = roots.firstIndex(where: { $0.id == root.id }) { roots[index] = root }
            try await catalog.saveFolder(root)
            try await catalog.resolveExclusions()
            await refresh(initial: true)
            rootProblems.removeValue(forKey: root.id)
            lostAccess.remove(root.id)
            failedPreparation.removeAll()
            preparationFailures = 0
            startPreparation()
            // The cached catalog can be shown before bookmarks finish activating.
            // Retry image requests that ran without access, even when no file changed.
            accessRevision += 1
            revision += 1
            let baseline = FSEventsGetCurrentEventId()
            let id = root.id
            watchers[id]?.stop()
            let watchPath = root.path
            let watchCursor = needsFull ? baseline : root.cursor
            let watcher = try await Task.detached(priority: .utility) { [weak self] in
                try FileWatcher(root: watchPath, since: watchCursor) { [weak self] changes in
                    Task { @MainActor in self?.received(changes, rootID: id) }
                }
            }.value
            guard roots.contains(where: { $0.id == id }) else { watcher.stop(); return }
            watchers[id] = watcher
            if needsFull { enqueue(rootID: id, scopes: [root.path], cursor: baseline) }
            startBackfill(root)
        } catch {
            if exclusionPolicy?.contains(original.path) != true {
                if accessURLs[original.id] == nil || !FileManager.default.isReadableFile(atPath:original.path) { lostAccess.insert(original.id) }
                rootProblems[original.id] = error.localizedDescription; status = "Hay carpetas sin acceso"
            }
        }
    }
    private func startBackfill(_ root: WatchedFolder) {
        guard backfillTasks[root.id] == nil, let scanner, let catalog else { return }
        let generation = UUID(); backfillGenerations[root.id] = generation
        backfillTasks[root.id] = Task {
            do {
                try await scanner.backfillCreationDates(root: root) { [weak self] in
                    await self?.backfillProgress()
                }
                if try await catalog.missingCreationDates(rootID: root.id).isEmpty { backfillPending.remove(root.id) }
                else { backfillPending.insert(root.id) }
                await refresh(initial: true)
            } catch is CancellationError {} catch { backfillPending.insert(root.id); rootProblems[root.id] = error.localizedDescription }
            guard backfillGenerations[root.id] == generation else { return }
            backfillGenerations.removeValue(forKey: root.id); backfillTasks.removeValue(forKey: root.id)
        }
    }
    private func backfillProgress() {
        if Date().timeIntervalSince(lastRefresh) > 0.1, refreshTask == nil {
            refreshTask = Task { await refresh(initial: true); refreshTask = nil }
        }
    }
    private func received(_ changes: FileChanges, rootID: String) {
        guard roots.contains(where: { $0.id == rootID }) else { return }
        eventBatches[rootID, default: []].append(changes)
        guard eventTasks[rootID] == nil, let scanner else { return }
        let eventGeneration = UUID(); eventGenerations[rootID] = eventGeneration
        eventTasks[rootID] = Task {
            // A fixed window, never restarted by new events: continuous writes cannot starve discovery.
            try? await Task.sleep(nanoseconds: 25_000_000)
            while !Task.isCancelled, let batches = eventBatches.removeValue(forKey: rootID),
                  let root = roots.first(where: { $0.id == rootID }) {
                let events = batches.flatMap(\.events)
                let cursor = batches.map(\.cursor).max() ?? root.cursor
                do {
                    var scopes = try await scanner.reconcile(root: root, events: events) { [weak self] in
                        await self?.refresh()
                    }
                    if batches.contains(where: \.fullScan) { scopes = [root.path] }
                    try Task.checkCancellation()
                    await refresh()
                    // This checkpoint stays behind any older scan or failed reconciliation.
                    enqueue(rootID: rootID, scopes: scopes, cursor: cursor)
                } catch is CancellationError { break }
                catch { enqueue(rootID: rootID, scopes: [root.path], cursor: cursor) }
            }
            guard eventGenerations[rootID] == eventGeneration else { return }
            eventGenerations.removeValue(forKey: rootID); eventTasks.removeValue(forKey: rootID)
        }
    }
    private func enqueue(rootID: String, scopes: [String], cursor: UInt64) {
        let existing = pending[rootID] ?? ([], 0)
        pending[rootID] = (PathScope.compact(existing.scopes + scopes + (retryScopes[rootID] ?? [])), max(existing.cursor, cursor))
        guard scanTasks[rootID] == nil else { return }
        launchScan(rootID)
    }
    private func launchScan(_ rootID: String) {
        guard scanTasks[rootID] == nil, let scanner, let catalog else { return }
        let runID = UUID()
        scanGenerations[rootID] = runID
        scanTasks[rootID] = Task {
            var performedScan = false
            while let work = pending.removeValue(forKey: rootID), let root = roots.first(where: { $0.id == rootID }), !Task.isCancelled {
                let scopes = PathScope.compact(work.scopes + (retryScopes[rootID] ?? []))
                if !scopes.isEmpty { performedScan = true; scanning = true; status = root.initialized ? "Actualizando…" : "Buscando fotos…" }
                var succeeded = true
                do {
                    for scope in scopes {
                        let report = try await scanner.scan(root: root, scope: scope) { [weak self] count in
                            await self?.scanProgress(count, initial: !root.initialized)
                        }
                        if !report.completed {
                            succeeded = false
                            rootProblems[rootID] = report.failures.values.first ?? "Exploración incompleta"
                        }
                    }
                    try Task.checkCancellation()
                    if succeeded {
                        retryScopes.removeValue(forKey: rootID)
                        rootProblems.removeValue(forKey: rootID)
                        // Commit the event checkpoint only after every subtree has been reconciled.
                        let checkpoint = max(checkpoints[rootID] ?? root.cursor, work.cursor)
                        try await catalog.setCursor(rootID: rootID, cursor: checkpoint, initialized: true)
                        checkpoints[rootID] = checkpoint
                        if let index = roots.firstIndex(where: { $0.id == rootID }), !roots[index].initialized { roots[index].cursor = work.cursor; roots[index].initialized = true }
                    } else {
                        retryScopes[rootID] = PathScope.compact(work.scopes + (retryScopes[rootID] ?? []))
                    }
                    await refresh(initial: !root.initialized)
                } catch is CancellationError { break }
                catch { rootProblems[rootID] = error.localizedDescription; retryScopes[rootID] = work.scopes }
            }
            guard scanGenerations[rootID] == runID else { return }
            scanGenerations.removeValue(forKey: rootID)
            scanTasks.removeValue(forKey: rootID)
            if performedScan {
                scanning = !scanTasks.isEmpty
                status = scanning ? "Actualizando…" : (rootProblems.isEmpty ? "Actualizado" : "Revisión incompleta · consulta las carpetas")
                startPreparation()
            }
        }
    }
    private func scanProgress(_ count: Int, initial: Bool) {
        status = initial ? "Buscando fotos · \(count.formatted()) encontradas" : "Actualizando carpetas…"
        if Date().timeIntervalSince(lastRefresh) > 0.1, refreshTask == nil {
            refreshTask = Task { await refresh(initial: initial); refreshTask = nil }
        }
    }
    private func refresh(initial: Bool = false) async {
        guard let catalog else { return }
        if refreshing { refreshRequested = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshRequested = false
            do {
                try await synchronizeExclusionState()
                let generation = refreshGeneration
                if !snapshotLoaded {
                    let updated = try await catalog.photos()
                    let directories = try await catalog.directoryPaths()
                    guard generation == refreshGeneration else { refreshRequested = true; continue }
                    let presentIdentities = Set(updated.map(\.identity))
                    for (id, identity) in catalogTrashFailures where !presentIdentities.contains(identity) {
                        hiddenTrashIdentities.remove(identity); catalogTrashFailures.removeValue(forKey: id)
                    }
                    allEntries = updated.filter { !hiddenTrashIdentities.contains($0.identity) }; photosByID = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })
                    knownFolderPaths = Set(directories); snapshotLoaded = true
                    applyFilter(); rebuildFolders()
                }
                let delta = try await catalog.drainChanges()
                guard generation == refreshGeneration else { snapshotLoaded = false; refreshRequested = true; continue }
                if !delta.isEmpty { apply(delta, countNew: !initial) }
                lastRefresh = Date()
            } catch { errorMessage = error.localizedDescription }
        } while refreshRequested
    }
    private func apply(_ incoming: CatalogDelta, countNew: Bool) {
        for id in incoming.removedIDs {
            if let identity = catalogTrashFailures.removeValue(forKey: id) { hiddenTrashIdentities.remove(identity) }
        }
        var delta = incoming
        let blocked = delta.photos.filter { exclusionPolicy?.contains($0.path) == true || hiddenTrashIdentities.contains($0.identity) }
        delta.removedIDs.formUnion(blocked.map(\.id))
        delta.photos.removeAll { exclusionPolicy?.contains($0.path) == true || hiddenTrashIdentities.contains($0.identity) }
        let blockedDirectories = delta.addedDirectories.filter { exclusionPolicy?.contains($0) == true }
        delta.addedDirectories.subtract(blockedDirectories)
        delta.removedDirectories.formUnion(blockedDirectories)
        let changedIDs = delta.removedIDs.union(delta.photos.map(\.id))
        var counts: [String: Int] = [:]
        func ancestors(_ photo: PhotoEntry, amount: Int) {
            let roots = Set(roots.map(\.path)); var path = photo.folder
            while roots.contains(where: { PathScope.contains($0, path) }) {
                counts[path, default: 0] += amount
                let next = (path as NSString).deletingLastPathComponent
                if next == path { break }; path = next
            }
        }
        for id in changedIDs {
            if let old = photosByID.removeValue(forKey: id) { ancestors(old, amount: -1) }
        }
        let oldIDs = Set(allEntries.map(\.id))
        for photo in delta.photos {
            if countNew && !oldIDs.contains(photo.id) { newPhotoIDs.insert(photo.id) }
            photosByID[photo.id] = photo; ancestors(photo, amount: 1)
        }
        newPhotoIDs.subtract(delta.removedIDs); newCount = newPhotoIDs.count
        let additions = delta.photos.sorted(by: PhotoEntry.creationOrder)
        let remaining = allEntries.filter { !changedIDs.contains($0.id) }
        var merged: [PhotoEntry] = []; merged.reserveCapacity(remaining.count + additions.count)
        var i = 0; var j = 0
        while i < remaining.count && j < additions.count {
            if PhotoEntry.creationOrder(remaining[i], additions[j]) { merged.append(remaining[i]); i += 1 }
            else { merged.append(additions[j]); j += 1 }
        }
        merged.append(contentsOf: remaining.dropFirst(i)); merged.append(contentsOf: additions.dropFirst(j))
        allEntries = merged
        let added = delta.addedDirectories.subtracting(knownFolderPaths)
        let removed = delta.removedDirectories.intersection(knownFolderPaths)
        knownFolderPaths.formUnion(added); knownFolderPaths.subtract(removed)
        for (path, amount) in counts { folderCounts[path, default: 0] += amount }
        var dirty = Set(counts.filter { $0.value != 0 }.map(\.key))
        var structural = Set<String>()
        let rootPaths = Set(roots.map(\.path))
        func include(_ folder: String) {
            for root in rootPaths where PathScope.contains(root, folder) {
                var path = folder
                while path != root && PathScope.contains(root, path) {
                    let parent = (path as NSString).deletingLastPathComponent
                    if folderChildren[parent, default: []].insert(path).inserted { structural.insert(parent) }
                    dirty.insert(path); dirty.insert(parent); path = parent
                }
            }
        }
        for path in added { include(path) }
        for path in removed {
            let parent = (path as NSString).deletingLastPathComponent
            folderChildren[parent]?.remove(path); folderChildren.removeValue(forKey: path)
            structural.insert(parent)
            var ancestor = parent
            while rootPaths.contains(where: { PathScope.contains($0, ancestor) }) {
                dirty.insert(ancestor)
                let next = (ancestor as NSString).deletingLastPathComponent
                if next == ancestor { break }; ancestor = next
            }
        }
        if let selectedFolder, !removed.isEmpty { include(selectedFolder) }
        func makeNode(_ path: String) -> FolderNode {
            let nested = (folderChildren[path] ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(makeNode)
            return FolderNode(id: path, title: (path as NSString).lastPathComponent, count: folderCounts[path] ?? 0, children: nested.isEmpty ? nil : nested)
        }
        func update(_ nodes: inout [FolderNode]) {
            for index in nodes.indices where dirty.contains(nodes[index].id) {
                let path = nodes[index].id
                nodes[index].count = folderCounts[path] ?? 0
                var nested = nodes[index].children ?? []
                if structural.contains(path) {
                    let old = Dictionary(uniqueKeysWithValues: nested.map { ($0.id, $0) })
                    nested = (folderChildren[path] ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { old[$0] ?? makeNode($0) }
                }
                update(&nested)
                nodes[index].children = nested.isEmpty ? nil : nested
            }
        }
        if !dirty.isEmpty { update(&folders) }
        applyFilter()
        for photo in delta.photos { DetectionMetrics.mark("published", path: photo.path) }
        if !delta.photos.isEmpty { startPreparation() }
    }
    private func applyFilter() {
        allEntries.removeAll { exclusionPolicy?.contains($0.path) == true }
        if let folder = selectedFolder, exclusionPolicy?.contains(folder) == true { selectedFolder = nil }
        entries = selectedFolder.map { folder in allEntries.filter { PathScope.contains(folder, $0.path) } } ?? allEntries
        indices = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, $0.offset) })
        let retained = selectedIDs.intersection(indices.keys)
        if selectedID == nil || indices[selectedID!] == nil {
            selectedID = entries.first(where: { retained.contains($0.id) })?.id ?? entries.first?.id
        }
        selectedIDs = retained.isEmpty ? Set(selectedID.map { [$0] } ?? []) : retained
        if selectionAnchor.flatMap({ indices[$0] }) == nil { selectionAnchor = selectedID }
        revision += 1
    }
    private func rebuildFolders() {
        var counts: [String: Int] = [:]
        var children: [String: Set<String>] = [:]
        let rootPaths = Set(roots.map(\.path))
        func include(_ folder: String, root: String) {
            var path = folder
            while path != root && PathScope.contains(root, path) {
                let parent = (path as NSString).deletingLastPathComponent
                children[parent, default: []].insert(path)
                path = parent
            }
        }
        // Directories are cataloged independently of photos so an empty folder remains visible.
        for path in knownFolderPaths where exclusionPolicy?.contains(path) != true {
            for root in rootPaths where PathScope.contains(root, path) { include(path, root: root) }
        }
        for photo in allEntries {
            var counted = Set<String>()
            for root in rootPaths where PathScope.contains(root, photo.path) {
                include(photo.folder, root: root)
                var path = photo.folder
                while PathScope.contains(root, path) {
                    if counted.insert(path).inserted { counts[path, default: 0] += 1 }
                    if path == root { break }
                    path = (path as NSString).deletingLastPathComponent
                }
            }
        }
        // Keep the selected folder stable while a filesystem update is being reconciled.
        if let selectedFolder {
            for root in rootPaths where PathScope.contains(root, selectedFolder) { include(selectedFolder, root: root) }
        }
        folderCounts = counts; folderChildren = children
        func node(_ path: String) -> FolderNode {
            let nested = (children[path] ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(node)
            return FolderNode(id: path, title: (path as NSString).lastPathComponent, count: counts[path] ?? 0, children: nested.isEmpty ? nil : nested)
        }
        var seen = Set<String>()
        folders = roots.filter { exclusionPolicy?.contains($0.path) != true && seen.insert($0.path).inserted }.map { node($0.path) }
    }
    func pastePhotoPath(from pasteboard: NSPasteboard = .general) {
        // Finder supplies file URLs. Do not also interpret its text representation.
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty {
            guard urls.count == 1 else { pendingPhotoPath = nil; notice = "Pega una sola ruta de foto."; return }
            goToPhoto(urls[0].absoluteString)
        } else {
            goToPhoto(pasteboard.string(forType: .string) ?? "")
        }
    }

    func goToPhoto(_ input: String) {
        pendingPhotoPath = nil
        do {
            let path = try PhotoPathInput.normalize(input)
            if restoringAccess { pendingPhotoPath = path; return }
            guard let policy = exclusionPolicy else { notice = "El catálogo no está disponible."; return }
            guard !policy.inspectAncestors(of: path), !policy.contains(path) else {
                notice = "Esta foto está en una carpeta excluida de Luma."; return
            }
            guard let photo = allEntries.first(where: { $0.path == path }) else {
                notice = "Esta foto no está en la biblioteca de Luma."; return
            }
            guard !policy.contains(photo.path) else { notice = "Esta foto está en una carpeta excluida de Luma."; return }
            notice = nil
            selectFolder(nil)
            select(photo.id)
            grid = false
            photoNavigationRevision += 1
        } catch { notice = error.localizedDescription }
    }

    func selectFolder(_ path: String?) {
        guard path != selectedFolder else { return }
        folderSelections[selectedFolder ?? "__all"] = selectedID
        selectedFolder = path
        selectedID = folderSelections[path ?? "__all"]
        selectedIDs = Set(selectedID.map { [$0] } ?? [])
        selectionAnchor = selectedID
        applyFilter()
    }
    func select(_ id: String, extending: Bool = false, toggling: Bool = false) {
        guard let destination = indices[id] else { return }
        let anchor = selectionAnchor ?? selectedID ?? id
        var next = selectedIDs
        if extending, let start = indices[anchor] {
            next = Set(entries[min(start, destination)...max(start, destination)].map(\.id))
        } else if toggling {
            if !next.insert(id).inserted { next.remove(id) }
        } else { next = [id] }
        if toggling && !next.contains(id) {
            selectedID = entries.first(where: { next.contains($0.id) })?.id
        } else { selectedID = id }
        selectedIDs = next
        selectionAnchor = extending ? anchor : selectedID
        photoNavigationRevision += 1
        prefetchNeighbors()
    }
    func move(_ delta: Int) { move(delta, extending: false) }
    func move(_ delta: Int, extending: Bool) {
        guard !entries.isEmpty else { return }
        let index = min(max((selectionIndex ?? 0) + delta, 0), entries.count - 1)
        select(entries[index].id, extending: extending)
    }
    func showRecent() { selectFolder(nil); selectedID = entries.first?.id; grid = false }
    func showNew() {
        selectFolder(nil)
        selectedID = entries.first(where: { newPhotoIDs.contains($0.id) })?.id ?? entries.first?.id
        newPhotoIDs.removeAll(); newCount = 0; grid = false
    }
    private func prefetchNeighbors() {
        prefetchTask?.cancel()
        guard let index = selectionIndex else { return }
        let photos = [index - 1, index + 1].filter { entries.indices.contains($0) }.map { entries[$0] }
        prefetchTask = Task {
            for photo in photos {
                guard !Task.isCancelled else { return }
                _ = try? await ImagePipeline.shared.image(for: photo, pixels: 1800, priority: 1)
            }
        }
    }
    func rescan() {
        accessRevision += 1; revision += 1
        failedPreparation.removeAll(); preparationFailures = 0
        for root in roots {
            if watchers[root.id] == nil { Task { await activate(root) } }
            else { enqueue(rootID: root.id, scopes: [root.path], cursor: FSEventsGetCurrentEventId()) }
        }
        startPreparation()
    }
    private func checkUnavailableRoots() {
        guard bootstrapped, !checkingRoots else { return }
        checkingRoots = true
        for root in roots where backfillPending.contains(root.id) && watchers[root.id] != nil { startBackfill(root) }
        Task {
            defer { checkingRoots = false }
            do { try await catalog?.resolveExclusions(); await refresh(initial: true) }
            catch { errorMessage = "No se pudieron actualizar las exclusiones: \(error.localizedDescription)" }
            for root in roots where scanTasks[root.id] == nil && exclusionPolicy?.contains(root.path) != true {
                do {
                    let currentPath = try await Task.detached(priority: .utility) {
                        var stale = false
                        let resolved = try URL(resolvingBookmarkData: root.bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
                        guard try resolved.checkResourceIsReachable() else { throw PhotoError.unavailable }
                        return resolved.resolvingSymlinksInPath().path
                    }.value
                    if currentPath != root.path || watchers[root.id] == nil || lostAccess.contains(root.id) { await activate(root) }
                    else if rootProblems[root.id] != nil { enqueue(rootID: root.id, scopes: [root.path], cursor: root.cursor); startBackfill(root) }
                } catch { lostAccess.insert(root.id); rootProblems[root.id] = error.localizedDescription; status = "Hay carpetas sin acceso" }
            }
        }
    }
    private func stopRoot(_ id: String) {
        checkpoints.removeValue(forKey: id)
        eventGenerations.removeValue(forKey: id)
        eventTasks.removeValue(forKey: id)?.cancel(); eventBatches.removeValue(forKey: id)
        backfillPending.remove(id)
        backfillGenerations.removeValue(forKey: id); backfillTasks.removeValue(forKey: id)?.cancel()
        scanGenerations.removeValue(forKey: id); retryScopes.removeValue(forKey: id)
        debounce.removeValue(forKey: id)?.cancel(); scanTasks.removeValue(forKey: id)?.cancel(); pending.removeValue(forKey: id)
        watchers.removeValue(forKey: id)?.stop()
        accessURLs.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    }
    private func synchronizeExclusionState() async throws {
        guard let catalog else { return }
        try await catalog.synchronizeExclusions()
        let policy = catalog.exclusions
        let epoch = policy.revision
        guard appliedExclusionRevision != epoch else { return }
        preparationTask?.cancel(); preparationTask = nil; preparing = false
        prefetchTask?.cancel(); prefetchTask = nil
        prepared.removeAll(); failedPreparation.removeAll(); preparationFailures = 0
        refreshGeneration += 1; snapshotLoaded = false
        allEntries.removeAll { policy.contains($0.path) }
        photosByID = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })
        knownFolderPaths = knownFolderPaths.filter { !policy.contains($0) }
        newPhotoIDs.formIntersection(Set(allEntries.map(\.id))); newCount = newPhotoIDs.count
        folderSelections = folderSelections.filter { !policy.contains($0.key) && photosByID[$0.value] != nil }
        scrollPositions = scrollPositions.filter { key, _ in
            let path = key.hasSuffix("-grid") ? String(key.dropLast(5)) : (key.hasSuffix("-strip") ? String(key.dropLast(6)) : key)
            return !policy.contains(path)
        }
        excludedFolders = policy.folders
        for root in roots where policy.contains(root.path) { rootProblems.removeValue(forKey: root.id) }
        accessRevision += 1
        applyFilter(); rebuildFolders()
        let excludedIDs = try await catalog.excludedPhotoIDs()
        try await ImagePipeline.shared.purgeExcluded(photoIDs: excludedIDs)
        try await catalog.acknowledgePurgedPhotos(excludedIDs)
        appliedExclusionRevision = epoch
    }
    func excludeFolder(_ path: String) {
        guard !changingExclusions, !importing, !trashing, !hasPendingTrash(in: path) else { return }
        Task { await changeExclusion(path: path, including: nil) }
    }
    func includeFolder(_ folder: ExcludedFolder) {
        guard !changingExclusions else { return }
        Task { await changeExclusion(path: folder.path, including: folder.id) }
    }
    // Internal async entry point also used by the integration harness.
    func changeExclusion(path: String, including id: String?) async {
        guard let catalog, !changingExclusions, !hasPendingTrash(in: path) else { return }
        changingExclusions = true
        defer { changingExclusions = false }
        do {
            if let id { try await catalog.includeFolder(id) }
            else { _ = try await catalog.excludeFolder(at: URL(fileURLWithPath: path, isDirectory: true)) }
            // Existing batches are rejected by the shared policy. Restart interrupted scans
            // at their old checkpoint so unrelated changes cannot be acknowledged early.
            var restart: [(String, [String], UInt64)] = []
            for root in roots where PathScope.contains(root.path, path) || PathScope.contains(path, root.path) {
                let active = scanTasks[root.id] != nil
                let waiting = pending.removeValue(forKey: root.id)?.scopes ?? []
                scanGenerations.removeValue(forKey: root.id)
                scanTasks.removeValue(forKey: root.id)?.cancel()
                backfillGenerations.removeValue(forKey: root.id)
                backfillTasks.removeValue(forKey: root.id)?.cancel()
                let needsCoverageCheck = active || rootProblems[root.id] != nil
                let scopes = waiting + (needsCoverageCheck ? [root.path] : (id == nil ? [] : [PathScope.contains(path, root.path) ? root.path : path]))
                restart.append((root.id, scopes, root.cursor))
            }
            try await synchronizeExclusionState()
            await refresh(initial: true)
            rebuildFolders()
            for (root, scopes, cursor) in restart { enqueue(rootID: root, scopes: scopes, cursor: cursor) }
            scanning = !scanTasks.isEmpty
            startPreparation(); prefetchNeighbors()
            exclusionNotice = id == nil ? "Carpeta excluida. Los archivos originales se conservan" : "Carpeta incluida. Actualizando sus fotos…"
        } catch {
            // A failed cache cleanup must not undo a durable exclusion.
            await refresh(initial: true)
            errorMessage = "No se pudo completar la actualización de exclusiones: \(error.localizedDescription)"
        }
    }
    func removeRoot(_ id: String) {
        guard let root = roots.first(where: { $0.id == id }), !hasPendingTrash(in: root.path) else { return }
        stopRoot(id)
        Task {
            do {
                try await catalog?.removeFolder(id)
                lostAccess.remove(id)
                roots.removeAll { $0.id == id }; rootProblems.removeValue(forKey: id)
                if !roots.contains(where: { PathScope.contains($0.path, selectedFolder ?? "") }) { selectedFolder = nil }
                snapshotLoaded = false
                await refresh(initial: true); rebuildFolders()
            } catch { errorMessage = error.localizedDescription }
        }
    }
    func togglePreparation() {
        preparationPaused.toggle()
        UserDefaults.standard.set(preparationPaused, forKey: "preparationPaused")
        if preparationPaused { preparationTask?.cancel(); preparationTask = nil; preparing = false }
        else { failedPreparation.removeAll(); preparationFailures = 0; startPreparation() }
    }
    private func startPreparation() {
        guard !restoringAccess, !preparationPaused, preparationTask == nil, !allEntries.isEmpty else { return }
        let candidates = allEntries.filter { !prepared.contains($0.version) && !failedPreparation.contains($0.version) }
        guard !candidates.isEmpty else { return }
        preparing = true
        preparationTask = Task {
            var count = 0
            var lastProgress = Date.distantPast
            for photo in candidates {
                if Task.isCancelled { break }
                if Date().timeIntervalSince(lastProgress) >= 0.25 {
                    preparationStatus = "Preparando miniaturas · \(count + 1) de \(candidates.count)"
                    lastProgress = Date()
                }
                do {
                    try await ImagePipeline.shared.prepare(photo)
                    prepared.insert(photo.version)
                } catch is CancellationError { break }
                catch {
                    failedPreparation.insert(photo.version); preparationFailures += 1
                    if photo.cloud { preparationStatus = "iCloud pendiente: \(error.localizedDescription)" }
                }
                count += 1
            }
            if !Task.isCancelled {
                preparing = false; preparationTask = nil
                preparationStatus = preparationFailures == 0 ? "Miniaturas listas" : "\(preparationFailures) imágenes pendientes · pulsa Actualizar para reintentar"
                if allEntries.contains(where: { !prepared.contains($0.version) && !failedPreparation.contains($0.version) }) { startPreparation() }
            }
        }
    }
    func reveal() { guard let photo = selected else { return }; NSWorkspace.shared.activateFileViewerSelecting([photo.url]) }
    func trashSelected() {
        guard deviceID == nil else { return }
        guard !selectedIDs.isEmpty, !trashing, !importing, !changingExclusions, !waitingToQuit,
              let window = NSApp.keyWindow, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView) else { return }
        // Freeze the exact batch before displaying the sheet.
        let photos = entries.filter { selectedIDs.contains($0.id) }
        guard !photos.isEmpty else { return }
        trashing = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = photos.count == 1 ? "¿Enviar esta foto a la Papelera?" : "¿Enviar estas \(photos.count) fotos a la Papelera?"
        alert.informativeText = photos.prefix(5).map(\.name).joined(separator: "\n")
            + (photos.count > 5 ? "\n…" : "")
            + "\n\nLas carpetas se conservarán. Puedes recuperar las fotos desde la Papelera."
        alert.addButton(withTitle: "Sí").keyEquivalent = "\r"
        alert.addButton(withTitle: "No").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else { self.trashing = false; return }
            self.trashing = false
            self.trashConfirmed(photos)
        }
    }
    // Synchronous UI commit: no file metadata, coordinator, or database await here.
    // Also used by the integration harness after simulating a confirmation.
    func trashConfirmed(_ photo: PhotoEntry) { trashConfirmed([photo]) }
    func trashConfirmed(_ photos: [PhotoEntry]) {
        guard !waitingToQuit, !changingExclusions else { return }
        var seen = Set<String>()
        let batch = photos.filter {
            seen.insert($0.id).inserted && pendingTrash[$0.id] == nil &&
            !hiddenTrashIdentities.contains($0.identity) && photosByID[$0.id]?.identity == $0.identity
        }
        guard !batch.isEmpty else { return }
        let removed = Set(batch.map(\.id))
        let lastIndex = entries.lastIndex(where: { removed.contains($0.id) })
        let nextID = lastIndex.flatMap { index in
            entries.dropFirst(index + 1).first(where: { !removed.contains($0.id) })?.id
                ?? entries.prefix(index).last(where: { !removed.contains($0.id) })?.id
        }
        for photo in batch {
            pendingTrash[photo.id] = photo
            hiddenTrashIdentities.insert(photo.identity)
            trashQueue.append(photo)
            knownFolderPaths.insert(photo.folder)
        }
        pendingTrashCount = pendingTrash.count
        if let active = selectedID, removed.contains(active) {
            selectedID = nextID
            selectedIDs = Set(nextID.map { [$0] } ?? [])
            selectionAnchor = nextID
        }
        var delta = CatalogDelta()
        delta.removedIDs = removed
        apply(delta, countNew: false)
        prefetchNeighbors()
        startTrashWorker()
    }

    func hasPendingTrash(in path: String) -> Bool {
        pendingTrash.values.contains { PathScope.contains(path, $0.path) }
    }

    func waitForTrashBeforeQuitting(cancelQueued: Bool) {
        waitingToQuit = true
        if cancelQueued { cancelQueuedTrash() }
        if pendingTrashCount == 0 { onTrashQueueDrained?() }
    }

    func cancelTrashQuit() { waitingToQuit = false; showingTrashQuit = false }

    func cancelQueuedTrash() {
        let cancelled = trashQueue
        trashQueue.removeAll()
        for photo in cancelled {
            pendingTrash.removeValue(forKey: photo.id)
            hiddenTrashIdentities.remove(photo.identity)
        }
        pendingTrashCount = pendingTrash.count
        // Restore the known entries immediately; normal reconciliation updates any
        // files changed externally while they were queued. Never select over the user.
        var delta = CatalogDelta()
        delta.photos = cancelled.filter { photosByID[$0.id] == nil }
        apply(delta, countNew: false)
        snapshotLoaded = false
        Task { await refresh(initial: true) }
    }

    private func startTrashWorker() {
        guard trashWorker == nil else { return }
        trashWorker = Task {
            var failures: [String] = []
            while !trashQueue.isEmpty {
                let photo = trashQueue.removeFirst()
                activeTrashID = photo.id
                do {
                    try await trashOperation(photo, roots.map(\.path))
                    // The filesystem operation has succeeded. A catalog failure must
                    // never send this file to Trash a second time.
                    await finishTrashedPhoto(photo)
                } catch {
                    let message = error.localizedDescription
                    let current = await TrashFileOperation.currentPhoto(afterFailure: photo)
                    hiddenTrashIdentities.remove(photo.identity)
                    var delta = CatalogDelta()
                    if let current { delta.photos = [current] }
                    else { delta.removedIDs.insert(photo.id) }
                    apply(delta, countNew: false)
                    failures.append("«\(photo.name)»: \(message)")
                    trashNotice = "No se han podido enviar \(failures.count) fotos a la Papelera.\n" + failures.joined(separator: "\n")
                    for root in roots where PathScope.contains(root.path, photo.path) {
                        enqueue(rootID: root.id, scopes: [photo.folder], cursor: root.cursor)
                    }
                }
                pendingTrash.removeValue(forKey: photo.id)
                pendingTrashCount = pendingTrash.count
                activeTrashID = nil
            }
            trashWorker = nil
            if waitingToQuit { onTrashQueueDrained?() }
        }
    }

    private func finishTrashedPhoto(_ photo: PhotoEntry) async {
        var reconciliation: [(String, [String], UInt64)] = []
        for root in roots where PathScope.contains(root.path, photo.path) {
            let wasScanning = scanTasks[root.id] != nil
            let waiting = pending.removeValue(forKey: root.id)?.scopes ?? []
            scanGenerations.removeValue(forKey: root.id)
            scanTasks.removeValue(forKey: root.id)?.cancel()
            debounce.removeValue(forKey: root.id)?.cancel()
            // Event readers may already hold metadata from before the move. Cancel
            // them and reconcile the root if any such batch was in flight.
            let hadEvents = eventTasks[root.id] != nil || eventBatches[root.id] != nil
            eventGenerations.removeValue(forKey: root.id)
            eventTasks.removeValue(forKey: root.id)?.cancel()
            eventBatches.removeValue(forKey: root.id)
            let scopes = waiting + (retryScopes[root.id] ?? []) + [wasScanning || hadEvents ? root.path : photo.folder]
            reconciliation.append((root.id, PathScope.compact(scopes), root.cursor))
        }
        refreshGeneration += 1
        refreshTask?.cancel(); refreshTask = nil
        do {
            try await catalog?.removeTrashedPhoto(photo)
            hiddenTrashIdentities.remove(photo.identity)
        } catch {
            // Keep the successful removal hidden until an authoritative scan says
            // it is absent. No retry of the physical operation.
            catalogTrashFailures[photo.id] = photo.identity
            trashNotice = "«\(photo.name)» está en la Papelera, pero el catálogo necesita actualizarse: \(error.localizedDescription)"
        }
        refreshGeneration += 1
        snapshotLoaded = false
        await refresh(initial: true)
        scanning = !scanTasks.isEmpty
        for (rootID, scopes, cursor) in reconciliation { enqueue(rootID: rootID, scopes: scopes, cursor: cursor) }
    }
    func importToPhotos() {
        guard deviceID == nil else { return }
        guard let photo = selected, !importing, let catalog else { return }
        importing = true
        importStatus = "Esperando permiso…"
        Task {
            defer { importing = false }
            do {
                if try await catalog.wasImported(photo) { notice = "Esta versión de la foto ya se añadió desde esta app."; return }
                let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard authorization == .authorized || authorization == .limited else {
                    errorMessage = "Permite añadir imágenes en Ajustes del Sistema → Privacidad y seguridad → Fotos."; return
                }
                importStatus = "Preparando original…"
                let local = try await CloudFiles.shared.localURL(photo.url, priority: 3)
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(local.pathExtension)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try await Task.detached(priority: .userInitiated) {
                    var coordinationError: NSError?; var copyError: Error?
                    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: local, options: [.withoutChanges], error: &coordinationError) { url in
                        do { try FileManager.default.copyItem(at: url, to: temporary) } catch { copyError = error }
                    }
                    if let error = coordinationError ?? copyError as NSError? { throw error }
                }.value
                importStatus = "Añadiendo…"
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: temporary)
                }
                try await catalog.markImported(photo)
                notice = "\(photo.name) se ha añadido a Fotos."
            } catch { errorMessage = "No se pudo añadir a Fotos: \(error.localizedDescription)" }
        }
    }
}

// File coordination can block for iCloud; keep it off the main actor and separate
// from preview work. Tests inject a delayed/failing operation into LibraryModel.
enum TrashFileOperation {
    static func send(_ photo: PhotoEntry, roots: [String]) async throws {
        try await Task.detached(priority: .userInitiated) {
            var coordinationError: NSError?
            var trashError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: photo.url, options: .forDeleting, error: &coordinationError) { url in
                do {
                    try PhotoFileSafety.validate(photo, at: url, roots: roots)
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } catch { trashError = error }
            }
            if let error = coordinationError ?? trashError as NSError? { throw error }
        }.value
    }

    static func currentPhoto(afterFailure photo: PhotoEntry) async -> PhotoEntry? {
        await Task.detached(priority: .utility) {
            do {
                let values = try photo.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileResourceIdentifierKey, .volumeUUIDStringKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                var current = photo
                current.identity = try PhotoFileSafety.identity(for: photo.url, values: values)
                current.size = Int64(values.fileSize ?? 0)
                current.modified = values.contentModificationDate?.timeIntervalSince1970 ?? photo.modified
                current.createdAt = values.creationDate?.timeIntervalSince1970
                if current.identity != photo.identity || current.size != photo.size || current.modified != photo.modified { current.contentRevision += 1 }
                return current
            } catch {
                let error = error as NSError
                if error.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) { return nil }
                // Unavailable roots are not evidence that an original disappeared.
                return photo
            }
        }.value
    }
}
