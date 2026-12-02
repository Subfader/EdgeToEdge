import AppKit
import AVFoundation

/// A borderless panel that covers the whole display panel, including the strips beside the camera
/// cutout. macOS keeps those strips for the menu bar and leaves them black in regular fullscreen.
final class EdgePanel: NSPanel {
    init(screen: NSScreen) {
        // nonactivatingPanel: the panel can take key presses even if macOS declines to activate us.
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .screenSaver // above the menu bar, so nothing is drawn beside the cutout
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle] // also over Photos' own fullscreen Space
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // Never let AppKit nudge the frame below the menu bar / cutout.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Logs incoming input at debug level (visible only while streaming logs), to see what the
    /// touch screen, trackpad and mouse deliver.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .keyDown, .keyUp, .flagsChanged, .cursorUpdate, .mouseEntered, .mouseExited:
            break
        case .scrollWheel:
            logger.debug("input scroll phase \(event.phase.rawValue) momentum \(event.momentumPhase.rawValue) precise \(event.hasPreciseScrollingDeltas) dx \(event.scrollingDeltaX, format: .fixed(precision: 1)) dy \(event.scrollingDeltaY, format: .fixed(precision: 1))")
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            logger.debug("input mouse \(event.type.rawValue) subtype \(event.subtype.rawValue) clicks \(event.clickCount)")
        default:
            logger.debug("input type \(event.type.rawValue)")
        }
        super.sendEvent(event)
    }
}

/// Shows one photo (or video) over the full panel, with zoom and pan, plus a small fading HUD.
///
/// The photo sits in `contentLayer`, whose bounds are the photo's size at zoom 1 (Fit or Fill) and
/// whose transform applies the zoom. While zoomed, `detailLayer` holds a sharp rendering of just
/// the visible part on top of the screen-size image.
///
/// Gestures go through gesture recognizers, which on macOS 27 take touch-screen touches as well
/// as trackpad and mouse input: drag or swipe = next/previous (or pan when zoomed), pinch = zoom,
/// double-click / double-tap = zoom to actual pixels and back. On the trackpad, two fingers swiped
/// down close the viewer.
final class EdgeView: NSView {
    struct DetailRequest {
        let unitRect: CGRect     // visible part of the photo, 0…1, origin bottom-left
        let outputPixels: CGSize // screen pixels it covers
    }

    let playerLayer = AVPlayerLayer()
    var onKey: ((NSEvent) -> Bool)?
    /// Asks to move by ±1; returns false at either end of the list.
    var onStep: ((Int) -> Bool)?
    /// Asks to close, as Esc does.
    var onDismiss: (() -> Void)?
    var onGeometryChange: (() -> Void)?

    /// Fill crops the photo to cover every pixel; Fit shows all of it, using the full panel height.
    var fill = false {
        didSet { resetZoom() }
    }
    private(set) var zoom: CGFloat = 1

    private let contentLayer = CALayer()
    private let imageLayer = CALayer()
    private let detailLayer = CALayer()
    private var contentCenter = CGPoint.zero // where the photo's centre sits, in view coordinates
    private var swipeOffset: CGFloat = 0     // horizontal drag while swiping to the next photo
    private var pixels = CGSize.zero         // full-resolution size of the current item; zero = unknown

    private let hud = NSVisualEffectView()
    private let hudLabel = NSTextField(labelWithString: "")
    private var hudFade: DispatchWorkItem?
    private var swipe = CGPoint.zero // two-finger scroll so far, in scrolling deltas
    private var panIsSwipe = false
    private var lastPan = CGPoint.zero
    private var pinchStartZoom: CGFloat = 1
    private var lastPinchPoint = CGPoint.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        contentCenter = CGPoint(x: bounds.midX, y: bounds.midY)

