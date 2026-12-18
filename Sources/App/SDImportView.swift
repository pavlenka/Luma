import AppKit
import SwiftUI

struct DeviceSidebarSection: View {
    @ObservedObject var model: SDLibraryModel
    var body: some View {
        if !model.devices.isEmpty {
            Section("Dispositivos") {
                ForEach(model.devices) { device in
                    Label(device.name, systemImage: "sdcard").lineLimit(1).disabled(model.importing || model.ejecting)
                        .tag("__sd-" + device.id)
                }
            }
        }
    }
}

struct DeviceBanner: View {
    @ObservedObject var model: SDLibraryModel
    var body: some View {
        if let device = model.announcement {
            HStack(spacing: 12) {
                Image(systemName: "sdcard").foregroundStyle(.tint)
                Text("\(device.name) conectada").font(.callout)
                Spacer()
                Button("Ver fotos") { model.open(device) }.buttonStyle(.bordered)
                    .disabled(model.importing || model.ejecting)
                Button { model.announcement = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Cerrar aviso")
            }.padding(.horizontal, 18).padding(.vertical, 10).background(.tint.opacity(0.07))
        }
    }
}

struct SDImportView: View {
    @ObservedObject var model: SDLibraryModel
    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.ejecting {
                ProgressView("Expulsando tarjeta…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.current == nil {
                ContentUnavailableView("Tarjeta desconectada", systemImage: "sdcard", description: Text(model.status))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.needsAccess {
                VStack(spacing: 18) {
                    Image(systemName: "sdcard").font(.system(size: 50, weight: .ultraLight)).foregroundStyle(.tint)
                    Text("Tus fotos están en la tarjeta").font(.title2)
                    Text("Permite a Luma leerla para ver sus fotos e importar las nuevas.").foregroundStyle(.secondary)
                    Button("Permitir acceso…") { model.requestAccess() }.buttonStyle(.borderedProminent)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.photos.isEmpty {
                VStack(spacing: 14) {
                    if model.scanning { ProgressView(); Text("Encontrando tus fotos…") }
                    else { ContentUnavailableView("No hay fotografías compatibles", systemImage: "photo", description: Text("Luma muestra los formatos fotográficos compatibles con este Mac.")) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                filters
                if model.preview, let item = model.selected {
                    PhotoStage(photo: item.photo, onMove: model.move, onGrid: { model.preview = false })
                    HStack {
                        Button { model.preview = false } label: { Label("Volver a las miniaturas", systemImage: "square.grid.2x2") }
                        Spacer()
                        Text(item.photo.name).lineLimit(1).font(.callout)
                        Text(item.state.rawValue).foregroundStyle(color(item.state)).font(.caption)
                        selectionButton(item)
                    }.padding(12)
                } else if model.displayed.isEmpty {
                    ContentUnavailableView("No hay fotos en este filtro", systemImage: "line.3.horizontal.decrease.circle")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { SDPhotoGrid(model: model) }
            }
            Divider()
            importBar
            HStack(spacing: 7) {
                if model.scanning || model.comparing || model.ejecting { ProgressView().controlSize(.mini) }
                Text(model.status).lineLimit(2)
                Spacer()
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 9)
        }
        .onChange(of: model.filter) { _, _ in
            if !model.displayed.contains(where: { $0.id == model.selectedID }) { model.selectedID = model.displayed.first?.id }
        }
        .alert("No se ha podido completar", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Aceptar", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog("¿Seleccionar también las fotos pendientes?", isPresented: $model.confirmPending, titleVisibility: .visible) {
            Button("Seleccionar pendientes para importar") { model.selectPendingExplicitly() }
            Button("Cancelar", role: .cancel) {}
        } message: { Text("Todavía no se han podido comparar con toda tu biblioteca. Puede que alguna ya esté guardada.") }
    }
    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "sdcard").font(.system(size: 30, weight: .light)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.current?.name ?? "Tarjeta SD").font(.system(size: 19, weight: .semibold))
                Text("\(model.photos.count.formatted()) fotos · los originales se conservan en la tarjeta")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Volver a la biblioteca") { model.backToLibrary() }.controlSize(.small)
            Button { if let device = model.current { model.open(device) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Actualizar tarjeta").disabled(model.busy || model.current == nil)
            Button("Expulsar") { model.eject() }.disabled(model.importing || model.ejecting || model.current == nil)
        }.padding(18)
    }
    private var filters: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Picker("Formato", selection: Binding(get: { model.format }, set: { model.setFormat($0) })) {
                    ForEach(SDPhotoFormat.allCases, id: \.self) { format in Text(format.rawValue).tag(format) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 260)
                .disabled(model.importing)
                .help("Solo se importan las fotos marcadas del formato elegido. Sin RAW incluye JPG, HEIC y otros formatos.")
                Text("\(model.formatPhotos.count.formatted()) fotos").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            HStack {
                Toggle("Buscar fotos en la biblioteca", isOn: Binding(get: { model.searchLibrary }, set: { model.setSearchLibrary($0) }))
                    .toggleStyle(.checkbox).disabled(model.importing || model.ejecting)
                    .help("Busca copias idénticas para identificar las fotos nuevas. Si lo desactivas, puedes importar sin esperar a la comparación. Se recuerda al cerrar Luma.")
                Spacer(minLength: 0)
            }
        HStack(spacing: 12) {
            Menu {
                Button("Todas (\(model.formatPhotos.count))") { model.filter = nil }
                ForEach(SDPhotoState.allCases, id: \.self) { state in
                    Button("\(state.rawValue) (\(count(state)))") { model.filter = state }
                }
            } label: { Label(model.filter?.rawValue ?? "Todas las fotos", systemImage: "line.3.horizontal.decrease") }
                .frame(width: 160)
            if model.searchLibrary {
                Text("\(count(.new)) nuevas").foregroundStyle(.green)
                Text("\(count(.duplicate)) ya en Luma")
                Text("\(count(.pending)) pendientes").foregroundStyle(count(.pending) > 0 ? .orange : .secondary)
            } else { Text("\(count(.unchecked)) sin comprobar").foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }
        HStack(spacing: 10) {
            Button("Seleccionar todo") { model.selectAll() }.disabled(model.busy)
            Button("Seleccionar nada") { model.selectNone() }.disabled(model.importing || model.scanning || model.ejecting)
            if model.searchLibrary { Button("Solo nuevas") { model.selectNew() }.disabled(model.busy) }
            Spacer(minLength: 0)
        }
        }.font(.caption).padding(.horizontal, 18).padding(.vertical, 10)
    }
    private var importBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.destination?.path ?? "Elige dónde guardar tus fotos").lineLimit(1).truncationMode(.middle).font(.callout)
                    Text("Año / Mes / Día · fecha de captura").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.destination == nil ? "Elegir carpeta…" : "Cambiar…") { model.chooseDestination() }.disabled(model.importing)
            }
            if model.importing, let session = model.session {
                ProgressView(value: Double(session.completed + session.skipped + session.failures.count), total: Double(max(1, session.total)))
            }
            HStack(spacing: 10) {
                if model.importing {
                    Text("\(model.session?.completed ?? 0) fotos copiadas").font(.callout)
                    Spacer()
                    Button("Cancelar importación") { model.cancelImport() }
                } else {
                    if let session = model.session {
                        Text("\(session.completed) copiadas · \(session.skipped) ya guardadas\(session.failures.isEmpty ? "" : " · \(session.failures.count) errores")")
                            .font(.caption).foregroundStyle(session.failures.isEmpty ? Color.secondary : .orange)
                        Button("Mostrar en Finder") { model.revealDestination() }.fixedSize()
                    } else {
                        Text(model.selectedBytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: model.selectedBytes, countStyle: .file)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if model.hasPending {
                        Menu("Pendientes") {
                            Button("Comprobar pendientes") { model.compare(download: true) }
                            Button("Importar igualmente…") { model.confirmPending = true }
                        }.fixedSize().disabled(model.busy)
                    }
                    if model.session?.state == "complete", model.selectedPhotos.isEmpty {
                        Button("Ver fotos importadas") { model.showImported() }.buttonStyle(.borderedProminent)
                    } else {
                    Button("Importar \(model.selectedPhotos.count.formatted()) fotos") { model.startImport() }
                        .buttonStyle(.borderedProminent).disabled(model.busy || model.destination == nil || model.selectedPhotos.isEmpty || model.current == nil)
                    }
                }
            }
            if let session = model.session, !session.failures.isEmpty {
                DisclosureGroup("Fotos pendientes por un error") {
                    ScrollView { VStack(alignment: .leading, spacing: 6) {
                        ForEach(session.failures.keys.sorted(), id: \.self) { path in
                            Text("\(URL(fileURLWithPath: path).lastPathComponent): \(session.failures[path] ?? "")").font(.caption).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 90)
                }.font(.caption)
            }
        }.padding(.horizontal, 18).padding(.vertical, 14)
    }
    private func count(_ state: SDPhotoState) -> Int { model.formatPhotos.filter { $0.state == state }.count }
    private func color(_ state: SDPhotoState) -> Color { state == .new ? .green : (state == .pending || state == .error ? .orange : .secondary) }
    private func selectionButton(_ item: SDPhoto) -> some View {
        Button(model.marked.contains(item.id) ? "Seleccionada ✓" : "Seleccionar") { model.toggle(item) }
            .disabled(model.importing || (item.state != .new && item.state != .duplicate && item.state != .unchecked && !(item.state == .pending && model.marked.contains(item.id))))
    }
}

struct SDPhotoGrid: NSViewRepresentable {
    @ObservedObject var model: SDLibraryModel
    func makeCoordinator() -> Coordinator { Coordinator(model) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        let collection = ResizingCollection(); collection.grid = true; collection.gridExtraHeight = 48
        let layout = NSCollectionViewFlowLayout(); layout.itemSize = NSSize(width: 176, height: 194)
        layout.minimumInteritemSpacing = 12; layout.minimumLineSpacing = 12; layout.sectionInset = NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18)
        collection.collectionViewLayout = layout; collection.isSelectable = true; collection.allowsMultipleSelection = false
        collection.backgroundColors = [.clear]; collection.dataSource = context.coordinator; collection.delegate = context.coordinator
        collection.register(SDPhotoCell.self, forItemWithIdentifier: SDPhotoCell.identifier)
        collection.onDoubleClick = { [weak model] in model?.preview = true }
        collection.setAccessibilityLabel("Fotografías de la tarjeta SD")
        scroll.documentView = collection; context.coordinator.collection = collection
        return scroll
    }
    func updateNSView(_ nsView: NSScrollView, context: Context) { context.coordinator.update() }
    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        for case let cell as SDPhotoCell in coordinator.collection?.visibleItems() ?? [] { cell.cancelImage() }
        coordinator.collection?.dataSource = nil; coordinator.collection?.delegate = nil
    }
    @MainActor final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        let model: SDLibraryModel
        weak var collection: NSCollectionView?
        var photos: [SDPhoto] = []
        var revision = -1
        init(_ model: SDLibraryModel) { self.model = model }
        func update() {
            guard let collection else { return }
            let next = model.displayed
            let changed = photos.map(\.id) != next.map(\.id)
            photos = next
            if changed { collection.reloadData() }
            else if revision != model.revision {
                for case let cell as SDPhotoCell in collection.visibleItems() {
                    if let path = collection.indexPath(for: cell), photos.indices.contains(path.item) { configure(cell, photos[path.item]) }
                }
            }
            revision = model.revision
            if let index = photos.firstIndex(where: { $0.id == model.selectedID }) { collection.selectionIndexPaths = [IndexPath(item: index, section: 0)] }
        }
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { photos.count }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let cell = collectionView.makeItem(withIdentifier: SDPhotoCell.identifier, for: indexPath) as! SDPhotoCell
            configure(cell, photos[indexPath.item]); return cell
        }
        private func configure(_ cell: SDPhotoCell, _ item: SDPhoto) {
            cell.configure(item, marked: model.marked.contains(item.id), enabled: !model.importing) { [weak model] in model?.toggle(item) }
        }
        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            guard let path = indexPaths.first, photos.indices.contains(path.item) else { return }
            model.selectedID = photos[path.item].id
        }
    }
}

