import CoreImage
import CoreVideo
import UIKit
import Vision

/// On-device object segmentation with Vision's foreground instance masks
/// (the same model behind "lift subject from background").
struct Segmentation {
    let observation: VNInstanceMaskObservation
    let handler: VNImageRequestHandler
    let image: CGImage
}

/// Where the object's mask reaches, in upright-image pixels (top-left origin).
struct MaskGeometry {
    var bounds: CGRect
    var leftmost: CGPoint
    var rightmost: CGPoint
    var topmost: CGPoint
    var bottommost: CGPoint

    func offsetBy(_ dx: CGFloat, _ dy: CGFloat) -> MaskGeometry {
        func o(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
        return MaskGeometry(bounds: bounds.offsetBy(dx: dx, dy: dy), leftmost: o(leftmost), rightmost: o(rightmost),
                            topmost: o(topmost), bottommost: o(bottommost))
    }
}

struct Cutout {
    /// RGBA PNG of just the selected object, cropped to its bounds.
    let png: Data
    let preview: UIImage
    /// The object's mask extent in the full upright frame.
    let geometry: MaskGeometry
    var bounds: CGRect { geometry.bounds }
}

enum SegmenterError: LocalizedError {
    case noObjects, emptyMask, render

    var errorDescription: String? {
        switch self {
        case .noObjects: return "Couldn't find a distinct object there. Tap right on the object, or move closer."
        case .emptyMask: return "Nothing was selected there. Tap directly on the object."
        case .render: return "Couldn't render the cut-out."
        }
    }
}

enum Segmenter {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Cut out the object under `point` (normalized 0…1, top-left origin, in the upright frame).
    ///
    /// Vision lifts "the subject" of whatever image it is given, so on a full frame a big surface (a desk) can win
    /// over a small object on it. We look at a crop around the tap first and only widen it when the object runs
    /// off the crop's edges.
    static func cutout(at point: CGPoint, in image: CGImage) throws -> Cutout {
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let tap = CGPoint(x: point.x * W, y: point.y * H)
        var lastError: Error = SegmenterError.noObjects

        for fraction in [0.35, 0.55, 0.8, 1.0] as [CGFloat] {
            let side = min(W, H) * fraction
            var rect = CGRect(x: tap.x - side / 2, y: tap.y - side / 2, width: side, height: side)
            if fraction >= 1.0 { rect = CGRect(x: 0, y: 0, width: W, height: H) }
            rect.origin.x = min(max(rect.origin.x, 0), W - rect.width)
            rect.origin.y = min(max(rect.origin.y, 0), H - rect.height)
            rect = rect.integral.intersection(CGRect(x: 0, y: 0, width: W, height: H))
            guard let crop = image.cropping(to: rect) else { continue }

            do {
                let seg = try segment(crop)
                let local = CGPoint(x: (tap.x - rect.minX) / rect.width, y: (tap.y - rect.minY) / rect.height)
                guard let instance = instance(at: local, in: seg) else { throw SegmenterError.emptyMask }
                let cut = try cutout(instance: instance, in: seg)
                let b = cut.geometry.bounds
                let margin: CGFloat = 3
                let touches = [b.minX <= margin, b.minY <= margin,
                               b.maxX >= rect.width - margin, b.maxY >= rect.height - margin].filter { $0 }.count
                let coverage = (b.width * b.height) / (rect.width * rect.height)
                let fits = touches == 0 || (touches == 1 && coverage < 0.5)
                if fits || fraction >= 1.0 {
                    return Cutout(png: cut.png, preview: cut.preview, geometry: cut.geometry.offsetBy(rect.minX, rect.minY))
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    static func segment(_ image: CGImage) throws -> Segmentation {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        try handler.perform([request])
        guard let obs = request.results?.first, !obs.allInstances.isEmpty else {
            throw SegmenterError.noObjects
        }
        return Segmentation(observation: obs, handler: handler, image: image)
    }

    /// Instance label under a normalized (0...1, top-left origin) point, searching a small
    /// neighbourhood so a tap just off the edge still counts.
    static func instance(at point: CGPoint, in seg: Segmentation) -> Int? {
        let mask = seg.observation.instanceMask
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let w = CVPixelBufferGetWidth(mask)
        let h = CVPixelBufferGetHeight(mask)
        let rowBytes = CVPixelBufferGetBytesPerRow(mask)
        let px = base.assumingMemoryBound(to: UInt8.self)

        let cx = min(max(Int(point.x * CGFloat(w)), 0), w - 1)
        let cy = min(max(Int(point.y * CGFloat(h)), 0), h - 1)
        let radius = max(2, w / 30)
        var best: (label: Int, dist: Int)?
        for dy in -radius...radius {
            for dx in -radius...radius {
                let x = cx + dx, y = cy + dy
                guard x >= 0, y >= 0, x < w, y < h else { continue }
                let label = Int(px[y * rowBytes + x])
                guard label != 0 else { continue }
                let d = dx * dx + dy * dy
                if best == nil || d < best!.dist { best = (label, d) }
            }
        }
        return best?.label
    }

    /// Full-resolution cut-out of one instance with a transparent background (geometry in this image's pixels).
    static func cutout(instance: Int, in seg: Segmentation) throws -> Cutout {
        let instances = IndexSet(integer: instance)
        let maskBuffer = try seg.observation.generateScaledMaskForImage(forInstances: instances, from: seg.handler)
        guard let geometry = geometry(ofMask: maskBuffer), geometry.bounds.width > 4, geometry.bounds.height > 4 else {
            throw SegmenterError.emptyMask
        }
        let bounds = geometry.bounds

        let masked = try seg.observation.generateMaskedImage(
            ofInstances: instances, from: seg.handler, croppedToInstancesExtent: false)
        let full = CIImage(cvPixelBuffer: masked)
        let imageHeight = full.extent.height
        let ciRect = CGRect(x: bounds.minX, y: imageHeight - bounds.maxY, width: bounds.width, height: bounds.height)
        let cropped = full.cropped(to: ciRect)

        guard let cg = ciContext.createCGImage(cropped, from: cropped.extent),
              let png = ciContext.pngRepresentation(of: cropped, format: .RGBA8,
                                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw SegmenterError.render }
        return Cutout(png: png, preview: UIImage(cgImage: cg), geometry: geometry)
    }

    /// Bounds and extreme points (top-left origin) of mask values above 0.5.
    static func geometry(ofMask buffer: CVPixelBuffer) -> MaskGeometry? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)

        var minX = w, minY = h, maxX = -1, maxY = -1
        var left = CGPoint.zero, right = CGPoint.zero, top = CGPoint.zero, bottom = CGPoint.zero
        for y in 0..<h {
            let row = base.advanced(by: y * rowBytes)
            for x in 0..<w {
                let on: Bool
                switch format {
                case kCVPixelFormatType_OneComponent32Float:
                    on = row.assumingMemoryBound(to: Float32.self)[x] > 0.5
                case kCVPixelFormatType_OneComponent16Half:
                    on = Float(row.assumingMemoryBound(to: Float16.self)[x]) > 0.5
                default:
                    on = row.assumingMemoryBound(to: UInt8.self)[x] > 127
                }
                guard on else { continue }
                if x < minX { minX = x; left = CGPoint(x: x, y: y) }
                if x > maxX { maxX = x; right = CGPoint(x: x, y: y) }
                if y < minY { minY = y; top = CGPoint(x: x, y: y) }
                if y >= maxY { maxY = y; bottom = CGPoint(x: x, y: y) }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return MaskGeometry(bounds: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1),
                            leftmost: left, rightmost: right, topmost: top, bottommost: bottom)
    }
}
