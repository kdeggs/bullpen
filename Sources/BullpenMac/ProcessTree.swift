import Foundation

/// A program and everything it started, also after the program itself has ended.
public struct ProcessTree: Sendable {
    private var known: Set<ProcessIdentity>

    public init(_ root: ProcessIdentity) { known = [root] }

    /// Who of them is running now. Look now and then, because a program that starts another one and ends in between two
    /// looks takes the trace with it.
    public mutating func alive() -> Set<ProcessIdentity> { alive(in: ProcessTable.family()) }

    mutating func alive(in table: ProcessTable?) -> Set<ProcessIdentity> {
        // Without an answer, everybody known counts as running.
        guard let table else { return known }
        let running = known.filter { table[$0] != nil }
        known = Set(running.flatMap { table.descendants(of: $0.pid) }.map(\.identity))
        return known
    }
}
