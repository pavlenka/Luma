import AppKit
import SwiftUI

struct PhotoCollection: NSViewRepresentable {
    @ObservedObject var model: LibraryModel
    let grid: Bool
    func makeCoordinator() -> Coordinator { Coordinator(model: model, grid: grid) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: grid ? 500 : 116))
        scroll.drawsBackground = false; scroll.hasVerticalScroller = grid; scroll.hasHorizontalScroller = !grid
        scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        let collection = ResizingCollection(frame: scroll.bounds)
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = grid ? .vertical : .horizontal
        layout.minimumInteritemSpacing = 12; layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18)
        layout.itemSize = grid ? NSSize(width: 176, height: 174) : NSSize(width: 108, height: 90)
        collection.collectionViewLayout = layout
        collection.isSelectable = true; collection.allowsMultipleSelection = true
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.setDraggingSourceOperationMask([], forLocal: true)
        collection.backgroundColors = [.clear]
        collection.register(PhotoCell.self, forItemWithIdentifier: PhotoCell.identifier)
        collection.dataSource = context.coordinator; collection.delegate = context.coordinator
        collection.setAccessibilityLabel(grid ? "Rejilla de fotografías" : "Carrusel por fecha de creación")
        collection.grid = grid
        collection.onColumns = { [weak model] count in model?.selectionColumns = count }
        collection.onSelect = { [weak model] index, modifiers in
            guard let model, model.entries.indices.contains(index) else { return }
            model.select(model.entries[index].id, extending: modifiers.contains(.shift), toggling: modifiers.contains(.command))
        }
        collection.onDoubleClick = { [weak model] in model?.grid = false }
        scroll.documentView = collection
        context.coordinator.collection = collection; context.coordinator.scroll = scroll
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak coordinator = context.coordinator] _ in
            MainActor.assumeIsolated {
                guard let coordinator, !coordinator.restoring, let scroll = coordinator.scroll else { return }
                coordinator.model.scrollPositions[coordinator.key] = scroll.contentView.bounds.origin
            }
        }
        return scroll
    }
    func updateNSView(_ nsView: NSScrollView, context: Context) { context.coordinator.update() }

    @MainActor final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        let model: LibraryModel
        let grid: Bool
        weak var collection: NSCollectionView?
        weak var scroll: NSScrollView?
        var photos: [PhotoEntry] = []
        var lastRevision = -1
        var lastAccessRevision = -1
        var lastRestoringAccess = true
        var selection: String?
        var selectedIDs: Set<String> = []
        var navigationRevision = -1
        var key = ""
        var restoring = false
        var observer: NSObjectProtocol?
        init(model: LibraryModel, grid: Bool) { self.model = model; self.grid = grid }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
        func update() {
            guard let collection, let scroll else { return }
            let nextKey = (model.selectedFolder ?? "__all") + (grid ? "-grid" : "-strip")
            let contextChanged = nextKey != key
            let changed = lastRevision != model.revision
            let accessChanged = lastAccessRevision != model.accessRevision || lastRestoringAccess != model.restoringAccess
            let navigated = navigationRevision != model.photoNavigationRevision
            guard changed || selection != model.selectedID || selectedIDs != model.selectedIDs || contextChanged || navigated else { return }
            restoring = true
            if changed {
                let position = contextChanged ? model.scrollPositions[nextKey] ?? .zero : scroll.contentView.bounds.origin
                let previous = photos
                let anchor = collection.indexPathsForVisibleItems().sorted().first.flatMap { index -> (String, CGPoint)? in
                    guard previous.indices.contains(index.item), let frame = collection.layoutAttributesForItem(at: index)?.frame else { return nil }
                    return (previous[index.item].id, CGPoint(x: position.x - frame.minX, y: position.y - frame.minY))
                }
                key = nextKey; photos = model.entries; lastRevision = model.revision; lastAccessRevision = model.accessRevision; lastRestoringAccess = model.restoringAccess
                if contextChanged || previous.isEmpty {
                    collection.reloadData()
                } else {
                    let difference = photos.map(\.id).difference(from: previous.map(\.id))
                    var deletes = Set<IndexPath>(); var inserts = Set<IndexPath>()
                    for change in difference {
                        switch change {
                        case .remove(let offset, _, _): deletes.insert(IndexPath(item: offset, section: 0))
                        case .insert(let offset, _, _): inserts.insert(IndexPath(item: offset, section: 0))
                        }
                    }
                    collection.performBatchUpdates {
                        collection.deleteItems(at: deletes); collection.insertItems(at: inserts)
                    }
                    let old = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
                    var reload = Set(photos.enumerated().compactMap { index, photo -> IndexPath? in
                        let path = IndexPath(item: index, section: 0)
                        guard !inserts.contains(path), let before = old[photo.id],
                              before.version != photo.version || before.path != photo.path || before.local != photo.local else { return nil }
                        return path
                    })
                    if accessChanged {
                        reload.formUnion(collection.indexPathsForVisibleItems().filter { $0.item < photos.count && !inserts.contains($0) })
                    }
                    if !reload.isEmpty { collection.reloadItems(at: reload) }
                }
                collection.layoutSubtreeIfNeeded()
                let previousIDs = Set(previous.map(\.id))
                for photo in photos where !previousIDs.contains(photo.id) { DetectionMetrics.mark("layout", path: photo.path) }
                var restored = position
                if !contextChanged, let (id, offset) = anchor, let index = photos.firstIndex(where: { $0.id == id }),
                   let frame = collection.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame {
                    restored = CGPoint(x: frame.minX + offset.x, y: frame.minY + offset.y)
                }
                scroll.contentView.scroll(to: restored); scroll.reflectScrolledClipView(scroll.contentView)
            }
            let selected = model.selectionIndex.map { IndexPath(item: $0, section: 0) }
            let nextSelection = Set(photos.enumerated().compactMap { model.selectedIDs.contains($0.element.id) ? IndexPath(item: $0.offset, section: 0) : nil })
            if collection.selectionIndexPaths != nextSelection { collection.selectionIndexPaths = nextSelection }
            if let selected, navigated || (selection != model.selectedID && !contextChanged) {
                collection.scrollToItems(at: [selected], scrollPosition: grid ? .nearestVerticalEdge : .centeredHorizontally)
            }
            navigationRevision = model.photoNavigationRevision
            selection = model.selectedID
            selectedIDs = model.selectedIDs
            restoring = false
        }
        func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { photos.count }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: PhotoCell.identifier, for: indexPath) as! PhotoCell
            item.configure(photos[indexPath.item], grid: grid, accessReady: !model.restoringAccess)
            return item
        }
        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard !model.restoringAccess, photos.indices.contains(indexPath.item) else { return nil }
            return PhotoDrag.fileURL(photos[indexPath.item].url) as NSURL?
        }

    }
}

