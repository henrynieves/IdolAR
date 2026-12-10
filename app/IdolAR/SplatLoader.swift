import Foundation
import RealityKit

/// Wraps a PreparedSplat in a RealityKit GaussianSplatComponent (iOS 27+).
/// Values are already linear (metres, 0…1 opacity), so both activations are identity.
@MainActor
enum SplatLoader {
    static func component(for splat: PreparedSplat) throws -> GaussianSplatComponent {
        let stride = PreparedSplat.floatsPerSplat * MemoryLayout<Float>.size
        let capacity = (splat.data.count + 15) & ~15
        var buffer = try LowLevelBuffer(descriptor: .init(capacity: capacity, sizeMultiple: 16))
        buffer.withUnsafeMutableBytes { dst in
            splat.data.withUnsafeBytes { src in
                dst.copyMemory(from: src)
            }
        }

        let f = MemoryLayout<Float>.size
        let position = GaussianSplatResource.BufferDescriptor(buffer: buffer, format: .float3, stride: stride, offset: 0)
        let scale = GaussianSplatResource.BufferDescriptor(buffer: buffer, format: .float3, stride: stride, offset: f * 3)
        let rotation = GaussianSplatResource.BufferDescriptor(buffer: buffer, format: .float4, stride: stride, offset: f * 6)
        let opacity = GaussianSplatResource.BufferDescriptor(buffer: buffer, format: .float, stride: stride, offset: f * 10)
        let sh = GaussianSplatResource.BufferDescriptor(buffer: buffer, format: .float3, stride: stride, offset: f * 11)

        let resource = try GaussianSplatResource.BufferResource(
            count: splat.count,
            position: position,
            scale: scale,
            rotation: rotation,
            opacity: opacity,
            sphericalHarmonics: (sh, .zero)
        )
        let splatResource = GaussianSplatResource(resource)
        splatResource.scaleActivation = .identity
        splatResource.opacityActivation = .identity
        return GaussianSplatComponent(splatResource)
    }
}
