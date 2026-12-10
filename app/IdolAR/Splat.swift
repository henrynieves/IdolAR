import Foundation
import simd

/// Idol's output as the engine returns it: a KHR_gaussian_splatting GLB (glTF y-up, metres-agnostic),
/// with linear scales and opacities and quaternions in glTF order (x, y, z, w).
struct RawSplat {
    var positions: [SIMD3<Float>]
    var rotations: [SIMD4<Float>]   // stored w, x, y, z
    var scales: [SIMD3<Float>]      // linear
    var opacities: [Float]          // linear 0…1
    var sh0: [SIMD3<Float>]

    var count: Int { positions.count }
    var opaqueFraction: Float {
        guard count > 0 else { return 0 }
        return Float(opacities.reduce(0) { $0 + ($1 >= 0.5 ? 1 : 0) }) / Float(count)
    }

    enum GLBError: LocalizedError {
        case notGLB, notSplat(String), nonFinite
        var errorDescription: String? {
            switch self {
            case .notGLB: return "The engine returned something that isn't a GLB."
            case let .notSplat(m): return "The GLB isn't a Gaussian splat (\(m))."
            case .nonFinite: return "The model diverged for this photo (NaN values)."
            }
        }
    }

    init(glb: Data) throws {
        let bytes = [UInt8](glb)
        func u32(_ o: Int) -> Int {
            Int(UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24)
        }
        guard bytes.count >= 20, bytes[0] == 0x67, bytes[1] == 0x6C, bytes[2] == 0x54, bytes[3] == 0x46 else { throw GLBError.notGLB }
        var offset = 12
        var json: [String: Any]?
        var bin: ArraySlice<UInt8>?
        while offset + 8 <= bytes.count {
            let length = u32(offset), type = u32(offset + 4)
            let start = offset + 8
            guard start + length <= bytes.count else { break }
            if type == 0x4E4F534A {
                json = try JSONSerialization.jsonObject(with: Data(bytes[start..<start + length])) as? [String: Any]
            } else if type == 0x004E4942 {
                bin = bytes[start..<start + length]
            }
            offset = start + length
        }
        guard let doc = json, let bin else { throw GLBError.notGLB }
        guard let meshes = doc["meshes"] as? [[String: Any]],
              let prims = meshes.first?["primitives"] as? [[String: Any]],
              let attrs = prims.first?["attributes"] as? [String: Int],
              let accessors = doc["accessors"] as? [[String: Any]],
              let views = doc["bufferViews"] as? [[String: Any]] else { throw GLBError.notSplat("no primitive") }

        func floats(_ name: String, components: Int) throws -> [Float] {
            guard let idx = attrs[name], idx < accessors.count else { throw GLBError.notSplat("missing \(name)") }
            let acc = accessors[idx]
            guard (acc["componentType"] as? Int) == 5126, let count = acc["count"] as? Int,
                  let viewIdx = acc["bufferView"] as? Int, viewIdx < views.count else { throw GLBError.notSplat("bad accessor \(name)") }
            let view = views[viewIdx]
            let base = bin.startIndex + (view["byteOffset"] as? Int ?? 0) + (acc["byteOffset"] as? Int ?? 0)
            let stride = (view["byteStride"] as? Int) ?? components * 4
            var out = [Float](repeating: 0, count: count * components)
            guard base + (count - 1) * stride + components * 4 <= bin.endIndex else { throw GLBError.notSplat("\(name) overruns the buffer") }
            bytes.withUnsafeBytes { raw in
                for i in 0..<count {
                    for c in 0..<components {
                        out[i * components + c] = raw.loadUnaligned(fromByteOffset: base + i * stride + c * 4, as: Float.self)
                    }
                }
            }
            return out
        }

        let p = try floats("POSITION", components: 3)
        let r = try floats("KHR_gaussian_splatting:ROTATION", components: 4)
        let s = try floats("KHR_gaussian_splatting:SCALE", components: 3)
        let o = try floats("KHR_gaussian_splatting:OPACITY", components: 1)
        let c = try floats("KHR_gaussian_splatting:SH_DEGREE_0_COEF_0", components: 3)
        let n = p.count / 3
        guard r.count == n * 4, s.count == n * 3, o.count == n, c.count == n * 3 else { throw GLBError.notSplat("attribute counts differ") }
        for v in p where !v.isFinite { throw GLBError.nonFinite }
        for v in s where !v.isFinite { throw GLBError.nonFinite }

        positions = (0..<n).map { SIMD3(p[3 * $0], p[3 * $0 + 1], p[3 * $0 + 2]) }
        // glTF (x, y, z, w) -> RealityKit (w, x, y, z), normalized.
        rotations = (0..<n).map {
            var q = SIMD4(r[4 * $0 + 3], r[4 * $0], r[4 * $0 + 1], r[4 * $0 + 2])
            let len = simd_length(q)
            q = len > 0 && len.isFinite ? q / len : SIMD4(1, 0, 0, 0)
            return q
        }
        scales = (0..<n).map { SIMD3(max(s[3 * $0], 1e-7), max(s[3 * $0 + 1], 1e-7), max(s[3 * $0 + 2], 1e-7)) }
        opacities = o.map { $0.isFinite ? min(max($0, 0), 1) : 0 }
        sh0 = (0..<n).map { i in
            let v = SIMD3(c[3 * i], c[3 * i + 1], c[3 * i + 2])
            return SIMD3(v.x.isFinite ? v.x : 0, v.y.isFinite ? v.y : 0, v.z.isFinite ? v.z : 0)
        }
    }
}

