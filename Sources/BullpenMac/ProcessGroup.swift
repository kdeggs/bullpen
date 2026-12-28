import Darwin

/// A program and what it started, as long as they stay in the group it leads.
public enum ProcessGroup {
    /// Whether anything but the leader is still running in its group.
    public static func hasOthers(than leader: pid_t) -> Bool {
        var pids = [pid_t](repeating: 0, count: 64)
        while true {
            let size = Int32(pids.count * MemoryLayout<pid_t>.stride)
            let used = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(leader), &pids, size)
            guard used > 0 else { return false }
            // A full list may be cut off.
            guard used == size else {
                return pids.prefix(Int(used) / MemoryLayout<pid_t>.stride).contains { pid in
                    // One that has ended, and only waits for its parent to notice, has no identity any more.
                    pid > 0 && pid != leader && ProcessTable.identity(of: pid) != nil
                }
            }
            pids = [pid_t](repeating: 0, count: pids.count * 2)
        }
    }
}
