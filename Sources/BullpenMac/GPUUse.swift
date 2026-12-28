import Darwin
import IOKit

/// How long each process has used the GPU so far. Two of these give the share of the time between them.
///
/// The Apple GPU driver counts the time for every command queue a program has open, in nanoseconds. When a program
/// closes a queue its time disappears, so a process can look as if it had used less than before. Its share is then
/// unknown until the next pair of readings.
public struct GPUUse: Sendable {
    /// One connection between a program and the driver. Its number is never used again, unlike a process number.
    struct Client: Hashable, Sendable {
        var id: UInt64
        var pid: Int32
        /// Nanoseconds for each open queue.
        var queues: [Int64]
    }

    /// Time the Mac has been awake. It stands still during sleep, as the GPU does.
    let uptime: Duration
    let clients: [Client]

    /// Percent of the time since `earlier` that the GPU worked for each process, by process number.
    ///
    /// Processes without an entry don't use the GPU, or can't be measured for this stretch. Work is counted when it
    /// finishes, so a short stretch can come out a few percent too low or above 100. Ten seconds evens that out.
    public func percentages(since earlier: GPUUse) -> [Int32: Double] {
        let elapsed = (uptime - earlier.uptime) / .nanoseconds(1)
        guard elapsed > 0 else { return [:] }
        let before = Dictionary(earlier.clients.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let now = Set(clients.map(\.id))

        var used: [Int32: Int64] = [:]
        // A closed connection takes its time with it.
        var unknown = Set(
            earlier.clients.filter { !now.contains($0.id) && $0.queues.contains { $0 > 0 } }.map(\.pid))
        for client in clients {
            let old = before[client.id]?.queues ?? []
            if client.queues.count < old.count || zip(client.queues, old).contains(where: { $0 < $1 }) {
                unknown.insert(client.pid)
            }
            used[client.pid, default: 0] += client.queues.reduce(0, +) - old.reduce(0, +)
        }
        return used.filter { !unknown.contains($0.key) }.mapValues { Double($0) / elapsed * 100 }
    }

    /// Processes that used at least `percent` of the GPU between every two readings, for at least `duration`.
    ///
    /// Give the readings oldest first. Empty until they cover the duration.
    public static func heavy(
        in readings: [GPUUse], percent: Double = 50, for duration: Duration = .seconds(60)
    ) -> Set<Int32> {
        guard let last = readings.last,
            let start = readings.lastIndex(where: { last.uptime - $0.uptime >= duration })
        else { return [] }
        let window = readings[start...]
        let shares = zip(window, window.dropFirst()).map { $1.percentages(since: $0) }
        guard let first = shares.first else { return [] }
        return Set(first.keys.filter { pid in shares.allSatisfy { ($0[pid] ?? 0) >= percent } })
    }
}

// MARK: - Reading

extension GPUUse {
    /// Nil if this Mac's GPU driver doesn't keep the time.
    public static func now() -> GPUUse? {
        var clients: [Client] = []
        let uptime = Duration.nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
        var accelerators: io_iterator_t = 0
        let matching = IOServiceMatching("IOAccelerator")
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &accelerators) == KERN_SUCCESS else {
            return nil
        }
        forEach(accelerators) { accelerator in
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS
            else { return }
            forEach(children) { child in
                var id: UInt64 = 0
                guard let usage = property("AppUsage", of: child) as? [[String: Any]],
                    let pid = pid(fromCreator: property("IOUserClientCreator", of: child) as? String),
                    IORegistryEntryGetRegistryEntryID(child, &id) == KERN_SUCCESS
                else { return }
                let queues = usage.compactMap { $0["accumulatedGPUTime"] as? Int64 }
                guard queues.count == usage.count else { return }
                clients.append(Client(id: id, pid: pid, queues: queues))
            }
        }
        // The window server always uses the GPU, so no clients means the driver doesn't say.
        return clients.isEmpty ? nil : GPUUse(uptime: uptime, clients: clients)
    }

    /// The driver names the owner as "pid 123, name".
    static func pid(fromCreator creator: String?) -> Int32? {
        guard let creator, creator.hasPrefix("pid ") else { return nil }
        return Int32(creator.dropFirst(4).prefix { $0 != "," })
    }

    private static func forEach(_ iterator: io_iterator_t, _ body: (io_object_t) -> Void) {
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            body(entry)
            IOObjectRelease(entry)
        }
    }

    private static func property(_ name: String, of entry: io_object_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
