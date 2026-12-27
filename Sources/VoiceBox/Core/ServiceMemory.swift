import Darwin
import Foundation

/// Memory used by the local LLM service process, read on demand (no polling).
enum ServiceMemory {
    /// Physical footprint (what Activity Monitor calls "Memory", including GPU allocations on
    /// unified memory) of the running service, or nil when it isn't running or can't be read.
    static func footprint() -> Int64? {
        guard let pid = ServiceRuntime.read()?.pid, pid > 0 else { return nil }
        return footprint(pid: pid)
    }

    static func footprint(pid: pid_t) -> Int64? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0, info.ri_phys_footprint > 0 else { return nil }
        return Int64(clamping: info.ri_phys_footprint)
    }
}
