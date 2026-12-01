#if DEBUG
import Darwin

/// The app's memory as iOS judges it, for the debug-only test engine's measurements.
///
/// Human: `phys_footprint` is the number jetsam kills an app on, so it is what the owner needs to
/// see beside a test transcript. Shared by the test coordinator and the temporary load test.
/// Agent: READS task_info(TASK_VM_INFO) of this process only; WRITES nothing; RETURNS 0 on failure.
nonisolated enum ProcessMemory {
    /// The process's current `phys_footprint` in bytes, or 0 when the kernel call fails.
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
#endif
