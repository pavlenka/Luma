import AppKit
import SwiftUI
import QuartzCore
import Combine

struct PhotoStage: View {
    let photo: PhotoEntry
    var accessRevision = 0
    var restoringAccess = false
    let onMove: (Int) -> Void
    let onGrid: () -> Void
    @State private var image: NSImage?
    @State private var loading = true
    @State private var failure: String?
    @State private var retry = 0
    @State private var detail = false
    @State private var zoom = 1.0
    @State private var cameraCaption = ""
    @State private var captionVersion = ""
    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            ZoomImage(image: image, photoID: photo.id, fileURL: restoringAccess ? nil : photo.url, onMove: onMove, onGrid: onGrid, onZoom: { value in
                zoom = value
                if value > 1.4 { detail = true }
            })
            if loading && image == nil {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(photo.cloud ? "Preparando foto de iCloud…" : "Preparando…").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let failure {
                VStack(spacing: 12) {
                    Image(systemName: photo.cloud ? "icloud.slash" : "photo.badge.exclamationmark").font(.system(size: 30)).foregroundStyle(.secondary)
                    Text(failure).font(.callout).multilineTextAlignment(.center).frame(maxWidth: 360)
                    Button("Volver a intentar") { retry += 1 }.buttonStyle(.bordered)
                }.padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            VStack {
                HStack {
                    if zoom > 1.01 { Text("\(zoom, specifier: "%.1f")×").font(.caption.monospacedDigit()).padding(8).background(.regularMaterial, in: Capsule()) }
                    Spacer()
                    if loading && image != nil { ProgressView().controlSize(.small).padding(10).background(.regularMaterial, in: Capsule()) }
                }
                Spacer()
                HStack {
                    stageButton("chevron.left", label: "Foto anterior") { onMove(-1) }
                    Spacer()
                    stageButton("chevron.right", label: "Foto siguiente") { onMove(1) }
                }
                Spacer()
                HStack {
                    Spacer()
                    Text(zoom > 1.01 ? "Arrastra para mover · ⌥ arrastra para compartir" : "Arrastra la foto para compartir · Pellizca para ampliar").font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 6).background(.regularMaterial, in: Capsule())
                    Spacer()
                }
            }.padding(18)
        }
        .clipped()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if captionVersion == photo.version, !restoringAccess, image != nil, !cameraCaption.isEmpty {
                Text(cameraCaption)
                    .help(cameraCaption)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 6)
                    .background(Color(nsColor: .underPageBackgroundColor))
                    .allowsHitTesting(false)
            }
        }
        .task(id: "\(photo.version)-\(photo.local)-\(accessRevision)-\(restoringAccess)-\(retry)") {
            image = nil; failure = nil; loading = true; detail = false; zoom = 1
            do {
                let thumbnail = try await ImagePipeline.shared.image(for: photo, priority: 3, allowOriginal: !restoringAccess)
                try Task.checkCancellation()
                image = thumbnail
                guard !restoringAccess else { return }
                let preview = try await ImagePipeline.shared.image(for: photo, pixels: 1800, priority: 3)
                try Task.checkCancellation()
                image = preview
                loading = false
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                // A warm catalog may arrive before its security-scoped bookmarks.
                // Keep the cached thumbnail/loading state until access is restored.
                guard !restoringAccess else { return }
                failure = error.localizedDescription; loading = false
            }
        }
        .task(id: "\(photo.version)-\(photo.local)-\(accessRevision)-\(restoringAccess)-\(retry)") {
            cameraCaption = ""; captionVersion = ""
            guard !restoringAccess else { return }
            if let caption = try? await ImagePipeline.shared.cameraCaption(for: photo), !Task.isCancelled {
                cameraCaption = caption; captionVersion = photo.version
            }
        }
        .task(id: "\(photo.version)-\(photo.local)-\(accessRevision)-\(detail)") {
            guard detail, !restoringAccess else { return }
            if let detailed = try? await ImagePipeline.shared.image(for: photo, pixels: 5000, priority: 3), !Task.isCancelled { image = detailed }
        }
    }
    private func stageButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).frame(width: 34, height: 34) }
            .buttonStyle(.plain).background(.regularMaterial, in: Circle()).help(label).accessibilityLabel(label)
    }
}

