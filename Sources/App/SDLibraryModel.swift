import AppKit
import SwiftUI
import DiskArbitration
import Combine

struct SDDevice: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var url: URL
}

@MainActor final class SDLibraryModel: ObservableObject {
    @Published private(set) var devices: [SDDevice] = []
    @Published var announcement: SDDevice?
    @Published private(set) var photos: [SDPhoto] = []
    @Published private(set) var marked = Set<String>()
    @Published var selectedID: String?
    @Published var preview = false
    @Published var filter: SDPhotoState?
    @Published private(set) var format: SDPhotoFormat = .all
    @Published private(set) var searchLibrary = true
    @Published private(set) var scanning = false
    @Published private(set) var comparing = false
    @Published private(set) var importing = false
    @Published private(set) var ejecting = false
    @Published private(set) var status = ""
    @Published var error: String?
    @Published private(set) var needsAccess = false
    @Published private(set) var destination: URL?
    @Published private(set) var session: SDImportSession?
    @Published private(set) var history: [SDImportSession] = []
    @Published var confirmPending = false
    @Published private(set) var revision = 0
    private weak var library: LibraryModel?
    private let catalog: Catalog?
    private let preferences: UserDefaults
    private var observers: [NSObjectProtocol] = []
    private var access: URL?
    private var destinationAccess: URL?
    private var sourceScopeActive = false
    private var destinationScopeActive = false
    private var scanTask: Task<Void, Never>?
    private var comparisonTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var generation = UUID()
    private var changedSelection = Set<String>()
    private var indices: [String: Int] = [:]
    private var panel: NSOpenPanel?
    private var pendingQuit = false
    var onImportDrained: (() -> Void)?
    private var activeSource: SDDevice?
    private var pendingUpdates: [String: SDPhoto] = [:]
    private var lastUpdate = 0.0
    private var comparisonChecked = 0
    private var libraryObservation: AnyCancellable?

    var current: SDDevice? { devices.first { $0.id == library?.deviceID } }
    var formatPhotos: [SDPhoto] { photos.filter { format.includes($0) } }
    var displayed: [SDPhoto] { formatPhotos.filter { filter == nil || $0.state == filter } }
    var selected: SDPhoto? { selectedID.flatMap { indices[$0] }.map { photos[$0] } }
    var selectedPhotos: [SDPhoto] { formatPhotos.filter { marked.contains($0.id) && ($0.state == .new || $0.state == .pending || $0.state == .duplicate || $0.state == .unchecked) } }
    var selectedBytes: Int64 { selectedPhotos.reduce(0) { $0 + $1.photo.size } }
    var busy: Bool { scanning || comparing || importing || ejecting }
    var hasPending: Bool { formatPhotos.contains { $0.state == .pending } }

    func setFormat(_ value: SDPhotoFormat) {
        guard !importing else { return }
        format = value
        preferences.set(value.rawValue, forKey: "sdImportFormat")
        if !displayed.contains(where: { $0.id == selectedID }) { selectedID = displayed.first?.id }
        revision += 1
    }

    init(library: LibraryModel, catalog: Catalog?, preferences: UserDefaults = .standard) {
        self.library = library; self.catalog = catalog; self.preferences = preferences
        format = preferences.string(forKey: "sdImportFormat").flatMap(SDPhotoFormat.init(rawValue:)) ?? .all
        searchLibrary = preferences.object(forKey: "sdSearchLibrary") as? Bool ?? true
    }

    func setSearchLibrary(_ enabled: Bool) {
        guard !importing, !ejecting, searchLibrary != enabled else { return }
        searchLibrary = enabled
        preferences.set(enabled, forKey: "sdSearchLibrary")
        // Do not invalidate a discovery task: it applies the chosen mode on completion.
        guard !scanning else { return }
        if enabled {
            marked.subtract(photos.filter { $0.state == .unchecked }.map(\.id))
            filter = nil
        }
        compare()
    }