        for hdrLayer in [imageLayer, detailLayer] {
            hdrLayer.contentsGravity = .resize // the layer always has the photo's exact aspect ratio
            // Let HDR photos use the XDR headroom, as Photos does.
            if #available(macOS 26, *) {
                hdrLayer.preferredDynamicRange = .high
            } else {
                hdrLayer.wantsExtendedDynamicRangeContent = true
            }
        }
        imageLayer.actions = ["bounds": NSNull(), "position": NSNull()] // keep the cross-fade on `contents`
        detailLayer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        playerLayer.videoGravity = .resizeAspect
        contentLayer.addSublayer(imageLayer)
        contentLayer.addSublayer(detailLayer)
        contentLayer.addSublayer(playerLayer)
        layer?.addSublayer(contentLayer)

        let pan = NSPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        if #available(macOS 27, *) { pan.maximumNumberOfTouches = 1 } // two fingers belong to the pinch
        addGestureRecognizer(pan)
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        addGestureRecognizer(doubleClick)

        hud.material = .hudWindow
        hud.blendingMode = .withinWindow
        hud.state = .active
        hud.wantsLayer = true
        hud.layer?.cornerRadius = 10
        hud.alphaValue = 0
        hud.translatesAutoresizingMaskIntoConstraints = false
        hudLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        hudLabel.textColor = .white
        hudLabel.translatesAutoresizingMaskIntoConstraints = false
        hud.addSubview(hudLabel)
        addSubview(hud)
        NSLayoutConstraint.activate([
            hudLabel.leadingAnchor.constraint(equalTo: hud.leadingAnchor, constant: 14),
            hudLabel.trailingAnchor.constraint(equalTo: hud.trailingAnchor, constant: -14),
            hudLabel.topAnchor.constraint(equalTo: hud.topAnchor, constant: 7),
            hudLabel.bottomAnchor.constraint(equalTo: hud.bottomAnchor, constant: -7),
            hud.centerXAnchor.constraint(equalTo: centerXAnchor),
            hud.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -36),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        applyGeometry(animated: false)
    }

    // MARK: Content

    /// Starts showing a new item: `pixels` is its full-resolution size if known.
    func setContent(pixels: CGSize?, image: CGImage?) {
        self.pixels = pixels ?? .zero
        zoom = 1
        swipeOffset = 0
        contentCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        clearDetail()
        setImage(image, animated: false)
        applyGeometry(animated: false)
        window?.invalidateCursorRects(for: self)
    }

    func setImage(_ image: CGImage?, animated: Bool = true) {
        if let image {
            // Match the content's aspect ratio to the delivered image exactly, so it's never stretched.
            let aspect = CGFloat(image.width) / CGFloat(image.height)
            if pixels == .zero {
                pixels = CGSize(width: image.width, height: image.height)
                applyGeometry(animated: false)
            } else if abs(aspect - pixels.width / pixels.height) / aspect > 0.005 {
                let long = max(pixels.width, pixels.height)
                pixels = aspect >= 1 ? CGSize(width: long, height: long / aspect) : CGSize(width: long * aspect, height: long)
                applyGeometry(animated: false)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        imageLayer.contents = image
        CATransaction.commit()
    }

    func setDetail(_ image: CGImage, unitRect: CGRect) {
        let base = contentLayer.bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        detailLayer.frame = CGRect(x: unitRect.minX * base.width, y: unitRect.minY * base.height,
                                   width: unitRect.width * base.width, height: unitRect.height * base.height)
        detailLayer.contents = image
        detailLayer.isHidden = false
        CATransaction.commit()
    }

    func clearDetail() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        detailLayer.contents = nil
        detailLayer.isHidden = true
        CATransaction.commit()
    }

    /// What to render sharply for the current zoom and pan, or nil when not zoomed in.
    func detailRequest() -> DetailRequest? {
        guard zoom > 1.01, pixels != .zero else { return nil }
        let shown = shownRect
        let visible = shown.intersection(bounds)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { return nil }
        let unit = CGRect(x: (visible.minX - shown.minX) / shown.width, y: (visible.minY - shown.minY) / shown.height,
                          width: visible.width / shown.width, height: visible.height / shown.height)
        return DetailRequest(unitRect: unit, outputPixels: CGSize(width: visible.width * backingScale,
                                                                   height: visible.height * backingScale))
    }

    /// A short nudge showing there is nothing further in that direction.
    func bounce(_ direction: Int) {
        let nudge = CAKeyframeAnimation(keyPath: "position.x")
        let x = contentLayer.position.x
        nudge.values = [x, x - CGFloat(direction) * 40, x]
        nudge.duration = 0.25
        nudge.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
        contentLayer.add(nudge, forKey: "bounce")
    }

    // MARK: Zoom geometry

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    /// The photo's size in points at zoom 1.
    private var baseSize: CGSize {
        guard pixels.width > 0, pixels.height > 0 else { return bounds.size }
        let fit = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let cover = max(bounds.width / pixels.width, bounds.height / pixels.height)
        let scale = fill ? cover : fit
        return CGSize(width: pixels.width * scale, height: pixels.height * scale)
    }

    /// Where the photo is on screen right now (ignoring a swipe in progress).
    private var shownRect: CGRect {
        let base = baseSize
        let size = CGSize(width: base.width * zoom, height: base.height * zoom)
        return CGRect(x: contentCenter.x - size.width / 2, y: contentCenter.y - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// The zoom at which one photo pixel is one screen pixel.
    private var actualSizeZoom: CGFloat {
        guard pixels.width > 0 else { return 1 }
        return pixels.width / (baseSize.width * backingScale)
    }

    private var maxZoom: CGFloat { max(4, actualSizeZoom * 4) }
    private var zoomable: Bool { pixels != .zero }

    private func applyGeometry(animated: Bool) {
        let base = baseSize
        let size = CGSize(width: base.width * zoom, height: base.height * zoom)
        // Keep the photo covering the screen where it can; centre it where it's smaller.
        func clamp(_ value: CGFloat, _ length: CGFloat, _ available: CGFloat) -> CGFloat {
            length <= available ? available / 2 : min(max(value, available - length / 2), length / 2)
        }
        contentCenter = CGPoint(x: clamp(contentCenter.x, size.width, bounds.width),
                                y: clamp(contentCenter.y, size.height, bounds.height))

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.25)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        }
        contentLayer.bounds = CGRect(origin: .zero, size: base)
        contentLayer.position = CGPoint(x: contentCenter.x + swipeOffset, y: contentCenter.y)
        contentLayer.setAffineTransform(CGAffineTransform(scaleX: zoom, y: zoom))
        imageLayer.frame = contentLayer.bounds
        playerLayer.frame = contentLayer.bounds
        CATransaction.commit()
        onGeometryChange?()
    }

    /// Zooms so that the photo point under `point` stays under it.
    func setZoom(_ newValue: CGFloat, around point: CGPoint, animated: Bool = false) {
        guard zoomable else { return }
        var target = min(max(newValue, 1), maxZoom)
        if target < 1.01 { target = 1 }
        let offset = CGPoint(x: (point.x - contentCenter.x) / zoom, y: (point.y - contentCenter.y) / zoom)
        contentCenter = CGPoint(x: point.x - offset.x * target, y: point.y - offset.y * target)
        zoom = target
        applyGeometry(animated: animated)
        window?.invalidateCursorRects(for: self)
    }

    /// Between "whole photo" and actual pixels (at least 2×).
    func toggleZoom(at point: CGPoint? = nil) {
        let target = zoom > 1.01 ? 1 : max(actualSizeZoom, 2)
        setZoom(target, around: point ?? pointerOrCenter, animated: true)
        flashZoom()
    }

    func zoom(by factor: CGFloat) {
        setZoom(zoom * factor, around: pointerOrCenter, animated: true)
        flashZoom()
    }

    func resetZoom() {
        zoom = 1
        swipeOffset = 0
        contentCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        applyGeometry(animated: false)
        window?.invalidateCursorRects(for: self)
    }

    private func pan(by delta: CGSize) {
        contentCenter.x += delta.width
        contentCenter.y += delta.height
        applyGeometry(animated: false)
    }

    private var pointerOrCenter: CGPoint {
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if bounds.contains(point) { return point }
        }
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    private func flashZoom() {
        guard zoomable else { return }
        flash(zoom <= 1 ? (fill ? "Fill" : "Fit") : "\(Int((zoom / actualSizeZoom * 100).rounded())) %")
    }

    // MARK: HUD

    func flash(_ text: String) {
        hudLabel.stringValue = text
        hud.alphaValue = 1
        hudFade?.cancel()
        let fade = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.4
                self?.hud.animator().alphaValue = 0
            }
        }
        hudFade = fade
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: fade)
    }

    // MARK: Gestures (touch screen, trackpad, mouse)

    /// One finger (or a mouse drag): swipe to the next/previous photo, or pan while zoomed.
    @objc private func handlePan(_ gesture: NSPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            panIsSwipe = zoom <= 1
            lastPan = .zero
            logger.debug("gesture pan began, \(self.panIsSwipe ? "swipe" : "pan", privacy: .public)")
            if !panIsSwipe { NSCursor.closedHand.set() }
        case .changed:
            if panIsSwipe {
                swipeOffset = translation.x // the photo follows the finger
                applyGeometry(animated: false)
            } else {
                pan(by: CGSize(width: translation.x - lastPan.x, height: translation.y - lastPan.y))
            }
            lastPan = translation
        case .ended, .cancelled, .failed:
            if !panIsSwipe {
                if zoom > 1 { NSCursor.openHand.set() }
                return
            }
            let velocity = gesture.velocity(in: self).x
            logger.debug("gesture swipe ended dx \(translation.x, format: .fixed(precision: 0)) velocity \(velocity, format: .fixed(precision: 0))")
            // Far enough, or a quick flick in the same direction.
            let far = abs(translation.x) > bounds.width * 0.08
            let flick = abs(velocity) > 400 && abs(translation.x) > 20 && (velocity < 0) == (translation.x < 0)
            let direction = translation.x < 0 ? 1 : -1
            swipeOffset = 0
            if gesture.state == .ended, far || flick, onStep?(direction) == true { return }
            applyGeometry(animated: true) // snap back
        default:
            break
        }
    }

    /// Two-finger pinch on the touch screen or trackpad: zoom around the fingers, follow them while pinching.
    @objc private func handlePinch(_ gesture: NSMagnificationGestureRecognizer) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            pinchStartZoom = zoom
            lastPinchPoint = point
            logger.debug("gesture pinch began")
        case .changed:
            if zoom > 1 {
                pan(by: CGSize(width: point.x - lastPinchPoint.x, height: point.y - lastPinchPoint.y))
            }
            lastPinchPoint = point
            setZoom(pinchStartZoom * (1 + gesture.magnification), around: point)
        default:
            break
        }
    }

    @objc private func handleDoubleClick(_ gesture: NSClickGestureRecognizer) {
        toggleZoom(at: gesture.location(in: self))
    }

    // MARK: Other input

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        _ = onKey?(event) // swallow everything else instead of beeping
    }

    override func resetCursorRects() {
        if zoom > 1 { addCursorRect(bounds, cursor: .openHand) }
    }

    /// Two-finger double-tap on the trackpad.
    override func smartMagnify(with event: NSEvent) {
        toggleZoom(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        if zoom > 1 { NSCursor.closedHand.set() }
    }

    override func mouseUp(with event: NSEvent) {
        if zoom > 1 { NSCursor.openHand.set() }
    }

    /// Mouse wheel zooms. On the trackpad two fingers pan when zoomed; when not, a swipe sideways goes
    /// to the next/previous photo and a swipe down closes.
    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else {
            guard event.scrollingDeltaY != 0 else { return }
            setZoom(zoom * (event.scrollingDeltaY > 0 ? 1.15 : 1 / 1.15), around: convert(event.locationInWindow, from: nil))
            return
        }
        if zoom > 1 {
            pan(by: CGSize(width: event.scrollingDeltaX, height: -event.scrollingDeltaY))
            return
        }
        switch event.phase {
        case .began:
            swipe = .zero
        case .changed:
            swipe.x += event.scrollingDeltaX
            swipe.y += event.scrollingDeltaY
        case .ended:
            // Direction the fingers moved (right and down positive), regardless of the "natural
            // scrolling" setting. Whichever way they moved more decides.
            let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            let fingers = CGPoint(x: swipe.x * sign, y: swipe.y * sign)
            logger.debug("gesture two-finger swipe ended dx \(fingers.x, format: .fixed(precision: 0)) dy \(fingers.y, format: .fixed(precision: 0))")
            if abs(fingers.x) >= abs(fingers.y) {
                if abs(fingers.x) > 40 { _ = onStep?(fingers.x < 0 ? 1 : -1) }
            } else if fingers.y > 60 {
                onDismiss?()
            }
            swipe = .zero
        default:
            break
        }
    }
}