struct ZoomImage: NSViewRepresentable {
    var image: NSImage?
    var photoID: String
    var fileURL: URL?
    var onMove: (Int) -> Void
    var onGrid: () -> Void
    var onZoom: (Double) -> Void
    func makeNSView(context: Context) -> ZoomCanvas { ZoomCanvas() }
    func updateNSView(_ view: ZoomCanvas, context: Context) {
        view.onMove = onMove; view.onGrid = onGrid; view.onZoom = onZoom
        view.fileURL = fileURL
        view.show(image, id: photoID)
    }
}

enum PhotoFullscreenMode: String {
    case width, height, actualPixels
    var accessibilityName: String {
        switch self {
        case .width: return "ajustada al ancho"
        case .height: return "ajustada a la altura"
        case .actualPixels: return "a píxel real"
        }
    }
}

final class ZoomCanvas: NSView, NSDraggingSource {
    private let picture = CALayer()
    private var currentImage: NSImage?
    private var currentID = ""
    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero
    private var lastPoint = CGPoint.zero
    var fileURL: URL?
    var fullscreenMode: PhotoFullscreenMode? {
        didSet {
            zoom = 1; offset = .zero
            picture.cornerRadius = fullscreenMode == nil ? 3 : 0
            picture.minificationFilter = fullscreenMode == .actualPixels ? .nearest : .trilinear
            picture.magnificationFilter = fullscreenMode == .actualPixels ? .nearest : .linear
            setAccessibilityLabel(fullscreenMode.map {
                "Fotografía a pantalla completa, \($0.accessibilityName). F para cambiar modo, flechas para navegar, Escape para salir."
            } ?? "Visor de fotografía. Flechas para navegar, doble clic para ampliar.")
            positionImage()
        }
    }
    var displayedImageFrame: CGRect { picture.frame }
    private var dragStart: CGPoint?
    private var swipe: CGFloat = 0
    private var swiped = false
    var onMove: ((Int) -> Void)?
    var onGrid: (() -> Void)?
    var onZoom: ((Double) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; layer?.masksToBounds = true
        picture.contentsGravity = .resizeAspect
        picture.minificationFilter = .trilinear; picture.magnificationFilter = .linear
        picture.cornerRadius = 3; picture.masksToBounds = true
        layer?.addSublayer(picture)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Visor de fotografía. Flechas para navegar, doble clic para ampliar.")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(_ image: NSImage?, id: String) {
        let changed = currentID != id
        if changed { currentID = id; zoom = 1; offset = .zero; dragStart = nil }
        guard currentImage !== image || changed else { return }
        let first = currentImage == nil
        currentImage = image
        CATransaction.begin(); CATransaction.setDisableActions(true)
        picture.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        positionImage()
        CATransaction.commit()
        if fullscreenMode == nil && first && image != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 0; animation.toValue = 1; animation.duration = 0.16
            picture.add(animation, forKey: "appear")
        }
    }
    override func layout() { super.layout(); positionImage() }
    private func positionImage() {
        guard let image = currentImage, image.size.width > 0, image.size.height > 0 else { return }
        let fit: CGFloat
        switch fullscreenMode {
        case .width: fit = bounds.width / image.size.width
        case .height: fit = bounds.height / image.size.height
        case .actualPixels: fit = 1 / (window?.backingScaleFactor ?? 1)
        case nil: fit = min(max(1, bounds.width - 90) / image.size.width, max(1, bounds.height - 72) / image.size.height)
        }
        let size = CGSize(width: image.size.width * fit * zoom, height: image.size.height * fit * zoom)
        let margin: CGFloat = fullscreenMode == nil ? 20 : 0
        let xLimit = max(0, (size.width - bounds.width) / 2 + margin)
        let yLimit = max(0, (size.height - bounds.height) / 2 + margin)
        offset.x = min(max(offset.x, -xLimit), xLimit); offset.y = min(max(offset.y, -yLimit), yLimit)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        var origin = CGPoint(x: (bounds.width - size.width) / 2 + offset.x, y: (bounds.height - size.height) / 2 + offset.y)
        if fullscreenMode == .actualPixels {
            let scale = window?.backingScaleFactor ?? 1
            origin.x = (origin.x * scale).rounded() / scale
            origin.y = (origin.y * scale).rounded() / scale
        }
        picture.frame = CGRect(origin: origin, size: size)
        CATransaction.commit()
    }
    override func magnify(with event: NSEvent) {
        guard fullscreenMode == nil else { return }
        zoom = min(8, max(1, zoom * (1 + event.magnification)))
        if zoom == 1 { offset = .zero }
        positionImage(); onZoom?(Double(zoom))
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        lastPoint = convert(event.locationInWindow, from: nil)
        dragStart = picture.frame.contains(lastPoint) && event.clickCount == 1 ? lastPoint : nil
        if event.clickCount == 2 && fullscreenMode == nil {
            zoom = zoom > 1 ? 1 : 2; offset = .zero; positionImage(); onZoom?(Double(zoom))
        }
    }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if fullscreenMode == nil && (zoom <= 1 || event.modifierFlags.contains(.option)) {
            guard let start = dragStart, hypot(point.x - start.x, point.y - start.y) >= 5 else { return }
            dragStart = nil
            guard let fileURL, let url = PhotoDrag.fileURL(fileURL), let image = currentImage else {
                NSSound.beep()
                return
            }
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let scale = min(1, 220 / max(image.size.width, image.size.height))
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            item.setDraggingFrame(NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), contents: image)
            beginDraggingSession(with: [item], event: event, source: self)
            return
        }
        offset.x += point.x - lastPoint.x; offset.y += point.y - lastPoint.y; lastPoint = point; positionImage()
    }
    override func mouseUp(with event: NSEvent) { dragStart = nil }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
    override func scrollWheel(with event: NSEvent) {
        if fullscreenMode != nil || zoom > 1 {
            offset.x += event.scrollingDeltaX; offset.y -= event.scrollingDeltaY; positionImage(); return
        }
        if event.phase == .began { swipe = 0; swiped = false }
        guard event.momentumPhase.isEmpty, !swiped, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return }
        swipe += event.scrollingDeltaX
        if abs(swipe) > 45 { onMove?(swipe < 0 ? 1 : -1); swipe = 0; swiped = !event.phase.isEmpty }
        if event.phase == .ended || event.phase == .cancelled { swipe = 0; swiped = false }
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: onMove?(-1)
        case 124: onMove?(1)
        case 53: if fullscreenMode != nil { onGrid?() } else if zoom > 1 { zoom = 1; offset = .zero; positionImage(); onZoom?(1) } else { onGrid?() }
        default: super.keyDown(with: event)
        }
    }
}

