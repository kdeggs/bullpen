@preconcurrency import Darwin

/// How much memory programs can take before macOS has to compress or swap.
public struct FreeMemory: Hashable, Sendable {
    public var total: Int64
    public var free: Int64

    public init(total: Int64, free: Int64) {
        self.total = total
        self.free = free
    }

    /// The page counts the reading is made of, as `host_statistics64` gives them.
    struct Pages {
        /// Includes `speculative`.
        var free: UInt32
        /// Read from disk ahead of need. Counted in `fileBacked` too.
        var speculative: UInt32
        /// Copies of what is on disk, dropped when a program needs the room.
        var fileBacked: UInt32
        /// Memory its owner said macOS may throw away.
        var purgeable: UInt32
    }

    /// Unused pages, plus the file cache, plus what programs marked as disposable.
    ///
    /// Everything else is programs' own data, wired or already compressed, so taking more means compressing or
    /// swapping. This is the total minus "Memory Used" in Activity Monitor, minus the part the hardware reserves. It is
    /// an upper bound: macOS prefers to keep some file cache, and may compress idle programs before the cache is gone.
    init(total: Int64, pageSize: Int64, pages: Pages) {
        // Speculative pages are in both counts, so they come out of one.
        let unused = max(0, Int64(pages.free) - Int64(pages.speculative))
        let free = (unused + Int64(pages.fileBacked) + Int64(pages.purgeable)) * pageSize
        self.init(total: total, free: min(free, total))
    }

    /// Nil if macOS doesn't answer.
    public static func now() -> FreeMemory? {
        var total: UInt64 = 0
        var totalSize = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.memsize", &total, &totalSize, nil, 0) == 0 else { return nil }

        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }

        var statistics = vm_statistics64()
        let words = MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: words) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return FreeMemory(
            total: Int64(total), pageSize: Int64(pageSize),
            pages: Pages(
                free: statistics.free_count, speculative: statistics.speculative_count,
                fileBacked: statistics.external_page_count, purgeable: statistics.purgeable_count))
    }
}
