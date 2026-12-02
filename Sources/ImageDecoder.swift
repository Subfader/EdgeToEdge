import CoreImage
import Foundation
import ImageIO

enum ImageDecoder {
    static let context = CIContext(options: [.cacheIntermediates: false, .name: "EdgeToEdge"])
    private static let hdrSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    /// Decodes `data` at the smallest size that still covers `target` pixels in both Fit and Fill, with HDR.
    ///
    /// Fast path for gain-map photos (iPhone HDR, most modern cameras): ImageIO decodes the SDR base
    /// image at reduced size and Core Image applies the small gain map on the GPU. That gives the
    /// same pixels as ImageIO's own HDR decode in a fraction of the time (48 MP: ~0.3 s instead of ~1 s).
    static func image(from data: Data, covering target: CGSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let size = orientedPixelSize(of: source)
        else { return nil }

        // Fill needs the larger of the two scale factors; never upscale.
        let scale = min(1, max(target.width / size.width, target.height / size.height))
        let maxSide = Int((max(size.width, size.height) * scale).rounded(.up))
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]

        if let gainMap = CIImage(data: data, options: [.auxiliaryHDRGainMap: true, .applyOrientationProperty: true]),
           let base = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            let hdr = CIImage(cgImage: base).applyingGainMap(gainMap)
            return render(hdr, in: hdr.extent.integral)
        }
        // No gain map: an SDR photo, or HDR stored natively (PQ/HLG), which ImageIO handles directly.
        options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func orientedPixelSize(of source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0
        else { return nil }
        // EXIF orientations 5–8 are rotated by 90°.
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// Renders now (not lazily at display time) into a half-float, extended-range image tagged with
    /// its HDR headroom, which Core Animation shows without further conversion.
    static func render(_ image: CIImage, in rect: CGRect, headroom: Float? = nil) -> CGImage? {
        let width = Int(rect.width), height = Int(rect.height), rowBytes = width * 8
        guard width > 0, height > 0, let buffer = NSMutableData(length: rowBytes * height) else { return nil }
        context.render(image, toBitmap: buffer.mutableBytes, rowBytes: rowBytes, bounds: rect, format: .RGBAh, colorSpace: hdrSpace)
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = CGDataProvider(data: buffer),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                                    bytesPerRow: rowBytes, space: hdrSpace, bitmapInfo: info, provider: provider,
                                    decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return CGImageCreateCopyWithContentHeadroom(headroom ?? image.contentHeadroom, cgImage) ?? cgImage
    }
}

/// The full-resolution HDR photo, for zooming. Only the visible region is ever rendered, at screen
/// resolution, so even a 48 MP photo never needs a 390 MB bitmap (which would freeze the screen).
final class ZoomSource: @unchecked Sendable { // immutable; CIImage and CIContext are thread-safe
    let image: CIImage
    private let headroom: Float

    init(image: CIImage) {
        self.image = image
        headroom = image.contentHeadroom
    }

    convenience init(cgImage: CGImage) {
        self.init(image: CIImage(cgImage: cgImage))
    }

    convenience init?(data: Data) {
        guard let base = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        if let gainMap = CIImage(data: data, options: [.auxiliaryHDRGainMap: true, .applyOrientationProperty: true]) {
            self.init(image: base.applyingGainMap(gainMap))
        } else {
            self.init(image: CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]) ?? base)
        }
    }

    /// Renders the part given in unit coordinates (0…1, origin bottom-left) with at most `outputPixels`.
    /// Returns the image and the unit rect it really covers (snapped to whole photo pixels).
    func render(unitRect: CGRect, outputPixels: CGSize) -> (image: CGImage, unitRect: CGRect)? {
        let extent = image.extent
        let size = extent.size
        let region = CGRect(x: unitRect.minX * size.width, y: unitRect.minY * size.height,
                            width: unitRect.width * size.width, height: unitRect.height * size.height)
            .integral.intersection(CGRect(origin: .zero, size: size))
        guard region.width >= 1, region.height >= 1 else { return nil }

        let scale = min(1, max(outputPixels.width / region.width, outputPixels.height / region.height))
        // Scale the whole (lazy) image and cut out the region afterwards, so edges get real neighbours.
        var moved = image.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -region.minX - extent.minX, y: -region.minY - extent.minY))
        if scale < 0.999 {
            moved = moved.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        }
        let rect = CGRect(x: 0, y: 0, width: max(1, (region.width * scale).rounded(.down)),
                          height: max(1, (region.height * scale).rounded(.down)))
        guard let cgImage = ImageDecoder.render(moved, in: rect, headroom: headroom) else { return nil }
        let covered = CGRect(x: region.minX / size.width, y: region.minY / size.height,
                             width: region.width / size.width, height: region.height / size.height)
        return (cgImage, covered)
    }
}
