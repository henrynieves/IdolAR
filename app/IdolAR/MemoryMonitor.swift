import Darwin
import Foundation
import os

/// Logs the app's memory footprint and headroom (to the device console) while the engine works.
enum MemoryMonitor {
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    static func availableMB() -> Int { Int(os_proc_available_memory() / 1_048_576) }

    static func log(_ tag: String) {
        print("[mem] \(tag): footprint \(footprintMB()) MB, headroom \(availableMB()) MB")
    }

    /// Logs every `interval` seconds until the returned timer is invalidated.
    static func start(_ tag: String, interval: TimeInterval = 0.5) -> Timer {
        log("\(tag) start")
        return Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in log(tag) }
    }
}
