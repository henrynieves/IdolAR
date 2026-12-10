import ARKit
import CoreGraphics
import simd

/// Everything we need from the moment of capture to measure the object later.
struct CapturedFrame {
    /// Upright (portrait) image.
    let image: CGImage
    /// Camera pose in world space at capture (ARKit landscape-right sensor convention).
    let cameraTransform: simd_float4x4
    /// Intrinsics for the sensor image (landscape).
    let intrinsics: simd_float3x3
    /// Sensor image size (landscape), e.g. 1920 x 1440.
    let sensorSize: CGSize
}

/// Two readings of the object's real size from one photo. Which one is right depends on whether the object
/// stands up (use `height`) or lies flat (use `footprint`); the generated 3D model's own proportions decide.
struct ObjectSize: Equatable {
    /// Height above the supporting surface, if it stood upright (vertical plane through the contact point).
    var height: Float?
    /// Longest distance across its outline laid onto the supporting surface, if it lies flat.
    var footprint: Float?

    var summary: String {
        var parts: [String] = []
        if let height { parts.append(String(format: "%.0f cm tall if upright", height * 100)) }
        if let footprint { parts.append(String(format: "%.0f cm long if lying flat", footprint * 100)) }
        return parts.isEmpty ? "" : "AR: " + parts.joined(separator: " · ")
    }
}

enum Measurement {
    /// The upright image is the sensor image rotated 90° clockwise (`.right`).
    static func sensorPixel(fromUpright p: CGPoint, sensorSize: CGSize) -> CGPoint {
        CGPoint(x: p.y, y: sensorSize.height - 1 - p.x)
    }

    /// World-space ray through an upright-image pixel at the capture pose.
    static func ray(throughUpright p: CGPoint, frame: CapturedFrame) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        let s = sensorPixel(fromUpright: p, sensorSize: frame.sensorSize)
        let K = frame.intrinsics
        let fx = K.columns.0.x, fy = K.columns.1.y
        let cx = K.columns.2.x, cy = K.columns.2.y
        // Camera space: +x right, +y up, looking down -z; image v grows downward.
        let dCam = SIMD3<Float>((Float(s.x) - cx) / fx, -(Float(s.y) - cy) / fy, -1)
        let T = frame.cameraTransform
        let R = simd_float3x3(SIMD3(T.columns.0.x, T.columns.0.y, T.columns.0.z),
                              SIMD3(T.columns.1.x, T.columns.1.y, T.columns.1.z),
                              SIMD3(T.columns.2.x, T.columns.2.y, T.columns.2.z))
        let origin = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        return (origin, simd_normalize(R * dCam))
    }

    /// The supporting surface under the object: raycast the mask's lowest point onto a horizontal plane.
    static func contactPoint(_ g: MaskGeometry, frame: CapturedFrame, session: ARSession) -> SIMD3<Float>? {
        // A little inside the outline, so the ray lands on the surface the object touches.
        let p = CGPoint(x: g.bottommost.x, y: g.bottommost.y - 2)
        let r = ray(throughUpright: p, frame: frame)
        for target in [ARRaycastQuery.Target.existingPlaneGeometry, .existingPlaneInfinite, .estimatedPlane] {
            let q = ARRaycastQuery(origin: r.origin, direction: r.direction, allowing: target, alignment: .horizontal)
            if let hit = session.raycast(q).first {
                let c = hit.worldTransform.columns.3
                return SIMD3(c.x, c.y, c.z)
            }
        }
        return nil
    }

    static func measure(_ g: MaskGeometry, frame: CapturedFrame, session: ARSession) -> ObjectSize? {
        guard let P = contactPoint(g, frame: frame, session: session) else { return nil }
        var size = ObjectSize()

        // Lying flat: lay the outline's extreme points onto the surface plane y = P.y.
        func onSurface(_ p: CGPoint) -> SIMD3<Float>? {
            let r = ray(throughUpright: p, frame: frame)
            guard r.direction.y < -1e-3 else { return nil }
            let t = (P.y - r.origin.y) / r.direction.y
            return t > 0 ? r.origin + t * r.direction : nil
        }
        let flat = [g.leftmost, g.rightmost, g.topmost, g.bottommost].compactMap(onSurface)
        if flat.count >= 3 {
            var best: Float = 0
            for i in flat.indices { for j in flat.indices where j > i {
                var d = flat[i] - flat[j]
                d.y = 0
                best = max(best, simd_length(d))
            } }
            if best > 0.005, best < 3 { size.footprint = best }
        }

        // Standing: the top of the outline on a vertical plane through the contact point, facing the camera.
        let top = ray(throughUpright: g.topmost, frame: frame)
        var toCam = top.origin - P
        toCam.y = 0
        if simd_length(toCam) > 0.05 {
            let n = simd_normalize(toCam)
            let denom = simd_dot(top.direction, n)
            if abs(denom) > 1e-4 {
                let s = simd_dot(P - top.origin, n) / denom
                if s > 0 {
                    let h = (top.origin + s * top.direction).y - P.y
                    if h > 0.005, h < 3 { size.height = h }
                }
            }
        }
        return (size.height == nil && size.footprint == nil) ? nil : size
    }
}
