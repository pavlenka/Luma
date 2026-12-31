import SwiftUI
import AppKit
import OSLog

#if !LUMA_INTEGRATION
@main struct FotosDeCarpetasApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var library = LibraryModel()
    @StateObject private var updates = Updates()
    @AppStorage("checkUpdates") private var automatic = false
    @Environment(\.openWindow) private var openWindow
    var body: some Scene {
        Window("Luma", id: "main") {
            LibraryView(model: library)
                .frame(minWidth: 850, minHeight: 580)
                .tint(Color.accentColor)
                .task { await updates.schedule(library) }
                .background(NativeWindowControls())
                .onAppear {
                    delegate.library = library
                    delegate.reopenMainWindow = { openWindow(id: "main") }
                    library.onTrashQueueDrained = { delegate.finishTrashQuit() }
                    library.devices.onImportDrained = { delegate.finishSDQuit() }
                }
        }
        .defaultSize(width: 1220, height: 820)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(after: .appInfo) {
                Link("praSoft · Privacidad y aviso legal", destination: URL(string: "https://prasoft.es/aviso-legal/#luma")!)
                Divider()
                Button(updates.busy ? "Comprobando o descargando…" : "Buscar actualizaciones…") { Task { await updates.check(library) } }.disabled(updates.busy)
                Toggle("Buscar actualizaciones cada día", isOn: $automatic)
            }
            CommandGroup(replacing: .newItem) {
                Button("Añadir carpetas…") { library.chooseFolders() }.keyboardShortcut("o").disabled(library.photoFullscreen)
                Button("Carpetas excluidas…") { library.showingExclusions = true }.disabled(library.photoFullscreen)
            }
            CommandMenu("Fotografías") {
                Button("Ver foto a pantalla completa (F)") { library.fullScreenViewer.toggle() }
                    .disabled(library.selected == nil || library.photoFullscreen || library.deviceID != nil)
                Button("Ir a una foto…") { library.photoPathText = ""; library.showingPhotoPath = true }.disabled(library.photoFullscreen || library.deviceID != nil)
                Divider()
                Button("Foto anterior") { if library.deviceID != nil { library.devices.move(-1) } else { library.move(-1) } }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("Foto siguiente") { if library.deviceID != nil { library.devices.move(1) } else { library.move(1) } }.keyboardShortcut(.rightArrow, modifiers: [])
                Divider()
                Group {
                    Button(library.grid ? "Mostrar visor" : "Mostrar rejilla") { library.grid.toggle() }.keyboardShortcut("g")
                    Button("Ir a las más recientes") { library.showRecent() }.keyboardShortcut("1")
                    Divider()
                    Button("Añadir a Fotos") { library.importToPhotos() }.disabled(library.selected == nil || library.importing)
                    Button("Mostrar en Finder") { library.reveal() }.keyboardShortcut("r", modifiers: [.command, .shift])
                    Button("Enviar a la Papelera") { library.trashSelected() }
                        .keyboardShortcut(.delete, modifiers: [])
                        .disabled(library.selected == nil || library.trashing || library.importing || library.waitingToQuit)
                    Button("Actualizar carpetas") { library.rescan() }.keyboardShortcut("r")
                    Button(library.preparationPaused ? "Reanudar preparación" : "Pausar preparación") { library.togglePreparation() }
                }.disabled(library.photoFullscreen || library.deviceID != nil)
            }
        }
    }
}

#endif

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var library: LibraryModel?
    var reopenMainWindow: (() -> Void)?
    private var terminationTask: Task<Void, Never>?
    private var sdQuitRequested = false
    func finishSDQuit() {
        guard sdQuitRequested else { return }
        sdQuitRequested = false
        NSApp.terminate(nil)
    }
    private func stopSDForQuit() -> Bool {
        guard let library, library.devices.importing else { return false }
        sdQuitRequested = true
        library.devices.prepareQuit()
        reopenMainWindow?()
        return true
    }

    func finishTrashQuit() {
        guard let library, library.waitingToQuit else { return }
        library.showingTrashQuit = false
        terminationTask?.cancel()
        terminationTask = Task { @MainActor [weak library] in
            // AppKit ignores terminate while a sheet is still attached. Let
            // SwiftUI finish dismissing it before making the final quit request.
            repeat {
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard !Task.isCancelled, library?.waitingToQuit == true else { return }
            } while NSApp.windows.contains(where: { $0.attachedSheet != nil })
            guard library?.pendingTrashCount == 0 else { return }
            NSApp.terminate(nil)
        }
    }
    private var windowObservers: [NSObjectProtocol] = []
    private var lastZoomState: Bool?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap({ NSImage(contentsOf: $0) }) {
            NSApp.applicationIconImage = icon
        }
        for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.didResizeNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                guard let self, let window = note.object as? NSWindow, window.identifier?.rawValue == "main" else { return }
                if note.name == NSWindow.didResizeNotification {
                    guard self.lastZoomState != window.isZoomed else { return }
                    self.lastZoomState = window.isZoomed
                }
                Logger(subsystem: "es.pavlenka.FotosDeCarpetas", category: "Window").notice("event=\(note.name.rawValue, privacy: .public) minimized=\(window.isMiniaturized, privacy: .public) zoomed=\(window.isZoomed, privacy: .public)")
                }
            })
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if stopSDForQuit() { return .terminateCancel }
        guard let library, library.pendingTrashCount > 0 else { return .terminateNow }
        library.showingTrashQuit = true
        reopenMainWindow?()
        return .terminateCancel
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if stopSDForQuit() { return false }
        guard let library, library.pendingTrashCount > 0 else { return true }
        library.showingTrashQuit = true
        Task { @MainActor [weak self] in self?.reopenMainWindow?() }
        return false
    }
}

struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 190, idealWidth: 215, maxWidth: 260)
            if model.deviceID != nil {
                SDImportView(model: model.devices).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            VStack(spacing: 0) {
                DeviceBanner(model: model.devices)
                header
                if let notice = model.trashNotice {
                    HStack(alignment: .top) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(notice).font(.callout).textSelection(.enabled)
                        Spacer()
                        Button("Cerrar") { model.trashNotice = nil }
                    }.padding(12).background(Color.orange.opacity(0.08))
                }
                Divider()
                if model.allEntries.isEmpty {
                    emptyLibrary
                } else if model.entries.isEmpty {
                    ContentUnavailableView("Esta carpeta no tiene fotos", systemImage: "folder", description: Text("Las imágenes nuevas aparecerán aquí automáticamente."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ZStack {
                        if let photo = model.selected {
                            PhotoStage(photo: photo, accessRevision: model.accessRevision, restoringAccess: model.restoringAccess, onMove: model.move, onGrid: { model.grid = true })
                                .opacity(model.grid ? 0 : 1).allowsHitTesting(!model.grid)
                                .accessibilityHidden(model.grid)
                        }
                        PhotoCollection(model: model, grid: true)
                            .opacity(model.grid ? 1 : 0).allowsHitTesting(model.grid)
                            .accessibilityHidden(!model.grid)
                    }
                    if !model.grid {
                        photoInfo
                        Divider()
                        PhotoCollection(model: model, grid: false).frame(height: 116)
                    }
                }
                Divider()
                footer
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $model.showingTrashQuit) { trashQuitSheet }
        .sheet(isPresented: $model.showingPhotoPath) { PhotoPathSheet(model: model) }
        .sheet(isPresented: $model.showingExclusions) { excludedFoldersSheet }
        .alert("No se ha podido completar", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("Aceptar", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .alert("Luma", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("Aceptar", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }
    private var trashQuitSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(model.waitingToQuit ? "Terminando antes de salir…" : "Hay fotos pendientes de enviar a la Papelera")
                .font(.headline)
            Text("Enviando a la Papelera: \(model.pendingTrashCount) pendientes")
            Text("El envío que ya está en curso debe terminar. Puedes seguir en Luma mientras esperas.")
                .foregroundStyle(.secondary)
            if model.waitingToQuit {
                ProgressView().controlSize(.small)
                Button("Seguir en Luma") { model.cancelTrashQuit() }.keyboardShortcut(.cancelAction)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Button("Esperar y salir") { model.waitForTrashBeforeQuitting(cancelQueued: false) }
                        .keyboardShortcut(.defaultAction)
                    Button("Cancelar pendientes y salir") { model.waitForTrashBeforeQuitting(cancelQueued: true) }
                    Button("Seguir en Luma") { model.cancelTrashQuit() }.keyboardShortcut(.cancelAction)
                }
            }
        }.padding(24).frame(width: 440).interactiveDismissDisabled()
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "viewfinder").font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary)
                Text("Luma").font(.system(size: 17, weight: .semibold, design: .rounded))
                Spacer()
            }.padding(.horizontal, 18).padding(.vertical, 16)
            List(selection: Binding<String?>(get: { model.deviceID.map { "__sd-" + $0 } ?? model.selectedFolder ?? "__all" }, set: { value in
                guard let value else { return }
                if value.hasPrefix("__sd-") {
                    if let device = model.devices.devices.first(where: { "__sd-" + $0.id == value }) { model.devices.open(device) }
                    return
                }
                model.devices.backToLibrary()
                model.selectFolder(value == "__all" ? nil : value)
            })) {
                HStack {
                    Label("Todas las fotos", systemImage: "square.grid.2x2")
                    Spacer()
                    Text(model.allEntries.count.formatted()).foregroundStyle(.secondary).font(.caption.monospacedDigit())
                }.tag("__all")
                DeviceSidebarSection(model: model.devices)
                Section("Carpetas") {
                    OutlineGroup(model.visibleFolders, children: \.visibleChildren) { node in
                        folderRow(node).tag(node.id)
                    }
                }
            }.listStyle(.sidebar)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 12) {
                if !model.lostAccess.isEmpty {
                    Text("Carpetas sin acceso").bold().foregroundStyle(.orange)
                    Text("El catálogo se conserva. Conecta el disco o vuelve a elegir la misma carpeta.").font(.caption).fixedSize(horizontal:false, vertical:true)
                    Menu("Restablecer acceso…") {
                        ForEach(model.roots.filter { model.lostAccess.contains($0.id) }, id: \.id) { folder in
                            Button(folder.path) { model.chooseFolders(replacing:folder.id) }
                        }
                    }
                } else if !model.rootProblems.isEmpty {
                    Label("Hay carpetas que necesitan atención", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Button { model.chooseFolders() } label: {
                    Label("Añadir carpetas", systemImage: "folder.badge.plus").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).controlSize(.regular)
                Button("Carpetas excluidas…") { model.showingExclusions = true }
                    .buttonStyle(.plain).font(.callout)
                if let notice = model.exclusionNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("Actualización automática")
                    .font(.system(size: 10)).foregroundStyle(.tertiary).lineSpacing(3)
            }.padding(16)
        }.background(.regularMaterial)
    }
    private func folderRow(_ node: FolderNode) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(node.title).lineLimit(1)
            Spacer(minLength: 3)
            if let root = model.roots.first(where: { $0.path == node.id }), let problem = model.rootProblems[root.id] {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).help(problem)
            } else { Text(node.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.tertiary) }
        }
        .help(node.id)
        .contextMenu {
            Button("Mostrar carpeta en Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: node.id) }
            Button("Excluir de Luma") { model.excludeFolder(node.id) }
                .disabled(model.changingExclusions || model.importing || model.trashing || model.hasPendingTrash(in: node.id))
            if let root = model.roots.first(where: { $0.path == node.id }) {
                Button("Restablecer acceso…") { model.chooseFolders(replacing: root.id) }
                    .disabled(model.hasPendingTrash(in: root.path))
                Divider()
                Button("Dejar de vigilar esta carpeta") { model.removeRoot(root.id) }
                    .disabled(model.hasPendingTrash(in: root.path))
            }
        }
    }
    private var excludedFoldersSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Carpetas excluidas").font(.title2.bold())
                Spacer()
                Button("Cerrar") { model.showingExclusions = false }.keyboardShortcut(.cancelAction)
            }
            Text("Estas carpetas y sus subcarpetas no aparecen en Luma. Los archivos originales se conservan.")
                .foregroundStyle(.secondary)
            if model.excludedFolders.isEmpty {
                ContentUnavailableView("No hay carpetas excluidas", systemImage: "folder.badge.minus", description: Text("Haz clic derecho en una carpeta y elige «Excluir de Luma»."))
            } else {
                List(model.excludedFolders) { folder in
                    HStack(spacing: 14) {
                        Image(systemName: "folder.badge.minus").font(.title2).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(URL(fileURLWithPath: folder.path).lastPathComponent).font(.headline)
                            Text(folder.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                            Text(folder.unavailable ? "No localizada · se mantiene la exclusión" : "Excluida, incluidas sus subcarpetas")
                                .font(.caption).foregroundStyle(folder.unavailable ? Color.orange : Color.secondary)
                        }
                        Spacer()
                        Button("Volver a incluir") { model.includeFolder(folder) }.disabled(model.changingExclusions)
                    }.padding(.vertical, 7)
                }.listStyle(.inset)
            }
        }.padding(24).frame(width: 650, height: 420)
    }
    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.folderTitle).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    Text("\(model.countLabel) \(model.entries.count == 1 ? "foto" : "fotos")")
                    Text("·")
                    Text("Fecha de creación · Más recientes primero")
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if model.newCount > 0 {
                Button(model.newCount == 1 ? "1 nueva" : "\(model.newCount) nuevas", action: model.showNew).buttonStyle(.borderedProminent).controlSize(.small)
            }
            Button { model.grid.toggle() } label: {
                Image(systemName: model.grid ? "rectangle.bottomthird.inset.filled" : "square.grid.2x2").frame(width: 24, height: 24)
            }.help(model.grid ? "Mostrar visor (⌘G)" : "Mostrar rejilla (⌘G)")
            Button { model.reveal() } label: { Image(systemName: "folder").frame(width: 24, height: 24) }
                .help("Mostrar en Finder").disabled(model.selected == nil)
            Button { model.importToPhotos() } label: {
                Label(model.importing ? model.importStatus : "Añadir a Fotos", systemImage: "plus")
            }.buttonStyle(.bordered).disabled(model.selected == nil || model.importing)
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }
    private var photoInfo: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.selected?.name ?? "").font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(model.selected?.folder ?? "").font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if let photo = model.selected {
                if photo.cloud { Image(systemName: "icloud").foregroundStyle(.secondary).help("Archivo de iCloud Drive") }
                Text("\((model.selectionIndex ?? 0) + 1) / \(model.countLabel)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 22).padding(.vertical, 11)
    }
    private var footer: some View {
        HStack(spacing: 8) {
            Circle().fill(model.scanning || !model.rootProblems.isEmpty ? Color.orange : Color.green).frame(width: 6, height: 6)
            Text(model.status).lineLimit(1)
            if model.selectedIDs.count > 1 {
                Text("\(model.selectedIDs.count) fotos seleccionadas").font(.system(size: 11).monospacedDigit())
            }
            if model.pendingTrashCount > 0 {
                Text("Enviando a la Papelera: \(model.pendingTrashCount) pendientes")
                    .foregroundStyle(.secondary).accessibilityIdentifier("trash-progress")
            }
            Spacer(minLength: 5)
            if model.preparing || model.preparationPaused || model.preparationFailures > 0 {
                Text(model.preparationPaused ? "Preparación en pausa" : model.preparationStatus).lineLimit(1).help(model.preparationStatus)
                Button { model.togglePreparation() } label: { Image(systemName: model.preparationPaused ? "play.fill" : "pause.fill") }
                    .buttonStyle(.plain).help(model.preparationPaused ? "Reanudar preparación" : "Pausar preparación")
            }
            Button { model.rescan() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.plain).help("Actualizar carpetas (⌘R)")
        }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 18).frame(height: 31)
    }
    private var emptyLibrary: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "photo.stack").font(.system(size: 62, weight: .ultraLight)).foregroundStyle(.tint)
            VStack(spacing: 9) {
                Text(model.scanning ? "Encontrando tus fotos" : (model.roots.isEmpty ? "Tus fotos, aquí" : "No hay fotos visibles")).font(.system(size: 28, weight: .medium))
                Text(model.scanning ? "Puedes empezar a navegar en cuanto aparezcan las primeras." : (model.excludedFolders.isEmpty ? "Elige las carpetas del Mac o de iCloud Drive.\nLas fotos nuevas aparecerán automáticamente." : "Puedes recuperar carpetas desde «Carpetas excluidas…».\nLos archivos originales se conservan."))
                    .font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5)
            }
            if model.scanning { ProgressView().controlSize(.small) }
            else { Button("Elegir carpetas…") { model.chooseFolders() }.buttonStyle(.borderedProminent).controlSize(.large) }
            Spacer()
            Text("Carpetas locales e iCloud Drive")
                .font(.system(size: 11)).foregroundStyle(.secondary).padding(.bottom, 32)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(20)
    }
}

