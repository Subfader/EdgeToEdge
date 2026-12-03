import AppKit
import AVFoundation
import Carbon.HIToolbox
import Photos
import UniformTypeIdentifiers

enum MediaItem {
    case asset(PHAsset)
    case file(URL)

    var isVideo: Bool {
        switch self {
        case .asset(let asset): asset.mediaType == .video
        case .file(let url): UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) ?? false
        }
    }

    /// Full-resolution size, if it can be known without loading the item.
    var pixelSize: CGSize? {
        switch self {
        case .asset(let asset):
            asset.pixelWidth > 0 && asset.pixelHeight > 0 ? CGSize(width: asset.pixelWidth, height: asset.pixelHeight) : nil
        case .file(let url):
            CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(ImageDecoder.orientedPixelSize)
        }
    }
}

/// The items the viewer steps through: a fixed list, or a lazy Photos fetch result such as the
/// whole library (which can hold tens of thousands of items, so they're not copied into an array).
struct MediaList {
    let count: Int
    private let item: (Int) -> MediaItem

    init(_ items: [MediaItem]) {
        count = items.count
        item = { items[$0] }
    }

    init(_ fetchResult: PHFetchResult<PHAsset>) {
        count = fetchResult.count
        item = { .asset(fetchResult.object(at: $0)) }
    }

    var indices: Range<Int> { 0..<count }
    subscript(index: Int) -> MediaItem { item(index) }
}

enum Prefs {
    static var fill: Bool {
        get { UserDefaults.standard.bool(forKey: "fill") }
        set { UserDefaults.standard.set(newValue, forKey: "fill") }
    }
}

/// Shows a list of photos/videos edge-to-edge on one screen. Esc, Space or a two-finger swipe down
/// closes (on a video Space plays/pauses, as in Photos), Return closes and opens the item in Photos' editor, ←/→ or a swipe
/// navigates, F switches Fit/Fill, pinch / double-click / Z zooms, drag pans.
@MainActor
final class Viewer {
    var onClose: (() -> Void)?

    private let items: MediaList
    private var index: Int
    private let startIndex: Int
    private let screen: NSScreen
    private let panel: EdgePanel
    private let view: EdgeView
    private let loader: ImageLoader
    private let previousApp: NSRunningApplication?
    private var player: AVPlayer?
    private var videoRequest: PHImageRequestID?
    private var resignObserver: NSObjectProtocol?
    private var brightnessBoost: BrightnessBoost?
    private var isClosed = false
    private var detailWork: DispatchWorkItem?
    private var detailGeneration = 0 // ignores renders for a zoom/pan the user has already left
    private let detailQueue = DispatchQueue(label: "EdgeToEdge.detail", qos: .userInitiated)

    init(items: MediaList, start: Int, screen: NSScreen) {
        self.items = items
        index = start
        startIndex = start
        self.screen = screen
        panel = EdgePanel(screen: screen)
        view = EdgeView(frame: NSRect(origin: .zero, size: screen.frame.size))
        loader = ImageLoader(
            items: items,
            start: start,
            targetPixels: CGSize(width: screen.frame.width * screen.backingScaleFactor,
                                 height: screen.frame.height * screen.backingScaleFactor),
            headroom: screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        )
        previousApp = NSWorkspace.shared.frontmostApplication
        panel.contentView = view
        view.fill = Prefs.fill
        loader.fill = Prefs.fill
        view.onKey = { [weak self] in self?.handleKey($0) ?? false }
        view.onStep = { [weak self] in self?.step($0) ?? false }
        view.onDismiss = { [weak self] in self?.close(returningToPhotos: true) }
        view.onGeometryChange = { [weak self] in self?.scheduleDetail() }
        loader.onImage = { [weak self] i, image in
            guard let self, i == self.index, !self.isClosed else { return }
            self.view.setImage(image)
        }
    }

