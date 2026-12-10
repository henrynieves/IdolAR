import ARKit
import Combine
import CoreImage
import RealityKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case scanning      // live camera, waiting for Capture
        case selecting     // frozen frame, tap the object
        case confirming    // cut-out shown, Generate?
        case generating    // Idol running on the phone
        case placing       // splat ready, tap a surface
        case placed        // in the world; drag / rotate / pinch
    }

    @Published var phase: Phase = .scanning
    @Published var frozenImage: UIImage?
    @Published var cutoutPreview: UIImage?
    @Published var stage = ""
    @Published var elapsed: TimeInterval = 0
    @Published var errorMessage: String?
    @Published var measuredSize: ObjectSize?
    @Published var placedInfo: String?
    @Published var busy = false
    @Published var lastTiming: TimeInterval?
    @Published var preset: String {
        didSet { UserDefaults.standard.set(preset, forKey: "preset") }
    }
    @Published var gaussians: Int {
        didSet { UserDefaults.standard.set(gaussians, forKey: "gaussians") }
    }
    /// Orientation fix for the generator's axis convention; remembered across jobs.
    @Published var rotXDeg: Double {
        didSet { UserDefaults.standard.set(rotXDeg, forKey: "rotXDeg") }
    }

    let arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
    let models = ModelStore()

    private var captured: CapturedFrame?
    private var cutout: Cutout?
    private var rawSplat: RawSplat?
    private var usedSize: ObjectSize?
    private var pendingEntity: ModelEntity?
    private var placedAnchor: AnchorEntity?
    private var maxSplats = 150_000
    private var sinks: Set<AnyCancellable> = []
    private let ciContext = CIContext()
    private var arConfig: ARWorldTrackingConfiguration?

    init() {
        preset = UserDefaults.standard.string(forKey: "preset") ?? "default"
        let g = UserDefaults.standard.integer(forKey: "gaussians")
        gaussians = g == 0 ? 65_536 : g
        rotXDeg = UserDefaults.standard.double(forKey: "rotXDeg")
        models.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &sinks)
        models.refresh()
    }

    var settings: GenerationSettings {
        var s = GenerationSettings()
        s.steps = ["fast": 4, "default": 5, "high": 8][preset] ?? 5
        s.gaussians = gaussians
        return s
    }

    // MARK: AR session

    func startSession() {
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        config.environmentTexturing = .none   // splats ignore scene lighting; saves memory
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        arConfig = config
        arView.session.delegate = ARLogger.shared
        arView.session.run(config)
        // Boot the engine early so the first generation doesn't wait on it.
        Task { try? await Engine.shared.start() }
    }

    // MARK: Capture & segment

    func capture() {
        guard models.state == .ready else {
            errorMessage = "Download the 3D model first (Settings → Download Idol Turbo)."
            return
        }
        guard let frame = arView.session.currentFrame else {
            errorMessage = "Camera isn't ready yet."
            return
        }
        let ci = CIImage(cvPixelBuffer: frame.capturedImage).oriented(.right)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else {
            errorMessage = "Couldn't read the camera frame."
            return
        }
        captured = CapturedFrame(image: cg,
                                 cameraTransform: frame.camera.transform,
                                 intrinsics: frame.camera.intrinsics,
                                 sensorSize: frame.camera.imageResolution)
        frozenImage = UIImage(cgImage: cg)
        cutout = nil
        cutoutPreview = nil
        measuredSize = nil
        phase = .selecting
    }

    /// `point` is normalized (0...1) within the upright frozen image, top-left origin.
    func select(at point: CGPoint) {
        guard let frame = captured, !busy else { return }
        busy = true
        let image = frame.image
        Task.detached(priority: .userInitiated) {
            let result = Result { try Segmenter.cutout(at: point, in: image) }
            await MainActor.run {
                self.busy = false
                switch result {
                case let .success(cut):
                    self.cutout = cut
                    self.cutoutPreview = cut.preview
                    self.measuredSize = Measurement.measure(cut.geometry, frame: frame, session: self.arView.session)
                    if let m = self.measuredSize { print("[size] \(m.summary)") }
                    self.phase = .confirming
                case let .failure(err):
                    self.errorMessage = err.localizedDescription
                }
            }
        }
    }

    // MARK: Generate (on device)

    func generate() {
        guard let cutout else { return }
        phase = .generating
        stage = "starting the engine"
        elapsed = 0
        maxSplats = 150_000
        let started = Date()
        let ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.elapsed = Date().timeIntervalSince(started) }
        }
        let png = cutout.png
        let settings = self.settings
        // The VAE's full-resolution pass needs ~3.7 GB on top of the model, which only fits under iOS's
        // ~6.1 GB per-app limit with the camera off: pause AR (no reset, so anchors survive) while it runs.
        arView.session.pause()
        print("[ar] paused for generation")
        frozenImage = nil
        captured = nil
        let memLog = MemoryMonitor.start("generate")
        Task {
            defer {
                ticker.invalidate()
                memLog.invalidate()
                MemoryMonitor.log("generate end")
                self.resumeAR()
            }
            do {
                let raw = try await LocalGenerator.generate(png: png, settings: settings) { p in
                    Task { @MainActor in
                        self.stage = p.label
                        MemoryMonitor.log("stage \(p.stage) \(p.step)/\(p.total)")
                    }
                }
                lastTiming = Date().timeIntervalSince(started)
                rawSplat = raw
                usedSize = measuredSize
                try buildEntity()
                phase = .placing
            } catch {
                errorMessage = error.localizedDescription
                phase = .confirming
            }
        }
    }

    /// Restart the camera after generation, and make sure frames are actually flowing again.
    private func resumeAR() {
        guard let config = arConfig else { return }
        arView.session.run(config)
        print("[ar] resumed")
        let before = arView.session.currentFrame?.timestamp ?? 0
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            let now = self.arView.session.currentFrame?.timestamp ?? 0
            print("[ar] frame timestamps \(before) -> \(now)")
            if now <= before {
                // Frames didn't restart: run again, resetting tracking as a last resort.
                print("[ar] no new frames; restarting the session")
                self.arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
            }
        }
    }

    private func buildEntity() throws {
        guard let raw = rawSplat else { return }
        while true {
            let prepared = SplatPrep.prepare(raw, rotXDeg: rotXDeg, size: usedSize, maxSplats: maxSplats)
            do {
                let component = try SplatLoader.component(for: prepared)
                let entity = makeEntity(component, extent: prepared.extent)
                placedInfo = "\(prepared.count / 1000)k splats · \(prepared.sizeNote)"
                replaceSplat(with: entity)
                return
            } catch {
                // RealityKit's splat budget exceeded: keep the most opaque half.
                guard maxSplats > 20_000 else { throw error }
                maxSplats /= 2
            }
        }
    }

    private func makeEntity(_ component: GaussianSplatComponent, extent: SIMD3<Float>) -> ModelEntity {
        let entity = ModelEntity()
        entity.name = "splat"
        entity.components.set(component)
        let size = simd_max(extent, SIMD3(repeating: 0.02))
        let shape = ShapeResource.generateBox(size: size).offsetBy(translation: [0, size.y / 2, 0])
        entity.components.set(CollisionComponent(shapes: [shape]))
        entity.components.set(GroundingShadowComponent(castsShadow: true))
        return entity
    }

    private func replaceSplat(with entity: ModelEntity) {
        if let anchor = placedAnchor, let old = pendingEntity {
            entity.transform = old.transform
            old.removeFromParent()
            anchor.addChild(entity)
            arView.installGestures([.translation, .rotation, .scale], for: entity)
        }
        pendingEntity = entity
    }

    // MARK: Place

    func handleTap(_ point: CGPoint) {
        guard phase == .placing, let entity = pendingEntity else { return }
        guard let hit = arView.raycast(from: point, allowing: .estimatedPlane, alignment: .horizontal).first else {
            errorMessage = "No surface there yet. Move the phone slowly so ARKit can find the floor or table."
            return
        }
        let p = hit.worldTransform.columns.3
        let anchor = AnchorEntity(world: SIMD3<Float>(p.x, p.y, p.z))
        if let cam = arView.session.currentFrame?.camera.transform.columns.3 {
            let dx = cam.x - p.x, dz = cam.z - p.z
            entity.orientation = simd_quatf(angle: atan2(dx, dz), axis: [0, 1, 0])
        }
        anchor.addChild(entity)
        arView.scene.addAnchor(anchor)
        arView.installGestures([.translation, .rotation, .scale], for: entity)
        placedAnchor = anchor
        phase = .placed
    }

    /// Rotate the output 90° about X (fixes up-axis conventions); remembered for next time.
    func flipUpAxis() {
        rotXDeg = (rotXDeg + 90).truncatingRemainder(dividingBy: 360)
        do { try buildEntity() } catch { errorMessage = error.localizedDescription }
    }

    func resetScale() {
        pendingEntity?.scale = [1, 1, 1]
    }

    func reset() {
        placedAnchor.map { arView.scene.removeAnchor($0) }
        newCapture()
    }

    /// Keep what's placed, start another capture.
    func newCapture() {
        placedAnchor = nil
        pendingEntity = nil
        captured = nil
        cutout = nil
        cutoutPreview = nil
        frozenImage = nil
        measuredSize = nil
        rawSplat = nil
        placedInfo = nil
        phase = .scanning
    }

    var sizeSummary: String? {
        measuredSize.map(\.summary)
    }
}