/// A splat cleaned, oriented, grounded and scaled to metres, packed for GaussianSplatComponent
/// (16 floats per splat: position 3, linear scale 3, rotation wxyz 4, linear opacity 1, SH DC 3, pad 2).
struct PreparedSplat {
    let data: Data
    let count: Int
    let extent: SIMD3<Float>
    /// How the real-world scale was chosen, for the UI.
    let sizeNote: String
    static let floatsPerSplat = 16

    var height: Float { extent.y }
}

enum SplatPrep {
    /// Mirrors the Mac server's prepare_splat: drop faint splats and floaters, orient (rotation about X),
    /// put the bottom on y = 0 centred in X/Z, and scale so the object is `heightM` tall.
    static func prepare(_ raw: RawSplat, rotXDeg: Double, size: ObjectSize?, maxSplats: Int,
                        minOpacity: Float = 0.03) -> PreparedSplat {
        var pos = raw.positions
        var rot = raw.rotations

        if rotXDeg.truncatingRemainder(dividingBy: 360) != 0 {
            let t = Float(rotXDeg * .pi / 180)
            let q = simd_quatf(angle: t, axis: [1, 0, 0])
            pos = pos.map { q.act($0) }
            let qv = SIMD4<Float>(q.real, q.imag.x, q.imag.y, q.imag.z)
            rot = rot.map { mulWXYZ(qv, $0) }
        }

        let alpha = raw.opacities
        var keep = alpha.map { $0 >= minOpacity }
        if keep.filter({ $0 }).count < 100 { keep = Array(repeating: true, count: raw.count) }

        let kept = pos.indices.filter { keep[$0] }.map { pos[$0] }
        let lo = percentile(kept, 0.005), hi = percentile(kept, 0.995)
        let pad = (hi - lo) * 0.15
        for i in pos.indices where keep[i] {
            let p = pos[i]
            if any(p .< lo - pad) || any(p .> hi + pad) { keep[i] = false }
        }

        var idx = pos.indices.filter { keep[$0] }
        if idx.count > maxSplats {
            idx = Array(idx.sorted { alpha[$0] > alpha[$1] }.prefix(maxSplats)).sorted()
        }

        let solid = idx.filter { alpha[$0] > 0.3 }.map { pos[$0] }
        let ref = solid.count > 50 ? solid : idx.map { pos[$0] }
        let rlo = percentile(ref, 0.01), rhi = percentile(ref, 0.99)
        let extent = rhi - rlo
        let center = (rlo + rhi) / 2
        let shift = SIMD3<Float>(center.x, rlo.y, center.z)

        // Is the generated object standing up or lying flat? Compare its height with its longest
        // horizontal span (principal axis in X/Z), then scale by the matching AR measurement.
        let span = horizontalSpan(ref)
        let flat = extent.y < 0.4 * span
        var k: Float
        var note: String
        switch (flat, size?.footprint, size?.height) {
        case (true, let f?, _):
            k = f / max(span, 1e-6); note = String(format: "lying flat, %.0f cm long (AR)", f * 100)
        case (false, _, let h?):
            k = h / max(extent.y, 1e-6); note = String(format: "%.0f cm tall (AR)", h * 100)
        case (true, nil, let h?):
            k = h / max(span, 1e-6); note = String(format: "~%.0f cm (AR, rough)", h * 100)
        case (false, let f?, nil):
            k = f / max(extent.y, 1e-6); note = String(format: "~%.0f cm (AR, rough)", f * 100)
        default:
            k = 0.3 / max(extent.max(), 1e-6); note = "size unknown: shown at 30 cm, pinch to resize"
        }
        if !k.isFinite || k <= 0 { k = 0.3 / max(extent.max(), 1e-6); note = "size unknown: shown at 30 cm" }

        let fps = PreparedSplat.floatsPerSplat
        var out = [Float](repeating: 0, count: idx.count * fps)
        for (j, i) in idx.enumerated() {
            let p = (pos[i] - shift) * k
            let s = raw.scales[i] * k
            let q = rot[i]
            let c = raw.sh0[i]
            let b = j * fps
            out[b] = p.x; out[b + 1] = p.y; out[b + 2] = p.z
            out[b + 3] = s.x; out[b + 4] = s.y; out[b + 5] = s.z
            out[b + 6] = q.x; out[b + 7] = q.y; out[b + 8] = q.z; out[b + 9] = q.w
            out[b + 10] = alpha[i]
            out[b + 11] = c.x; out[b + 12] = c.y; out[b + 13] = c.z
        }
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        return PreparedSplat(data: data, count: idx.count, extent: extent * k, sizeNote: note)
    }

