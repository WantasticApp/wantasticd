import Darwin
import Foundation
#if os(iOS)
import os
#endif

/// The extension's own memory, answered in Swift for the `host.memory` op
/// (apple/ios/APP_PLAN.md section 5.2): `phys_footprint` is the number iOS
/// compares with the packet tunnel's limit (about 50 MB), and on iOS
/// `available` is what `os_proc_available_memory()` says is left before it.
/// No JSON decoding: the request is recognised by its op string and the
/// reply is built by hand, so the probe allocates next to nothing.
public enum HostMemoryProbe {
    public static let op = "host.memory"

    /// Whether the request JSON asks for host.memory.
    public static func matches(_ json: String) -> Bool {
        guard json.contains(op) else { return false }
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["op"] as? String == op
    }

    /// The task's phys_footprint in bytes (0 if the kernel does not answer).
    public static func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    /// Bytes left before the system's limit for this process (iOS); 0 on macOS.
    public static func available() -> UInt64 {
        #if os(iOS)
        return UInt64(os_proc_available_memory())
        #else
        return 0
        #endif
    }

    /// `{"ok":true,"phys_footprint":N,"available":N}`.
    public static func reply(footprint: UInt64 = physFootprint(), available: UInt64 = available()) -> String {
        #"{"ok":true,"phys_footprint":\#(footprint),"available":\#(available)}"#
    }
}
