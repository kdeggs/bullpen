import Darwin

/// How much memory programs can take before macOS has to compress or swap.
public struct FreeMemory: Hashable, Sendable {
    public var total: Int64
    public var free: Int64

    public init(total: Int64, free: Int64) {
        self.total = total
        self.free = free
    }
}
