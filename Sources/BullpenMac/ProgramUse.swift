import Foundation

/// How much of the Mac each program uses. Everything that belongs to an app or to a job counts as one program.
public struct ProgramUse: Hashable, Sendable {
    public var name: String
    /// The app it belongs to.
    public var app: String?
    /// Whose program it is, as `list` was told.
    public var owner: Int?
    public var processes = 0
    /// Percent of one core. Nil without an earlier reading.
    public var cpuPercent: Double?
    public var memory: Int64 = 0

    /// Everything a person would find again in Activity Monitor, the ones that use the most first.
    ///
    /// - Parameters:
    ///   - before: An earlier reading and how many seconds ago it was, to tell how busy each program is now.
    ///   - owned: Programs that belong together with all they started, under a name of their own.
    public static func list(
        in now: ProcessTable, before: (table: ProcessTable, seconds: Double)?,
        owned: [(program: ProcessIdentity, name: String, owner: Int)] = []
    ) -> [ProgramUse] {
        var owners: [Int32: (name: String, owner: Int)] = [:]
        for one in owned where now.isRunning(one.program) {
            for member in now.members(of: one.program.pid) { owners[member.pid] = (one.name, one.owner) }
        }
        var found: [String: ProgramUse] = [:]
        for process in now.processes {
            let owner = owners[process.pid]
            let app = app(of: process.executable)
            guard let name = owner?.name ?? app?.name ?? process.executable.map(lastPart) else { continue }
            let key = owner.map { "job \($0.owner)" } ?? app?.path ?? name
            var one = found[key] ?? ProgramUse(name: name, owner: owner?.owner)
            // The icon of a job is the one of the program it runs, and not of a helper.
            one.app = one.app ?? app?.path
            one.processes += 1
            one.memory += process.footprint ?? 0
            if let before, before.seconds > 0, let used = process.cpuTime {
                // One that is new has used all of its time since then.
                let earlier = before.table[process.identity]?.cpuTime ?? 0
                one.cpuPercent =
                    (one.cpuPercent ?? 0) + Double(max(0, used - earlier)) / before.seconds / 1e7
            }
            found[key] = one
        }
        return found.values.sorted { ($0.weight, $1.name) > ($1.weight, $0.name) }
    }

    /// A busy core counts as much as 4 GB of memory, so that both kinds of heavy programs come first.
    private var weight: Double { (cpuPercent ?? 0) / 100 + Double(memory) / Double(4 << 30) }

    /// The outermost app a program is in, because apps bring helpers that are apps too.
    static func app(of executable: String?) -> (name: String, path: String)? {
        guard let executable, let end = executable.range(of: ".app/") else { return nil }
        let path = String(executable[..<executable.index(before: end.upperBound)])
        return (String(lastPart(path).dropLast(4)), path)
    }

    private static func lastPart(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
