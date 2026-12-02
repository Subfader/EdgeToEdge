import AppKit
import os
import Photos

let logger = Logger(subsystem: "local.edgetoedge", category: "viewer")

/// Loads the screen-size image for each item, keeps recent ones in memory and loads the next ones
/// ahead of time, so stepping forward and back is instant once an image has been seen or prefetched.
///
/// Photos-library items are requested from Photos itself (HDR, at screen size). Photos serves them
/// from its own rendered versions, so edits and iCloud originals need no decoding here. RAW files
/// still have to be rendered by Photos (~1.5 s each), so the current item always goes first and
/// alone, and an interim mid-size image is shown meanwhile.
@MainActor
final class ImageLoader {
    /// Called on the main thread whenever a new or better image for an index arrives.
    var onImage: ((Int, CGImage) -> Void)?

    /// Fill needs images that cover the screen; Fit only needs them to fit (5× fewer pixels for a
    /// portrait photo). Changing it reloads images at the new size.
    var fill = false {
        didSet {
            guard fill != oldValue else { return }
            complete.removeAll() // keep showing what we have until the new size arrives
            cancelRequests { _ in true }
            pump()
        }
    }

    private let items: MediaList
    private let targetPixels: CGSize
    private let headroom: CGFloat
    private let memoryBudget: Int
    private var current = 0
    private var direction = 1 // the way the user is moving through the list
    private var images: [Int: CGImage] = [:]
    private var complete: Set<Int> = []                // images[i] is the full-quality one
    private var requests: [Int: PHImageRequestID] = [:]
    private var fileLoads: Set<Int> = []
    private var startTimes: [Int: CFAbsoluteTime] = [:]

    private var zoom: (index: Int, source: ZoomSource)?
    private var zoomLoading: Int?
    private var zoomRequest: PHImageRequestID?
    private var zoomCompletion: ((ZoomSource) -> Void)?

    init(items: MediaList, start: Int, targetPixels: CGSize, headroom: CGFloat) {
        self.items = items
        current = start
        self.targetPixels = targetPixels
        self.headroom = headroom
        // Up to an eighth of the Mac's memory, at most 2 GB: ~20–100 screen-size photos.
        memoryBudget = Int(min(2 << 30, ProcessInfo.processInfo.physicalMemory / 8))
    }

    func image(at index: Int) -> CGImage? { images[index] }

    /// Makes `index` current: loads it first, then the ones ahead and behind.
    func focus(on index: Int) {
        if index != current { direction = index > current ? 1 : -1 }
        current = index
        if let zoomIndex = zoom?.index ?? zoomLoading, zoomIndex != index { dropZoomSource() }
        let wanted = Set(prefetchOrder)
        cancelRequests { $0 != index && !wanted.contains($0) }
        evict()
        pump()
    }

    func cancelAll() {
        cancelRequests { _ in true }
        dropZoomSource()
    }

    // MARK: Scheduling

    /// Neighbours worth loading, most likely next first: mostly ahead in the direction of travel.
    private var prefetchOrder: [Int] {
        let d = direction
        return [current + d, current - d, current + 2 * d, current + 3 * d, current - 2 * d, current + 4 * d, current + 5 * d]
            .filter(items.indices.contains)
    }

    /// Starts loads: the current item alone until it's done, then up to two neighbours at a time.
    private func pump() {
        guard items.indices.contains(current) else { return }
        if !complete.contains(current) {
            load(current)
            return
        }
        for i in prefetchOrder where !complete.contains(i) {
            guard requests.count + fileLoads.count < 2 else { return }
            load(i)
        }
    }

    private func cancelRequests(where shouldCancel: (Int) -> Bool) {
        for (i, id) in requests where shouldCancel(i) {
            PHImageManager.default().cancelImageRequest(id)
            requests[i] = nil
        }
    }

    /// Frees the images furthest from the current one while over the memory budget.
    private func evict() {
        var total = images.values.reduce(0) { $0 + $1.bytesPerRow * $1.height }
        for i in images.keys.sorted(by: { abs($0 - current) > abs($1 - current) }) {
            guard total > memoryBudget, abs(i - current) > 1 else { break }
            total -= images[i].map { $0.bytesPerRow * $0.height } ?? 0
            images[i] = nil
            complete.remove(i)
        }
    }

    // MARK: Loading

