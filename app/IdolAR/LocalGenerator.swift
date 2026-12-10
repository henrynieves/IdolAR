import Foundation

/// One image to a Gaussian splat with Idol Turbo, entirely on the phone.
struct GenerationSettings {
    var steps = 5
    var gaussians = 65_536      // 32,768…1,048,576, a multiple of 32. 64k keeps the phone's memory and time in check.
    var seed = 42
    var mode = "synthetic"      // the cut-out is already tight and clean
}

struct GenerationProgress {
    let stage: String
    let step: Int
    let total: Int

    var label: String {
        switch stage {
        case "idol-condition": return "reading the photo"
        case "idol-denoise": return "shaping \(step)/\(total)"
        case "idol-octree": return "placing anchors"
        case "idol-gaussians": return "growing splats"
        default: return stage.replacingOccurrences(of: "idol-", with: "")
        }
    }
}

enum LocalGenerator {
    static let retrySeedStep = 1000

    /// Runs Idol on the in-process engine; retries once with another seed if the output collapses.
    static func generate(png: Data, settings: GenerationSettings, retries: Int = 1,
                         progress: @escaping @Sendable (GenerationProgress) -> Void) async throws -> RawSplat {
        try await Engine.shared.start()
        let packDir = ModelStore.packDirURL
        try await Engine.shared.ensureLoaded(packDir: packDir)
        var lastError: Error = EngineError.noResult
        for attempt in 0...retries {
            var s = settings
            s.seed = settings.seed + attempt * retrySeedStep
            do {
                let glb = try await once(png: png, settings: s, progress: progress)
                let splat = try RawSplat(glb: glb)
                guard splat.opaqueFraction >= 0.01 else { throw EngineError.collapsed }
                return splat
            } catch let e as EngineError where e.isRetryable {
                lastError = e
            }
        }
        throw lastError
    }

    private static func once(png: Data, settings: GenerationSettings,
                             progress: @escaping @Sendable (GenerationProgress) -> Void) async throws -> Data {
        let body: [String: Any] = [
            "model": ModelStore.packName,
            "image": png.base64EncodedString(),
            "steps": settings.steps,
            "guidance_scale": 0.0,
            "num_gaussians": settings.gaussians,
            "seed": settings.seed,
            "mode": settings.mode,
            "geometry": "splat",
            "stream": true,
        ]
        var req = URLRequest(url: Engine.shared.baseURL.appendingPathComponent("v1/3d/generations"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 1800

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 1800
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let (bytes, resp) = try await session.bytes(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            var text = ""
            for try await line in bytes.lines { text += line }
            throw EngineError.refused("HTTP \(http.statusCode) \(text.prefix(300))")
        }
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = json.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "progress":
                progress(GenerationProgress(stage: event["stage"] as? String ?? "",
                                            step: event["step"] as? Int ?? 0,
                                            total: event["total"] as? Int ?? 0))
            case "complete":
                guard event["format"] as? String == "glb",
                      let b64 = event["data"] as? String, let glb = Data(base64Encoded: b64) else {
                    throw EngineError.failed("unexpected result format \(event["format"] ?? "?")")
                }
                return glb
            case "error":
                throw EngineError.failed((event["message"] as? String) ?? "\(event)")
            default:
                continue
            }
        }
        throw EngineError.noResult
    }
}

extension EngineError {
    var isRetryable: Bool {
        if case .collapsed = self { return true }
        if case .failed = self { return true }
        return false
    }
}
