import CryptoKit
import Foundation

/// Downloads the Idol Turbo pack (mlx-serve format, 8-bit) onto the phone, once.
///
/// The pack is idol-mlx's: ddalcu/Idol-MLX-Serve-8bit (DINOv3 + FLUX.2 VAE + Idol's decoders) with its
/// denoiser replaced by Idol Turbo's merged one (cfahlgren1/Idol-Turbo-MLX-8bit, pinned + hash-checked).
/// BiRefNet (background removal, ~0.4 GB) is skipped: the app sends Vision cut-outs with real alpha,
/// and the engine only runs BiRefNet on images without one.
@MainActor
final class ModelStore: NSObject, ObservableObject {
    enum State: Equatable {
        case unknown, missing, downloading(file: String, fraction: Double), ready, failed(String)
    }

    nonisolated static let packName = "Idol-Turbo"
    static let baseRepo = "ddalcu/Idol-MLX-Serve-8bit"
    static let turboRepo = "cfahlgren1/Idol-Turbo-MLX-8bit"
    static let turboRevision = "9c9b050c6ae66b969ef50c82fa0432f9ecb11dbb"
    static let turboDenoiserSHA256 = "45d3ed9f4f8f6f66a3e8e913cd07b341582f5c5d21fccd52196e411be619d71a"
    static let skipFiles: Set<String> = ["birefnet.safetensors"]
    private static let readyMarker = ".idolar-ready"

    @Published private(set) var state: State = .unknown
    @Published private(set) var totalBytes: Int64 = 0

    var packDir: URL { Self.packDirURL }
    nonisolated static var packDirURL: URL { Engine.modelsDir.appendingPathComponent(packName, isDirectory: true) }

    func refresh() {
        let ready = FileManager.default.fileExists(atPath: packDir.appendingPathComponent(Self.readyMarker).path)
        if case .downloading = state { return }
        state = ready ? .ready : .missing
    }

    func delete() {
        try? FileManager.default.removeItem(at: packDir)
        state = .missing
    }

    private struct RemoteFile { let path: String; let size: Int64; let url: URL; let sha256: String? }

    func download() async {
        if case .downloading = state { return }
        do {
            state = .downloading(file: "file list", fraction: 0)
            var files = try await listFiles(repo: Self.baseRepo, revision: "main")
                .filter { !Self.skipFiles.contains($0.path) && $0.path != "denoiser.safetensors" }
            let turbo = try await listFiles(repo: Self.turboRepo, revision: Self.turboRevision)
            guard let den = turbo.first(where: { $0.path == "denoiser.safetensors" }) else {
                throw EngineError.failed("Idol Turbo's denoiser isn't in \(Self.turboRepo)")
            }
            files.append(RemoteFile(path: den.path, size: den.size, url: den.url, sha256: Self.turboDenoiserSHA256))
            totalBytes = files.reduce(0) { $0 + $1.size }

            var done: Int64 = 0
            for f in files {
                let dest = packDir.appendingPathComponent(f.path)
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? Int64, size == f.size {
                    done += f.size
                    continue
                }
                let base = done
                let tmp = try await fetch(f.url) { [weak self] written in
                    guard let self else { return }
                    Task { @MainActor in
                        self.state = .downloading(file: f.path, fraction: Double(base + written) / Double(max(self.totalBytes, 1)))
                    }
                }
                if let want = f.sha256 {
                    state = .downloading(file: "checking \(f.path)", fraction: Double(done) / Double(max(totalBytes, 1)))
                    let got = try await Task.detached { try Self.sha256(of: tmp) }.value
                    guard got == want else { throw EngineError.failed("\(f.path) failed its checksum") }
                }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                done += f.size
            }
            FileManager.default.createFile(atPath: packDir.appendingPathComponent(Self.readyMarker).path, contents: Data())
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func listFiles(repo: String, revision: String) async throws -> [RemoteFile] {
        let url = URL(string: "https://huggingface.co/api/models/\(repo)/tree/\(revision)?recursive=true")!
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw EngineError.failed("Couldn't list \(repo) on Hugging Face")
        }
        return items.compactMap { item in
            guard item["type"] as? String == "file", let path = item["path"] as? String else { return nil }
            if path.hasPrefix(".") || path.hasSuffix(".md") || path.hasSuffix(".png") || path.hasSuffix(".gif") || path.hasSuffix(".mp4") {
                return nil
            }
            let lfs = item["lfs"] as? [String: Any]
            let size = (lfs?["size"] as? NSNumber)?.int64Value ?? (item["size"] as? NSNumber)?.int64Value ?? 0
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            return RemoteFile(path: path, size: size,
                              url: URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(encoded)")!,
                              sha256: nil)
        }
    }

    // MARK: downloads with progress

    private var continuations: [Int: CheckedContinuation<URL, Error>] = [:]
    private var progressHandlers: [Int: (Int64) -> Void] = [:]
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 120
        c.timeoutIntervalForResource = 60 * 60 * 3
        c.waitsForConnectivity = true
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()

    private func fetch(_ url: URL, progress: @escaping (Int64) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            let task = session.downloadTask(with: url)
            continuations[task.taskIdentifier] = cont
            progressHandlers[task.taskIdentifier] = progress
            task.resume()
        }
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension ModelStore: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let id = downloadTask.taskIdentifier
        MainActor.assumeIsolated { progressHandlers[id]?(totalBytesWritten) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // The file at `location` is deleted when this returns: move it somewhere we own first.
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = downloadTask.taskIdentifier
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let moved = Result { try FileManager.default.moveItem(at: location, to: keep) }
        MainActor.assumeIsolated {
            guard let cont = continuations.removeValue(forKey: id) else { return }
            progressHandlers[id] = nil
            if status != 200 {
                cont.resume(throwing: EngineError.failed("download failed (HTTP \(status)): \(downloadTask.originalRequest?.url?.lastPathComponent ?? "")"))
            } else if case let .failure(err) = moved {
                cont.resume(throwing: err)
            } else {
                cont.resume(returning: keep)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let id = task.taskIdentifier
        MainActor.assumeIsolated {
            continuations.removeValue(forKey: id)?.resume(throwing: error)
            progressHandlers[id] = nil
        }
    }
}