    /// Length of the point cloud along its principal horizontal axis (1st–99th percentile), in model units.
    static func horizontalSpan(_ pts: [SIMD3<Float>]) -> Float {
        guard pts.count > 2 else { return 0 }
        let n = Float(pts.count)
        let mx = pts.reduce(0) { $0 + $1.x } / n, mz = pts.reduce(0) { $0 + $1.z } / n
        var sxx: Float = 0, szz: Float = 0, sxz: Float = 0
        for p in pts { let dx = p.x - mx, dz = p.z - mz; sxx += dx * dx; szz += dz * dz; sxz += dx * dz }
        let angle = 0.5 * atan2(2 * sxz, sxx - szz)
        let ax = cos(angle), az = sin(angle)
        let proj = pts.map { ($0.x - mx) * ax + ($0.z - mz) * az }.sorted()
        let lo = proj[Int(Float(proj.count - 1) * 0.01)], hi = proj[Int(Float(proj.count - 1) * 0.99)]
        return hi - lo
    }

    /// Hamilton product, both w, x, y, z.
    static func mulWXYZ(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> {
        SIMD4(a.x * b.x - a.y * b.y - a.z * b.z - a.w * b.w,
              a.x * b.y + a.y * b.x + a.z * b.w - a.w * b.z,
              a.x * b.z - a.y * b.w + a.z * b.x + a.w * b.y,
              a.x * b.w + a.y * b.z - a.z * b.y + a.w * b.x)
    }

    static func percentile(_ v: [SIMD3<Float>], _ q: Double) -> SIMD3<Float> {
        guard !v.isEmpty else { return .zero }
        func pick(_ comp: [Float]) -> Float {
            let sorted = comp.sorted()
            let pos = q * Double(sorted.count - 1)
            let i = Int(pos.rounded(.down)), f = Float(pos - Double(i))
            return i + 1 < sorted.count ? sorted[i] * (1 - f) + sorted[i + 1] * f : sorted[i]
        }
        return SIMD3(pick(v.map(\.x)), pick(v.map(\.y)), pick(v.map(\.z)))
    }
}