    private func load(_ i: Int) {
        guard requests[i] == nil, !fileLoads.contains(i) else { return }
        startTimes[i] = CFAbsoluteTimeGetCurrent()
        switch items[i] {
        case .asset(let asset):
            let options = PHImageRequestOptions()
            options.version = .current
            options.deliveryMode = .opportunistic     // interim lower-quality images first, then the full one
            options.allowSecondaryDegradedImage = true // a mid-size interim image, not just a thumbnail
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            options.preferHDR = true
            options.targetHDRHeadroom = headroom
            requests[i] = PHImageManager.default().requestImage(
                for: asset, targetSize: targetPixels, contentMode: fill ? .aspectFill : .aspectFit, options: options
            ) { [weak self] image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                let error = info?[PHImageErrorKey] as? Error
                let cgImage = image.flatMap(Self.cgImage)
                DispatchQueue.main.async {
                    guard let self, !cancelled else { return }
                    if let cgImage {
                        self.store(cgImage, at: i, complete: !degraded)
                    } else if let error {
                        logger.error("item \(i) failed: \(error.localizedDescription, privacy: .public)")
                    }
                    if !degraded {
                        self.requests[i] = nil
                        self.pump()
                    }
                }
            }
        case .file(let url):
            guard !items[i].isVideo else {
                complete.insert(i) // nothing to load
                return
            }
            fileLoads.insert(i)
            let target = targetPixels
            DispatchQueue.global(qos: i == current ? .userInitiated : .utility).async { [weak self] in
                let image = (try? Data(contentsOf: url)).flatMap { ImageDecoder.image(from: $0, covering: target) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.fileLoads.remove(i)
                    if let image { self.store(image, at: i, complete: true) }
                    self.pump()
                }
            }
        }
    }

    private func store(_ image: CGImage, at i: Int, complete isComplete: Bool) {
        guard !complete.contains(i) else { return } // never replace the full-quality image
        // Don't swap a larger image we already have (e.g. before a Fit/Fill change) for an interim one.
        if !isComplete, let existing = images[i], existing.width >= image.width { return }
        images[i] = image
        if isComplete { complete.insert(i) }
        let ms = (CFAbsoluteTimeGetCurrent() - (startTimes[i] ?? 0)) * 1000
        logger.debug("item \(i) \(isComplete ? "full" : "interim", privacy: .public) after \(ms, format: .fixed(precision: 0)) ms: \(image.width)x\(image.height), \(image.bitsPerComponent) bit, headroom \(image.contentHeadroom, format: .fixed(precision: 2)) \(i == self.current ? "(current)" : "(prefetch)", privacy: .public)")
        onImage?(i, image)
        evict()
    }

    /// The CGImage behind an NSImage, without redrawing it (which could drop the HDR range).
    nonisolated static func cgImage(_ image: NSImage) -> CGImage? {
        if let rep = image.representations.first as? NSBitmapImageRep, let cgImage = rep.cgImage { return cgImage }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // MARK: Full-resolution source for zooming

    /// Calls `completion` with the full-resolution source of `index`, loading it if needed (once).
    func zoomSource(for index: Int, completion: @escaping (ZoomSource) -> Void) {
        if let zoom, zoom.index == index {
            completion(zoom.source)
            return
        }
        guard zoomLoading != index else {
            zoomCompletion = completion // only the latest caller still matters
            return
        }
        dropZoomSource()
        zoomCompletion = completion
        zoomLoading = index
        let start = CFAbsoluteTimeGetCurrent()

        switch items[index] {
        case .asset(let asset):
            // Photos' own full-size render: includes edits, and RAW files come out as Photos shows them.
            let options = PHImageRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            options.preferHDR = true
            options.targetHDRHeadroom = headroom
            zoomRequest = PHImageManager.default().requestImage(
                for: asset, targetSize: PHImageManagerMaximumSize, contentMode: .default, options: options
            ) { [weak self] image, _ in
                let source = image.flatMap(Self.cgImage).map(ZoomSource.init(cgImage:))
                DispatchQueue.main.async { self?.zoomLoaded(source, index, start) }
            }
        case .file(let url):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let source = (try? Data(contentsOf: url)).flatMap(ZoomSource.init(data:))
                DispatchQueue.main.async { self?.zoomLoaded(source, index, start) }
            }
        }
    }

    private func zoomLoaded(_ source: ZoomSource?, _ index: Int, _ start: CFAbsoluteTime) {
        guard zoomLoading == index else { return }
        zoomLoading = nil
        zoomRequest = nil
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        guard let source else {
            logger.error("item \(index) full-size image failed after \(ms, format: .fixed(precision: 0)) ms")
            return
        }
        logger.debug("item \(index) full-size image after \(ms, format: .fixed(precision: 0)) ms: \(Int(source.image.extent.width))x\(Int(source.image.extent.height))")
        zoom = (index, source)
        zoomCompletion?(source)
        zoomCompletion = nil
    }

    private func dropZoomSource() {
        if let zoomRequest { PHImageManager.default().cancelImageRequest(zoomRequest) }
        zoomRequest = nil
        zoomLoading = nil
        zoom = nil
        zoomCompletion = nil
    }
}