final class SDPhotoCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("SDPhotoCell")
    private let picture = NSImageView(), name = NSTextField(labelWithString: ""), status = NSTextField(labelWithString: "")
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var photoID = ""
    private var task: Task<Void, Never>?
    private var action: (() -> Void)?
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 176, height: 194)); view.wantsLayer = true; view.layer?.cornerRadius = 9
        picture.imageScaling = .scaleProportionallyUpOrDown; picture.wantsLayer = true; picture.layer?.cornerRadius = 7
        picture.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.25).cgColor
        name.font = .systemFont(ofSize: 10, weight: .medium); name.lineBreakMode = .byTruncatingMiddle
        status.font = .systemFont(ofSize: 10); status.lineBreakMode = .byTruncatingTail
        checkbox.target = self; checkbox.action = #selector(toggle)
        for child in [picture, name, status, checkbox] { view.addSubview(child); child.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: view.topAnchor, constant: 4), picture.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4), picture.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4), picture.heightAnchor.constraint(equalTo: picture.widthAnchor, multiplier: 0.8),
            checkbox.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6), checkbox.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 5),
            name.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 4), name.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5), name.centerYAnchor.constraint(equalTo: checkbox.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8), status.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5), status.topAnchor.constraint(equalTo: checkbox.bottomAnchor, constant: 3)
        ])
    }
    override var isSelected: Bool { didSet { view.layer?.borderWidth = isSelected ? 2 : 0; view.layer?.borderColor = NSColor.controlAccentColor.cgColor } }
    @objc private func toggle() { action?() }
    override func prepareForReuse() { super.prepareForReuse(); task?.cancel(); picture.image = nil; photoID = "" }
    deinit { task?.cancel() }
    func cancelImage() { task?.cancel() }
    func configure(_ item: SDPhoto, marked: Bool, enabled: Bool, action: @escaping () -> Void) {
        self.action = action; checkbox.state = marked ? .on : .off
        checkbox.isEnabled = enabled && (item.state == .new || item.state == .duplicate || item.state == .unchecked || (item.state == .pending && marked))
        checkbox.setAccessibilityLabel("Seleccionar \(item.photo.name) para importar")
        name.stringValue = item.photo.name; status.stringValue = item.state.rawValue
        status.textColor = item.state == .new ? .systemGreen : (item.state == .pending || item.state == .error ? .systemOrange : .secondaryLabelColor)
        view.toolTip = item.photo.path + "\n" + item.detail
        view.setAccessibilityLabel(item.photo.name + ", " + item.state.rawValue)
        guard photoID != item.photo.version else { return }
        photoID = item.photo.version; task?.cancel(); picture.image = nil
        task = Task { [weak self] in
            if let image = try? await ImagePipeline.shared.image(for: item.photo), !Task.isCancelled, self?.photoID == item.photo.version { self?.picture.image = image }
        }
    }
}
