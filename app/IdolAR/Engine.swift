import Foundation

/// The Idol engine running inside the app: mlx-serve's iOS static library, booted on a background
/// thread and spoken to over loopback HTTP (the same API idol-mlx uses on a Mac).
final class Engine: @unchecked Sendable {
    static let shared = Engine()

    let port: UInt16 = 18_765
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private var thread: Thread?
    private let lock = NSLock()

    /// Where model packs live. mlx-serve discovers `<modelsDir>/<pack>/config.json` at boot (and on rescan).
    static var modelsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var d = dir
        try? d.setResourceValues(values)
        return dir
    }

    var version: String { String(cString: mlxserve_version()) }

    /// Boot the in-process server once. Returns when it answers (or throws after a timeout).
    func start() async throws {
        lock.lock()
        if thread == nil {
            let models = Self.modelsDir.path
            let port = self.port
            let t = Thread {
                models.withCString { m in
                    "127.0.0.1".withCString { h in
                        // ctx 0 = default, max 1 resident model (Idol only).
                        _ = mlxserve_start(m, h, port, 0, 1)
                    }
                }
            }
            t.name = "mlx-serve"
            t.stackSize = 16 << 20
            t.qualityOfService = .userInitiated
            t.start()
            thread = t
        }
        lock.unlock()

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if await ping() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw EngineError.didNotStart
    }

    func ping() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/models"))
        req.timeoutInterval = 2
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// Ask the server to pick up packs downloaded after it booted.
    func rescan() async {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/models/rescan"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = Data("{}".utf8)
        _ = try? await URLSession.shared.data(for: req)
    }

    private var loadedPack: String?

    /// Make sure the pack is registered and resident: the server may have booted before it was downloaded.
    func ensureLoaded(packDir: URL) async throws {
        if loadedPack == packDir.path { return }
        await rescan()
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/load-model"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.timeoutInterval = 600
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": packDir.path, "default": true])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw EngineError.refused("loading the model: HTTP \(code) \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")")
        }
        loadedPack = packDir.path
    }

    func modelIDs() async -> [String] {
        guard let (data, _) = try? await URLSession.shared.data(from: baseURL.appendingPathComponent("v1/models")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }
    }
}

enum EngineError: LocalizedError {
    case didNotStart, refused(String), failed(String), noResult, collapsed

    var errorDescription: String? {
        switch self {
        case .didNotStart: return "The on-device 3D engine didn't start."
        case let .refused(m): return "The 3D engine refused the request: \(m)"
        case let .failed(m): return "3D generation failed: \(m)"
        case .noResult: return "The 3D engine stopped before returning a model."
        case .collapsed: return "The model came out empty for this photo. Try again or retake it."
        }
    }
}