    private func skipComparison() {
        comparisonTask?.cancel(); generation = UUID(); pendingUpdates = [:]; comparing = false
        filter = nil
        for index in photos.indices {
            photos[index].state = .unchecked
            photos[index].detail = "Búsqueda en la biblioteca desactivada. La copia se verificará al importar."
            if !changedSelection.contains(photos[index].id) { marked.insert(photos[index].id) }
        }
        status = "Búsqueda en la biblioteca desactivada · selecciona las fotos que quieras importar"
        revision += 1
    }
    func start() {
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.refreshDevices(announce: note.name == NSWorkspace.didMountNotification) }
            })
        }
        restoreDestination()
        refreshDevices(announce: false)
        if let library { libraryObservation = library.$revision.combineLatest(library.$scanning, library.$rootProblems)
            .dropFirst().debounce(for: .milliseconds(350), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.searchLibrary, self.current != nil, !self.busy, !self.photos.isEmpty, !self.needsAccess else { return }
                self.compare()
            }
        }
        Task { if let catalog { history = (try? await catalog.sdSessions()) ?? [] } }
    }
    deinit { observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) } }

    func refreshDevices(announce: Bool) {
        let old = devices
        let session = DASessionCreate(kCFAllocatorDefault)
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeLocalizedNameKey, .volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []
        devices = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.volumeIsLocal == true else { return nil }
            var removable = values.volumeIsRemovable == true
            var sd = false
            if let session, let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL), let info = DADiskCopyDescription(disk) as? [String: Any] {
                removable = removable || (info[kDADiskDescriptionMediaRemovableKey as String] as? Bool == true)
                let protocolName = (info[kDADiskDescriptionDeviceProtocolKey as String] as? String ?? "").lowercased()
                sd = protocolName.contains("secure digital") || protocolName == "sd"
            }
            guard sd || removable else { return nil }
            return SDDevice(id: values.volumeUUIDString ?? url.path, name: values.volumeLocalizedName ?? url.lastPathComponent, url: url)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if announce, let added = devices.first(where: { device in !old.contains { $0.id == device.id } }) { announcement = added }
        if let selected = library?.deviceID, !devices.contains(where: { $0.id == selected }) {
            scanTask?.cancel(); comparisonTask?.cancel(); importTask?.cancel(); generation = UUID()
            scanning = false; comparing = false; preview = false
            status = "Tarjeta desconectada. Las copias completas están guardadas; vuelve a conectarla para continuar."
            if !importing { releaseSource() }
        } else if let selected = library?.deviceID, let now = devices.first(where: { $0.id == selected }), old.first(where: { $0.id == selected })?.url != now.url, !importing {
            open(now)
        }
        if let announcement, !devices.contains(where: { $0.id == announcement.id }) { self.announcement = nil }
    }
    func open(_ device: SDDevice) {
        guard !importing, !ejecting else { return }
        scanTask?.cancel(); comparisonTask?.cancel(); generation = UUID()
        releaseSource(); photos = []; indices = [:]; marked = []; changedSelection = []; selectedID = nil
        pendingUpdates = [:]
        preview = false; filter = nil; session = nil; status = "Leyendo tarjeta…"; needsAccess = false
        library?.deviceID = device.id; announcement = nil; activeSource = device
        let key = "sdBookmark-" + device.id
        if let bookmark = UserDefaults.standard.data(forKey: key) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale), url.resolvingSymlinksInPath().path == device.url.resolvingSymlinksInPath().path {
                sourceScopeActive = url.startAccessingSecurityScopedResource(); access = url
                if stale { UserDefaults.standard.set(try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: key) }
            }
        }
        if access == nil { access = device.url }
        beginScan(device)
    }
    func requestAccess() {
        guard let device = current, panel == nil else { return }
        let panel = NSOpenPanel(); self.panel = panel
        panel.title = "Permitir a Luma leer la tarjeta"; panel.message = "Selecciona «\(device.name)» para ver sus fotos. Los originales se conservarán en la tarjeta."
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.directoryURL = device.url; panel.prompt = "Leer tarjeta"
        panel.begin { [weak self] result in
            guard let self else { return }; self.panel = nil
            guard result == .OK, let url = panel.url, self.current?.id == device.id else { return }
            guard url.resolvingSymlinksInPath().path == device.url.resolvingSymlinksInPath().path else { self.error = "Selecciona la raíz de la tarjeta «\(device.name)»."; return }
            do {
                let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
                UserDefaults.standard.set(bookmark, forKey: "sdBookmark-" + device.id)
                self.open(device)
            } catch { self.error = error.localizedDescription }
        }
    }
    private func beginScan(_ device: SDDevice) {
        guard let catalog else { error = "El catálogo no está disponible."; return }
        let token = generation, url = access ?? device.url
        scanning = true
        scanTask = Task { [weak self] in
            guard let owner = self else { return }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    try Task.checkCancellation()
                    _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
                    return try await SDFile.enumerate(url, policy: catalog.exclusions) { batch in
                        await owner.append(batch, token: token)
                    }
                }
                let failures = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.scanning = false
                self.status = failures.isEmpty ? "\(self.photos.count) fotos encontradas" : "\(self.photos.count) fotos · \(failures.count) carpetas o archivos sin acceso"
                if !failures.isEmpty { self.error = failures.prefix(5).joined(separator: "\n") }
                self.compare()
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.scanning = false; self.needsAccess = true
                self.status = "La tarjeta necesita permiso para mostrar sus fotos."
            }
        }
    }
    private func append(_ batch: [SDPhoto], token: UUID) {
        guard token == generation else { return }
        for item in batch where indices[item.id] == nil { indices[item.id] = photos.count; photos.append(item) }
        if selectedID == nil { selectedID = displayed.first?.id }
        revision += 1
    }
    func compare(download: Bool = false) {
        guard !scanning, !importing, let device = current, let catalog, let library else { return }
        guard searchLibrary else { skipComparison(); return }
        comparisonTask?.cancel(); generation = UUID(); comparing = true
        pendingUpdates = [:]; comparisonChecked = 0
        let token = generation, items = photos, libraryItems = library.allEntries
        let complete = !library.restoringAccess && !library.scanning && library.rootProblems.isEmpty
        status = download ? "Preparando originales pendientes de iCloud…" : "Comparando con tu biblioteca…"
        comparisonTask = Task { [weak self] in
            guard let owner = self else { return }
            let accessURL = owner.access ?? device.url
            let worker = Task.detached(priority: .utility) {
                let scoped = accessURL.startAccessingSecurityScopedResource()
                defer { if scoped { accessURL.stopAccessingSecurityScopedResource() } }
                if download {
                    let sizes = Set(items.filter { $0.state == .pending }.map { $0.photo.size })
                    for photo in libraryItems where sizes.contains(photo.size) && photo.cloud && !PathScope.contains(device.url.path, photo.path) && !catalog.exclusions.contains(photo.path) {
                        try Task.checkCancellation()
                        _ = try? await CloudFiles.shared.localURL(photo.url, priority: 1)
                    }
                }
                try await SDComparison.compare(items, library: libraryItems, source: device.url.path, catalog: catalog, coverageComplete: complete) { item in
                    await owner.update(item, token: token)
                }
            }
            do { try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() }) }
            catch is CancellationError {} catch { if self?.generation == token { self?.error = error.localizedDescription } }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.flushUpdates()
            self.comparing = false; self.status = "Comparación terminada · selecciona las fotos que quieras traer"
        }
    }
    private func update(_ item: SDPhoto, token: UUID) {
        guard token == generation else { return }
        pendingUpdates[item.id] = item
        if ProcessInfo.processInfo.systemUptime - lastUpdate > 0.025 { flushUpdates() }
    }
    private func flushUpdates() {
        lastUpdate = ProcessInfo.processInfo.systemUptime
        comparisonChecked += pendingUpdates.count
        for item in pendingUpdates.values {
        guard let index = indices[item.id] else { continue }
        photos[index] = item
        if item.state == .new && !changedSelection.contains(item.id) { marked.insert(item.id) }
        if (item.state == .duplicate && !changedSelection.contains(item.id)) || item.state == .error || item.state == .checking { marked.remove(item.id) }
        }
        pendingUpdates = [:]
        if comparing { status = "Comparando con tu biblioteca · \(comparisonChecked) de \(photos.count)" }
        revision += 1
    }
    func toggle(_ item: SDPhoto) {
        guard !importing, item.state == .new || item.state == .duplicate || item.state == .unchecked || (item.state == .pending && marked.contains(item.id)) else { return }
        changedSelection.insert(item.id)
        if !marked.insert(item.id).inserted { marked.remove(item.id) }
        revision += 1
    }
    func selectNew() {
        guard !importing else { return }
        let items = formatPhotos
        marked.subtract(items.map(\.id)); marked.formUnion(items.filter { $0.state == .new }.map(\.id))
        changedSelection.formUnion(items.map(\.id)); revision += 1
    }
    func selectAll() {
        guard !busy else { return }
        let items = formatPhotos.filter { $0.state == .new || $0.state == .duplicate || $0.state == .unchecked }
        marked.formUnion(items.map(\.id)); changedSelection.formUnion(items.map(\.id))
        if hasPending { confirmPending = true }
        revision += 1
    }
    func selectNone() {
        guard !importing, !scanning, !ejecting else { return }
        let ids = formatPhotos.map(\.id)
        marked.subtract(ids); changedSelection.formUnion(ids); revision += 1
    }
    func selectPendingExplicitly() {
        guard !importing else { return }
        let ids = formatPhotos.filter { $0.state == .pending && $0.digest != nil }.map(\.id)
        marked.formUnion(ids); changedSelection.formUnion(ids); revision += 1
    }
    func move(_ amount: Int) {
        let items = displayed
        guard let id = selectedID, let index = items.firstIndex(where: { $0.id == id }), !items.isEmpty else { return }
        selectedID = items[max(0, min(items.count - 1, index + amount))].id
    }
    func chooseDestination() {
        guard panel == nil, !importing else { return }
        let panel = NSOpenPanel(); self.panel = panel
        panel.title = "Dónde guardar las fotos"; panel.message = "Luma recordará esta carpeta y organizará las fotos por año, mes y día de captura."
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false; panel.directoryURL = destination; panel.prompt = "Guardar aquí"
        panel.begin { [weak self] result in
            guard let self else { return }; self.panel = nil
            guard result == .OK, let url = panel.url, let source = self.current?.url, let catalog = self.catalog else { return }
            let started = url.startAccessingSecurityScopedResource()
            do {
                try SDImporter.validateDestination(url, source: source, policy: catalog.exclusions)
                let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                if let previous = self.destinationAccess, self.destinationScopeActive { previous.stopAccessingSecurityScopedResource() }
                self.destinationAccess = url; self.destination = url
                self.destinationScopeActive = started
                UserDefaults.standard.set(bookmark, forKey: "sdImportDestination")
            } catch { if started { url.stopAccessingSecurityScopedResource() }; self.error = error.localizedDescription }
        }
    }
    private func restoreDestination() {
        guard let data = UserDefaults.standard.data(forKey: "sdImportDestination") else { return }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) {
            destinationScopeActive = url.startAccessingSecurityScopedResource(); destinationAccess = url; destination = url
            if stale { UserDefaults.standard.set(try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil), forKey: "sdImportDestination") }
        }
    }
    func startImport() {
        guard !scanning, !comparing, !importing, let device = current, let destination, let catalog, !selectedPhotos.isEmpty else { return }
        let items = selectedPhotos
        importing = true; status = "Preparando importación…"; activeSource = device
        importTask = Task { [weak self] in
            guard let self else { return }
            defer {
                importing = false
                if current == nil { releaseSource() }
                if pendingQuit { onImportDrained?() }
            }
            do {
                try SDImporter.validateDestination(destination, source: device.url, policy: catalog.exclusions)
                try await library?.ensureImportDestination(destination)
                try Task.checkCancellation()
                let sourceURL = access ?? device.url
                let worker = Task.detached(priority: .userInitiated) {
                    let scopedSource = sourceURL.startAccessingSecurityScopedResource(), scopedDestination = destination.startAccessingSecurityScopedResource()
                    defer { if scopedSource { sourceURL.stopAccessingSecurityScopedResource() }; if scopedDestination { destination.stopAccessingSecurityScopedResource() } }
                    return try await SDImporter.run(items, source: device.url, destination: destination, catalog: catalog) { session in
                        await self.importProgress(session)
                    }
                }
                let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                session = result
                history = (try? await catalog.sdSessions()) ?? []
                status = result.state == "complete" ? "Importación terminada · \(result.completed) copiadas · \(result.skipped) ya guardadas" : "Importación detenida · \(result.completed) copiadas · \(result.failures.count) errores · puedes continuar"
                let failed = Set(result.failures.keys)
                // Re-evaluate completed copies using the normal catalog on the next comparison.
                if result.state == "complete" {
                    for item in items { marked.remove(item.id); if let index = indices[item.id] { photos[index].state = .duplicate; photos[index].detail = "Importada a \(destination.path)" } }
                } else {
                    // The durable per-file journal verifies completed files on a retry.
                    for item in items where failed.contains(item.photo.path) { if let index = indices[item.id] { photos[index].detail = result.failures[item.photo.path] ?? "" } }
                }
                revision += 1
            } catch is CancellationError { status = "Importación cancelada. Las copias completas se conservan; puedes continuar." }
            catch { self.error = error.localizedDescription; status = "No se ha podido completar. Las copias verificadas se conservan." }
        }
    }
    private func importProgress(_ value: SDImportSession) { session = value; status = "Importando · \(value.completed + value.skipped + value.failures.count) de \(value.total)" }
    func cancelImport() { importTask?.cancel(); status = "Deteniendo la copia…" }
    func prepareQuit() { pendingQuit = true; cancelImport() }
    func backToLibrary() { library?.deviceID = nil; preview = false }
    func showImported() { guard let destination else { return }; backToLibrary(); library?.selectFolder(destination.path) }
    func revealDestination() { guard let destination else { return }; NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: destination.path) }
    func eject() {
        guard !importing, !ejecting, let device = current else { return }
        if let volume = try? device.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString, volume != device.id {
            error = "El volumen ha cambiado. Selecciona de nuevo la tarjeta antes de expulsarla."; refreshDevices(announce: false); return
        }
        scanTask?.cancel(); comparisonTask?.cancel(); generation = UUID(); scanning = false; comparing = false; ejecting = true
        let scanningTask = scanTask, comparingTask = comparisonTask
        releaseSource(); preview = false
        Task {
            await scanningTask?.value; await comparingTask?.value
            // Let the view release thumbnail consumers, then wait for any native
            // ImageIO read already in progress before asking macOS to eject.
            try? await Task.sleep(nanoseconds: 30_000_000)
            await ImagePipeline.shared.waitForReads(in: device.url.path)
            do {
                try await Task.detached(priority: .utility) { try NSWorkspace.shared.unmountAndEjectDevice(at: device.url) }.value
                status = "Ya puedes retirar la tarjeta."; backToLibrary()
            } catch { self.error = "No se ha podido expulsar: \(error.localizedDescription)" }
            ejecting = false; refreshDevices(announce: false)
        }
    }
    private func releaseSource() { if sourceScopeActive { access?.stopAccessingSecurityScopedResource() }; sourceScopeActive = false; access = nil }

    #if LUMA_INTEGRATION
    func useTestDevices(_ fixtures: [SDDevice]) { devices = fixtures }
    func useTestDestination(_ url: URL) { destination = url }
    #endif
}