final class ResizingCollection: NSCollectionView {
    var grid = false
    var gridExtraHeight: CGFloat = 28
    var onDoubleClick: (() -> Void)?
    var onSelect: ((Int, NSEvent.ModifierFlags) -> Void)?
    var onColumns: ((Int) -> Void)?
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard grid, let layout = collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        let width = enclosingScrollView?.contentSize.width ?? newSize.width
        let columns = max(1, floor((width - 24) / 188))
        onColumns?(Int(columns))
        let itemWidth = max(100, floor((width - 36 - (columns - 1) * 12) / columns))
        let size = NSSize(width: itemWidth, height: itemWidth * 0.8 + gridExtraHeight)
        if layout.itemSize != size { layout.itemSize = size; layout.invalidateLayout() }
    }
    override func mouseDown(with event: NSEvent) {
        let clicked = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        // Keep the model and native highlight aligned on background clicks.
        if onSelect != nil && clicked == nil { return }
        super.mouseDown(with: event)
        if let clicked { onSelect?(clicked.item, event.modifierFlags) }
        if event.clickCount == 2 { onDoubleClick?() }
    }
}

final class PhotoCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("PhotoCell")
    private let picture = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let state = NSTextField(labelWithString: "")
    private var task: Task<Void, Never>?
    private var photoID = ""
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 108, height: 90)); view.wantsLayer = true
        view.layer?.cornerRadius = 9
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true; picture.layer?.cornerRadius = 7; picture.layer?.masksToBounds = true
        picture.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.3).cgColor
        label.font = .systemFont(ofSize: 10, weight: .medium); label.lineBreakMode = .byTruncatingMiddle; label.alignment = .center
        state.font = .systemFont(ofSize: 11); state.textColor = .secondaryLabelColor; state.alignment = .center
        for item in [picture, label, state] { view.addSubview(item); item.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: view.topAnchor, constant: 3), picture.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 3), picture.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3), picture.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -21),
            label.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 4), label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 3), label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3),
            state.centerXAnchor.constraint(equalTo: picture.centerXAnchor), state.centerYAnchor.constraint(equalTo: picture.centerYAnchor)
        ])
    }
    override var isSelected: Bool { didSet { updateBorder() } }
    private func updateBorder() {
        view.layer?.borderWidth = isSelected ? 2 : 0
        view.layer?.borderColor = NSColor.controlAccentColor.cgColor
    }
    override func prepareForReuse() { super.prepareForReuse(); task?.cancel(); picture.image = nil; photoID = "" }
    func configure(_ photo: PhotoEntry, grid: Bool, accessReady: Bool) {
        task?.cancel(); photoID = photo.id; picture.image = nil
        label.stringValue = photo.name; state.stringValue = photo.cloud && !photo.local ? "☁" : "Preparando…"
        view.setAccessibilityLabel(photo.name); view.toolTip = photo.path
        updateBorder()
        task = Task { [weak self] in
            do {
                let image = try await ImagePipeline.shared.image(for: photo, allowOriginal: accessReady)
                guard !Task.isCancelled, let self, self.photoID == photo.id else { return }
                self.picture.image = image; self.state.stringValue = ""
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, let self, self.photoID == photo.id else { return }
                guard accessReady else { return }
                self.state.stringValue = photo.cloud ? "☁" : "Pendiente"
                self.view.toolTip = "\(photo.path)\n\(error.localizedDescription)"
            }
        }
    }
}

/// Advertise the original file, never a decoded thumbnail. Check live availability
/// because the catalog can still say "remote" after the viewer downloads a photo.
enum PhotoDrag {
    static func fileURL(_ url: URL) -> URL? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isRegularFile == true else { return nil }
        if values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus != .current,
           values.ubiquitousItemDownloadingStatus != .downloaded { return nil }
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }
}