    func show() {
        brightnessBoost = BrightnessBoost(screen: screen) // full brightness while open; set back in close()
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(view)
        NSApp.activate()
        // Close when the user switches away (⌘Tab, Spotlight…), or the panel would keep covering
        // the screen while keys go to another app. Checked a tick later to ignore the brief
        // key change while we activate.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.panel.isKeyWindow else { return }
                self.close()
            }
        }
        load()
    }

    /// `returningToPhotos`: you closed it yourself (Esc, Space, ⌥Space, swipe down) rather than by switching to
    /// another app, so if you came from Photos and moved on to another photo, Photos opens that one.
    /// `editing`: you closed it with Return, so Photos opens the item you ended on in its editor.
    func close(returningToPhotos: Bool = false, editing: Bool = false) {
        guard !isClosed else { return }
        isClosed = true
        brightnessBoost?.end()
        brightnessBoost = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        detailWork?.cancel()
        detailGeneration += 1
        loader.cancelAll()
        stopVideo()
        if editing, case .asset(let asset) = items[index] {
            // Keep covering the screen until Photos is in its editor (at most 3 s), as below.
            let panel = panel
            PhotosBridge.reveal(id: asset.localIdentifier, edit: true) { panel.orderOut(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { panel.orderOut(nil) }
            // Photos gets the keyboard, wherever you came from. A Photos that isn't running is
            // started by `reveal`, and comes to the front by itself.
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Photos").first?.activate()
            onClose?()
            return
        }
        if returningToPhotos, index != startIndex, previousApp?.bundleIdentifier == "com.apple.Photos",
           case .asset(let asset) = items[index] {
            // Photos can only get there by opening the photo and going back to the grid. Keep
            // covering the screen meanwhile, so all you see is the grid with that photo selected
            // (at most 3 s, should Photos not answer).
            let panel = panel
            PhotosBridge.reveal(id: asset.localIdentifier) { panel.orderOut(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { panel.orderOut(nil) }
        } else {
            panel.orderOut(nil)
        }
        if let previousApp, previousApp != .current {
            previousApp.activate() // hand the keyboard back to Photos
        }
        onClose?()
    }

    // MARK: Navigation

    private func handleKey(_ event: NSEvent) -> Bool {
        switch Int(event.keyCode) {
        case kVK_Escape: close(returningToPhotos: true)
        case kVK_RightArrow, kVK_DownArrow: _ = step(1)
        case kVK_LeftArrow, kVK_UpArrow: _ = step(-1)
        case kVK_Space:
            // As in Photos: Space plays/pauses a video and closes a photo. A held-down Space (still
            // down from the ⌥Space that opened the viewer) doesn't close it again.
            if items[index].isVideo { togglePlayback() } else if !event.isARepeat { close(returningToPhotos: true) }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            // A held-down key from the app you came from doesn't close it right away.
            if !event.isARepeat { close(returningToPhotos: true, editing: true) }
        case kVK_ANSI_KeypadPlus: view.zoom(by: 1.5)
        case kVK_ANSI_KeypadMinus: view.zoom(by: 1 / 1.5)
        default:
            // Letters by character, so they work on any keyboard layout (Z is elsewhere on QWERTZ).
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z": view.toggleZoom()
            case "+", "=": view.zoom(by: 1.5)
            case "-": view.zoom(by: 1 / 1.5)
            case "0": view.resetZoom()
            case "f":
                Prefs.fill.toggle()
                view.fill = Prefs.fill
                loader.fill = Prefs.fill
                view.flash(Prefs.fill ? "Fill — cropped to every edge" : "Fit — whole photo, full height")
            default: return false
            }
        }
        return true
    }

    /// Moves by `delta`; returns false (and nudges the photo) at either end of the list.
    private func step(_ delta: Int) -> Bool {
        let next = index + delta
        guard items.indices.contains(next) else {
            view.bounce(delta)
            return false
        }
        index = next
        load()
        return true
    }

    private func load() {
        stopVideo()
        detailWork?.cancel()
        detailGeneration += 1
        let item = items[index]
        loader.focus(on: index) // starts this item, then the neighbours
        view.setContent(pixels: item.pixelSize, image: loader.image(at: index)) // cached → instant
        NSCursor.setHiddenUntilMouseMoves(true)

        guard item.isVideo else { return }
        switch item {
        case .asset(let asset):
            let options = PHVideoRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            let i = index
            videoRequest = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] playerItem, _ in
                DispatchQueue.main.async {
                    guard let self, let playerItem, i == self.index, !self.isClosed else { return }
                    self.play(playerItem)
                }
            }
        case .file(let url):
            play(AVPlayerItem(url: url))
        }
    }

    // MARK: Zoom detail

    /// After zooming or panning settles, renders the visible part of the photo at full sharpness.
    private func scheduleDetail() {
        detailWork?.cancel()
        detailGeneration += 1
        guard !isClosed, !items[index].isVideo, let request = view.detailRequest() else {
            view.clearDetail()
            return
        }
        let generation = detailGeneration
        let i = index
        let work = DispatchWorkItem { [weak self] in
            self?.loader.zoomSource(for: i) { [weak self] source in
                guard let self, generation == self.detailGeneration else { return }
                self.detailQueue.async { [weak self] in
                    let start = CFAbsoluteTimeGetCurrent()
                    let result = source.render(unitRect: request.unitRect, outputPixels: request.outputPixels)
                    let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
                    DispatchQueue.main.async {
                        guard let self, generation == self.detailGeneration, let result else { return }
                        logger.debug("item \(i) zoom detail \(result.image.width)x\(result.image.height) in \(ms, format: .fixed(precision: 0)) ms")
                        self.view.setDetail(result.image, unitRect: result.unitRect)
                    }
                }
            }
        }
        detailWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    // MARK: Video

    private func play(_ item: AVPlayerItem) {
        let player = AVPlayer(playerItem: item)
        self.player = player
        view.playerLayer.player = player
        player.play()
    }

    private func togglePlayback() {
        guard let player else { return }
        if player.rate == 0 {
            if let item = player.currentItem, item.currentTime() >= item.duration { player.seek(to: .zero) }
            player.play()
        } else {
            player.pause()
        }
    }

    private func stopVideo() {
        if let videoRequest { PHImageManager.default().cancelImageRequest(videoRequest) }
        videoRequest = nil
        player?.pause()
        player = nil
        view.playerLayer.player = nil
    }
}