// A separate borderless window preserves the library's layout, including a native
// full-screen Space, without changing its title bar or rebuilding its collections.
@MainActor final class PhotoFullscreenController: NSObject, NSWindowDelegate {
    private weak var model: LibraryModel?
    private weak var sourceWindow: NSWindow?
    private weak var previousResponder: NSResponder?
    private(set) var window: NSWindow?
    private(set) var canvas: ZoomCanvas?
    private(set) var mode: PhotoFullscreenMode = .height
    private var surface: PhotoFullscreenSurface?
    private var subscription: AnyCancellable?
    private var screenObserver: NSObjectProtocol?
    private var sourceCloseObserver: NSObjectProtocol?
    private var loadTask: Task<Void, Never>?
    private var loadKey = ""
    private var previousPresentation: NSApplication.PresentationOptions?

    init(model: LibraryModel) { self.model = model }

    // Return true only for keys owned by the viewer. In particular, a plain F
    // must remain text inside editors and must never open over a sheet.
    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let window, NSApp.keyWindow === window {
            if modifiers.isEmpty {
                switch event.keyCode {
                case 53: close()
                case 123: model?.move(-1); refresh()
                case 124: model?.move(1); refresh()
                default:
                    if event.charactersIgnoringModifiers?.lowercased() == "f", !event.isARepeat { toggle() }
                }
                return true
            }
            // Keep macOS application/window shortcuts, but never dispatch photo
            // editing or library navigation commands behind the full-screen view.
            if modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w" {
                close(); return true
            }
            if modifiers.contains(.command), ["q", "h", "m", "\t"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "") { return false }
            if modifiers.contains(.control) { return false }
            return true
        }
        guard window == nil, modifiers.isEmpty,
              event.charactersIgnoringModifiers?.lowercased() == "f",
              canOpen(from: NSApp.keyWindow) else { return false }
        if !event.isARepeat { toggle() }
        return true
    }

    private func canOpen(from window: NSWindow?) -> Bool {
        guard let window, window.identifier?.rawValue == "main", model?.selected != nil,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
              model?.showingTrashQuit != true, model?.showingPhotoPath != true,
              model?.showingExclusions != true, model?.trashing != true,
              model?.errorMessage == nil, model?.notice == nil else { return false }
        return true
    }

    func toggle() {
        if window != nil {
            switch mode {
            case .width: close(); return
            case .height: mode = .actualPixels
            case .actualPixels: mode = .width
            }
            canvas?.fullscreenMode = mode
            refresh()
            return
        }
        mode = .height
        guard let source = NSApp.keyWindow, canOpen(from: source), let screen = source.screen else { return }
        sourceWindow = source; previousResponder = source.firstResponder
        let viewer = PhotoFullscreenWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        viewer.identifier = NSUserInterfaceItemIdentifier("photo-fullscreen")
        viewer.backgroundColor = .black
        viewer.isOpaque = true; viewer.hasShadow = false; viewer.isReleasedWhenClosed = false
        viewer.animationBehavior = .none
        viewer.hidesOnDeactivate = true
        viewer.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        viewer.delegate = self
        let content = PhotoFullscreenSurface(frame: NSRect(origin: .zero, size: screen.frame.size))
        content.canvas.fullscreenMode = mode
        content.canvas.onMove = { [weak self] delta in self?.model?.move(delta); self?.refresh() }
        content.canvas.onGrid = { [weak self] in self?.close() }
        viewer.contentView = content
        window = viewer; surface = content; canvas = content.canvas
        model?.photoFullscreen = true
        subscription = model?.objectWillChange.sink { [weak self] _ in
            // objectWillChange precedes the published value assignment.
            DispatchQueue.main.async { self?.refresh() }
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateScreen() }
        }
        sourceCloseObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: source, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(restoreFocus: false) }
        }
        viewer.makeKeyAndOrderFront(nil)
        viewer.makeFirstResponder(content.canvas)
        refresh()
    }

    func close(restoreFocus: Bool = true) {
        guard let viewer = window else { return }
        window = nil
        loadTask?.cancel(); loadTask = nil; loadKey = ""
        subscription = nil
        for observer in [screenObserver, sourceCloseObserver].compactMap({ $0 }) { NotificationCenter.default.removeObserver(observer) }
        screenObserver = nil; sourceCloseObserver = nil
        restorePresentation()
        viewer.delegate = nil; viewer.orderOut(nil); viewer.close()
        surface = nil; canvas = nil
        model?.photoFullscreen = false
        if restoreFocus, let sourceWindow {
            sourceWindow.makeKeyAndOrderFront(nil)
            if let previousResponder { sourceWindow.makeFirstResponder(previousResponder) }
        }
        sourceWindow = nil; previousResponder = nil
    }

    func windowWillClose(_ notification: Notification) { close() }
    func windowDidBecomeKey(_ notification: Notification) {
        guard window != nil else { return }
        if previousPresentation == nil { previousPresentation = NSApp.presentationOptions }
        NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
    }
    func windowDidResignKey(_ notification: Notification) { restorePresentation() }
    func windowDidChangeBackingProperties(_ notification: Notification) { refresh() }
    private func restorePresentation() {
        if let previousPresentation { NSApp.presentationOptions = previousPresentation; self.previousPresentation = nil }
    }
    private func updateScreen() {
        guard let window, let screen = sourceWindow?.screen ?? window.screen ?? NSScreen.main else { close(); return }
        window.setFrame(screen.frame, display: true)
        refresh()
    }

    private func refresh() {
        guard let window, let model, let surface else { return }
        // Quit-with-pending-trash and other library sheets must never be hidden
        // behind the photo window. The normal library owns their interaction.
        if model.showingTrashQuit || model.showingPhotoPath || model.showingExclusions || model.trashing || model.errorMessage != nil || model.notice != nil {
            close(); return
        }
        guard let photo = model.selected else { close(); return }
        let pixelWidth = Int(ceil(window.contentLayoutRect.width * window.backingScaleFactor))
        let pixelHeight = Int(ceil(window.contentLayoutRect.height * window.backingScaleFactor))
        let requestedMode = mode
        let key = "\(photo.version)-\(photo.local)-\(model.accessRevision)-\(model.restoringAccess)-\(pixelWidth)-\(pixelHeight)-\(mode.rawValue)"
        guard key != loadKey else { return }
        loadKey = key
        loadTask?.cancel()
        surface.canvas.show(nil, id: photo.version)
        surface.setStatus(loading: true)
        let restoring = model.restoringAccess
        loadTask = Task { [weak self, weak surface] in
            do {
                if requestedMode == .actualPixels {
                    // Decode the original dimensions; a downsampled preview cannot
                    // represent one source pixel per physical display pixel.
                    guard !restoring else { return }
                    let original = try await ImagePipeline.shared.image(for: photo, pixels: 0, priority: 3)
                    try Task.checkCancellation()
                    guard self?.loadKey == key, let surface else { return }
                    surface.canvas.show(original, id: photo.version)
                    surface.setStatus(loading: false)
                    return
                }
                let thumbnail = try await ImagePipeline.shared.image(for: photo, priority: 3, allowOriginal: !restoring)
                try Task.checkCancellation()
                guard self?.loadKey == key, let surface else { return }
                surface.canvas.show(thumbnail, id: photo.version)
                surface.setStatus(loading: false)
                guard !restoring else { return }
                // ImagePipeline takes the long edge; fit the requested axis at
                // physical display resolution in either orientation.
                let ratio = thumbnail.size.height / max(1, thumbnail.size.width)
                let target = requestedMode == .width
                    ? CGFloat(pixelWidth) * max(1, ratio)
                    : CGFloat(pixelHeight) * max(1, 1 / max(0.0001, ratio))
                let pixels = Int(ceil(target))
                let detailed = try await ImagePipeline.shared.image(for: photo, pixels: max(1, pixels), priority: 3)
                try Task.checkCancellation()
                guard self?.loadKey == key else { return }
                surface.canvas.show(detailed, id: photo.version)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, self?.loadKey == key, !restoring else { return }
                surface?.setStatus(loading: false, failure: "No se ha podido cargar la foto.")
            }
        }
    }
}

private final class PhotoFullscreenWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class PhotoFullscreenSurface: NSView {
    let canvas = ZoomCanvas()
    private let spinner = NSProgressIndicator()
    private let message = NSTextField(wrappingLabelWithString: "")
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; layer?.backgroundColor = NSColor.black.cgColor
        appearance = NSAppearance(named: .darkAqua)
        canvas.fullscreenMode = .width
        addSubview(canvas)
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        addSubview(spinner)
        message.textColor = .white; message.alignment = .center; message.isHidden = true
        addSubview(message)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        canvas.frame = bounds
        spinner.frame = NSRect(x: bounds.midX - 10, y: bounds.midY - 10, width: 20, height: 20)
        message.frame = NSRect(x: bounds.midX - 200, y: bounds.midY - 24, width: 400, height: 48)
    }
    func setStatus(loading: Bool, failure: String? = nil) {
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        message.stringValue = failure ?? ""; message.isHidden = failure == nil
    }
}