// Keep the standard AppKit title bar and traffic lights, including after window restoration.
private struct NativeWindowControls: NSViewRepresentable {
    final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.styleMask.formUnion([.titled, .closable, .miniaturizable, .resizable])
            window.titlebarAppearsTransparent = false
            window.titleVisibility = .visible
            window.collectionBehavior.insert(.fullScreenPrimary)
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = false
                window.standardWindowButton(kind)?.isEnabled = true
            }
        }
    }
    func makeNSView(context: Context) -> WindowView { WindowView() }
    func updateNSView(_ nsView: WindowView, context: Context) {}
}

struct PhotoPathSheet: View {
    @ObservedObject var model: LibraryModel
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Ir a una foto").font(.headline)
            Text("Pega la ruta de una foto de tu biblioteca.").foregroundStyle(.secondary)
            TextField("/Users/…/foto.jpg", text: $model.photoPathText)
                .textFieldStyle(.roundedBorder).focused($focused).onSubmit(openPhoto)
            HStack {
                Spacer()
                Button("Cancelar") { model.showingPhotoPath = false }.keyboardShortcut(.cancelAction)
                Button("Ir", action: openPhoto).keyboardShortcut(.defaultAction)
                    .disabled(model.photoPathText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 480).onAppear { focused = true }
    }
    private func openPhoto() {
        let input = model.photoPathText
        model.showingPhotoPath = false
        model.goToPhoto(input)
    }
}
