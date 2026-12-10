import ARKit

/// Logs AR session state changes to the device console (helps debug the camera not resuming).
final class ARLogger: NSObject, ARSessionDelegate {
    static let shared = ARLogger()

    func session(_ session: ARSession, didFailWithError error: Error) {
        print("[ar] session failed: \(error.localizedDescription)")
    }
    func sessionWasInterrupted(_ session: ARSession) { print("[ar] interrupted") }
    func sessionInterruptionEnded(_ session: ARSession) { print("[ar] interruption ended") }
    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        print("[ar] tracking: \(camera.trackingState)")
    }
}
