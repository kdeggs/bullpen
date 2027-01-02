import BullpenCore
import BullpenFrames
import BullpenProtocol
import Foundation

/// The queue, its history and the settings, in one SQLite file that only the owner can open.
///
/// Every change is on disk before the call returns, so a service that is killed at any moment comes back with the same
/// queue.
public final class Store: @unchecked Sendable {
    /// Only one service can use a queue.
    struct InUse: Error, CustomStringConvertible {
        var description: String { "Another Bullpen service is using this queue" }
    }

    private let database: Database
    /// The reason this class may be shared: every use of `database` goes through `locked`.
    private let lock = NSLock()
    private let claim: Claim
    /// Tells this queue apart from others that render into the same folders.
    public let id: String
    /// The small copies of images, see `BullpenHome.images`.
    private let images: URL

    @discardableResult
    private func locked<Result>(_ work: (Database) throws -> Result) rethrows -> Result {
        try lock.withLock { try work(database) }
    }

    /// For tests: calls this with every question to the queue file, and how many rows came back.
    func watchQuestions(_ work: @escaping @Sendable (_ sql: String, _ rows: Int) -> Void) {
        locked { $0.onAnswer = work }
    }

    /// The version of the tables. A newer Bullpen adds steps to `prepare`, and never changes an old one.
    private static let version = 12

    /// - Parameter patience: How long an earlier service may take to let go of the queue.
    public init(folder: URL, patience: Duration = .seconds(5)) throws {
        let files = FileManager.default
        try files.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The folder may be older than this version of Bullpen.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        images = folder.appending(path: "images", directoryHint: .isDirectory)
        claim = try Claim(folder.appending(path: "lock").path, patience: patience)
        let opened = try Database(path: folder.appending(path: "bullpen.sqlite").path)
        try Self.prepare(opened)
        id = try opened.run("SELECT id FROM queue")[0].text("id")
        database = opened
    }

    /// Every job of a queue, without opening it for good. That works while a service uses it, and changes nothing.
    static func look(in folder: URL) throws -> [JobRecord] {
        let database = try Database(path: folder.appending(path: "bullpen.sqlite").path)
        let found = try database.run("PRAGMA user_version")[0].integer("user_version")
        guard found <= version else {
            throw Database.Failure(message: "The queue file comes from a newer version of Bullpen")
        }
        return try database.run("SELECT * FROM job ORDER BY id").map(job)
    }

    private static func prepare(_ database: Database) throws {
        try database.run("PRAGMA journal_mode = WAL")
        // The Mac may lose power right after a frame is recorded.
        try database.run("PRAGMA synchronous = FULL")
        try database.run("PRAGMA fullfsync = ON")
        try database.run("PRAGMA foreign_keys = ON")
        try database.together {
            let current = try database.run("PRAGMA user_version")[0].integer("user_version")
            guard current <= version else {
                throw Database.Failure(message: "The queue file comes from a newer version of Bullpen")
            }
            if current < 1 {
                // Numbers are never used twice, because people and logs refer to them.
                try database.run(
                    """
                    CREATE TABLE job (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, state TEXT NOT NULL, request TEXT NOT NULL,
                        placement TEXT NOT NULL, placedAt REAL NOT NULL, addedAt REAL NOT NULL, startedAt REAL,
                        endedAt REAL, reason TEXT, isApproved INTEGER NOT NULL, findings TEXT NOT NULL)
                    """)
                try database.run("CREATE INDEX jobState ON job (state)")
                try database.run(
                    """
                    CREATE TABLE frame (
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, frame INTEGER NOT NULL,
                        state TEXT NOT NULL, files TEXT NOT NULL, seconds REAL, attempts INTEGER NOT NULL,
                        scene TEXT, digest TEXT, isChecked INTEGER NOT NULL, reason TEXT, at REAL NOT NULL,
                        PRIMARY KEY (job, frame)) WITHOUT ROWID
                    """)
                try database.run("CREATE TABLE queue (id TEXT NOT NULL)")
                try database.run("INSERT INTO queue (id) VALUES (lower(hex(randomblob(4))))")
                try database.run(
                    """
                    CREATE TABLE event (
                        number INTEGER PRIMARY KEY AUTOINCREMENT,
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, at REAL NOT NULL,
                        kind TEXT NOT NULL, text TEXT NOT NULL)
                    """)
                try database.run("CREATE INDEX eventJob ON event (job, number)")
                try database.run("CREATE TABLE setting (name TEXT PRIMARY KEY, value TEXT NOT NULL)")
            }
            if current < 2 { try database.run("CREATE TABLE gpuReset (at REAL PRIMARY KEY)") }
            if current < 3 {
                try database.run(
                    """
                    CREATE TABLE request (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, state TEXT NOT NULL, kind TEXT NOT NULL,
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, placement TEXT,
                        ahead INTEGER, sender TEXT NOT NULL, why TEXT, at REAL NOT NULL, answeredAt REAL)
                    """)
                try database.run("CREATE INDEX requestState ON request (state, id)")
            }
            if current < 4 {
                try database.run(
                    "CREATE TABLE preset (name TEXT PRIMARY KEY COLLATE NOCASE, options TEXT NOT NULL)")
            }
            if current < 5 {
                try database.run("ALTER TABLE frame ADD COLUMN bytes INTEGER")
                // Apart from the frames, because a frame that renders again still has its earlier copy.
                try database.run(
                    """
                    CREATE TABLE copy (
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, frame INTEGER NOT NULL,
                        digest TEXT NOT NULL, files TEXT NOT NULL, PRIMARY KEY (job, frame)) WITHOUT ROWID
                    """)
            }
            if current < 6 {
                // A picture that macOS can't open has no look, and the digest says that somebody tried.
                try database.run(
                    """
                    CREATE TABLE look (
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, frame INTEGER NOT NULL,
                        digest TEXT NOT NULL, look TEXT, PRIMARY KEY (job, frame)) WITHOUT ROWID
                    """)
            }
            if current < 7 {
                try database.run(
                    """
                    CREATE TABLE mark (
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, frame INTEGER NOT NULL,
                        PRIMARY KEY (job, frame)) WITHOUT ROWID
                    """)
                try database.run("ALTER TABLE request ADD COLUMN frames TEXT")
                try database.run("ALTER TABLE frame ADD COLUMN isAgain INTEGER NOT NULL DEFAULT 0")
            }
            if current < 8 {
                try database.run(
                    """
                    CREATE TABLE replaced (
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, frame INTEGER NOT NULL,
                        at REAL NOT NULL, digest TEXT NOT NULL, bytes INTEGER NOT NULL, name TEXT NOT NULL,
                        PRIMARY KEY (job, frame, at)) WITHOUT ROWID
                    """)
                try database.run("ALTER TABLE frame ADD COLUMN stamp TEXT")
            }
            if current < 9 { try database.run("ALTER TABLE replaced ADD COLUMN scene TEXT") }
            // 10 changes no table. A version that knows no plug-ins would run their jobs as one piece, over the frames
            // that are finished, so it mustn't open the queue.
            if current < 11 {
                // Not every request is about a job, and SQLite can't loosen a column that is there.
                try database.run("ALTER TABLE request RENAME TO requestBefore")
                try database.run("DROP INDEX requestState")
                try database.run(
                    """
                    CREATE TABLE request (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, state TEXT NOT NULL, kind TEXT NOT NULL,
                        job INTEGER REFERENCES job (id) ON DELETE CASCADE, placement TEXT,
                        ahead INTEGER, sender TEXT NOT NULL, why TEXT, at REAL NOT NULL, answeredAt REAL,
                        frames TEXT, version TEXT)
                    """)
                try database.run(
                    """
                    INSERT INTO request (id, state, kind, job, placement, ahead, sender, why, at, answeredAt, frames)
                    SELECT id, state, kind, job, placement, ahead, sender, why, at, answeredAt, frames
                    FROM requestBefore
                    """)
                try database.run("DROP TABLE requestBefore")
                try database.run("CREATE INDEX requestState ON request (state, id)")
            }
            if current < 12 {
                // No number is used twice, so the name of a copy always stands for the same image.
                try database.run(
                    """
                    CREATE TABLE image (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, file TEXT NOT NULL,
                        copy TEXT NOT NULL, copyBytes INTEGER NOT NULL, width INTEGER NOT NULL,
                        height INTEGER NOT NULL, bytes INTEGER NOT NULL, modifiedAt REAL NOT NULL, at REAL NOT NULL)
                    """)
                try database.run("CREATE INDEX imageJob ON image (job, id)")
            }
            // Only makes a question faster, so older versions don't have to know.
            try database.run("CREATE INDEX IF NOT EXISTS eventKind ON event (kind, number)")
            try database.run("PRAGMA user_version = \(version)")
        }
    }

    // MARK: Jobs

    /// Puts a job in the queue and gives it its number.
    public func add(
        _ request: JobRecord.Request, placement: Placement = .automatic, at now: Date
    ) throws -> JobRecord {
        try locked { database in
            try database.run(
                """
                INSERT INTO job (state, request, placement, placedAt, addedAt, isApproved, findings)
                VALUES (?, ?, ?, ?, ?, 0, ?)
                """,
                [
                    .text(JobRecord.State.waiting.rawValue), .text(try Self.json(request)),
                    .text(placement.description), Self.value(now), Self.value(now),
                    .text(try Self.json(JobRecord.Findings())),
                ])
            return JobRecord(
                id: JobID(database.lastID), request: request, state: .waiting, placement: placement,
                placedAt: now, addedAt: now, isApproved: false)
        }
    }

    /// Changes a job in one step, so two changes at the same moment can't undo each other.
    ///
    /// - Parameter frames: Records of its frames that belong to the change. After a crash, both are there or neither.
    @discardableResult
    public func change(
        _ id: JobID, with frames: [FrameRecord] = [], _ change: (inout JobRecord) throws -> Void
    ) throws -> JobRecord? {
        try locked { database in
            if !frames.isEmpty { frameChanges[id, default: 0] += 1 }
            return try database.together {
                for frame in frames { try Self.write(frame, to: database) }
                let rows = try database.run("SELECT * FROM job WHERE id = ?", [Self.value(id)])
                guard var record = try rows.first.map(Self.job) else { return nil }
                let old = record
                try change(&record)
                if old.state.hasEnded || record.state.hasEnded { endedChanges += 1 }
                // In the same step as the end, so that a crash loses neither.
                if record.state.hasEnded != old.state.hasEnded {
                    let isDue =
                        record.state.hasEnded && record.request.afterwards != nil && record.startedAt != nil
                    record.findings.isCommandDue = isDue ? true : nil
                }
                try database.run(
                    """
                    UPDATE job SET state = ?, request = ?, placement = ?, placedAt = ?, startedAt = ?,
                    endedAt = ?, reason = ?, isApproved = ?, findings = ? WHERE id = ?
                    """,
                    [
                        .text(record.state.rawValue), .text(try Self.json(record.request)),
                        .text(record.placement.description), Self.value(record.placedAt),
                        Self.value(record.startedAt), Self.value(record.endedAt),
                        record.reason.map { .text($0) } ?? .null, .integer(record.isApproved ? 1 : 0),
                        .text(try Self.json(record.findings)), Self.value(id),
                    ])
                try Self.endRequests(about: record, was: old, in: database)
                return record
            }
        }
    }

    public func job(_ id: JobID) throws -> JobRecord? {
        try jobs("WHERE id = ?", [Self.value(id)]).first
    }

    /// Every job that hasn't ended, oldest first.
    public func queue() throws -> [JobRecord] {
        try jobs("WHERE state NOT IN ('finished', 'failed', 'cancelled') ORDER BY id")
    }

    public func everyJob() throws -> [JobRecord] { try jobs("ORDER BY id") }

    /// Jobs whose program may still be running, whatever their state is.
    public func withPrograms() throws -> [JobRecord] {
        try jobs(
            "WHERE json_extract(findings, '$.program') IS NOT NULL OR json_extract(findings, '$.steps') IS NOT NULL "
                + "ORDER BY id")
    }

    /// The jobs that ended last, newest first, without those that somebody has removed from the lists.
    ///
    /// - Parameter limit: `nil` for all of them.
    public func history(limit: Int? = nil) throws -> [JobRecord] {
        try ended("AND json_extract(findings, '$.isRemoved') IS NULL", limit: limit)
    }
    /// The same with the removed ones, for work that isn't done when a job has ended.
    func endedLast(_ limit: Int) throws -> [JobRecord] { try ended("", limit: limit) }
    private func ended(_ which: String, limit: Int?) throws -> [JobRecord] {
        try jobs(
            "WHERE state IN ('finished', 'failed', 'cancelled') \(which) ORDER BY endedAt DESC, id DESC LIMIT ?",
            // Less than none is no limit.
            [.integer(limit.map(Int64.init) ?? -1)])
    }

    /// Goes up whenever a job in the history changes, joins it or leaves it.
    private var endedChanges = 0
    var historyVersion: String { locked { _ in "\(start)-\(endedChanges)" } }
    private let start = UUID().uuidString.prefix(8)

    /// Takes jobs off the lists, all in one step, and deletes the copies of their images. Returns how many of them had
    /// ended and weren't removed yet.
    func removeFromLists(_ ids: [JobID]) throws -> Int {
        try locked { database in
            var copies: [String] = []
            let count = try database.together {
                var count = 0
                for id in ids {
                    let removed = try database.run(
                        """
                        UPDATE job SET findings = json_set(findings, '$.isRemoved', json('true')) WHERE id = ?
                        AND state IN ('finished', 'failed', 'cancelled')
                        AND json_extract(findings, '$.isRemoved') IS NULL RETURNING id
                        """, [Self.value(id)]
                    ).count
                    guard removed > 0 else { continue }
                    count += removed
                    copies += try database.run(
                        "DELETE FROM image WHERE job = ? RETURNING copy", [Self.value(id)]
                    ).map { try $0.text("copy") }
                }
                if count > 0 { endedChanges += 1 }
                return count
            }
            deleteCopies(copies)
            return count
        }
    }

    /// Jobs that have ended, and whose command for that hasn't run yet.
    func jobsWithCommandDue() throws -> [JobRecord] {
        try jobs("WHERE json_extract(findings, '$.isCommandDue') IS NOT NULL ORDER BY id")
    }

    /// The last job that ran the same command in the same folder.
    public func past(like job: JobRecord) throws -> JobRecord? {
        let last = try jobs(
            "WHERE id < ? AND startedAt IS NOT NULL ORDER BY id DESC LIMIT 200", [Self.value(job.id)])
        return last.first {
            $0.request.command == job.request.command && $0.request.directory == job.request.directory
                && $0.request.frameCommand == job.request.frameCommand
                && $0.request.plugin == job.request.plugin
        }
    }

    private func jobs(_ which: String, _ values: [Database.Value] = []) throws -> [JobRecord] {
        try locked { try $0.run("SELECT * FROM job \(which)", values).map(Self.job) }
    }

    // MARK: Frames

    /// Goes up whenever the frames of a job change. Only this service changes them.
    private var frameChanges: [JobID: Int] = [:]
    func frameChanges(of job: JobID) -> Int { locked { _ in frameChanges[job] ?? 0 } }

    /// Jobs whose frames are all copied, or all looked at, by how many changes they had then. Asked every few seconds, and
    /// a job can have 100,000 frames.
    private var settled: [Settling: [JobID: Int]] = [:]
    private enum Settling { case copies, looks }

    /// Only while the lock is held. Runs the question only if something has changed since nothing was due.
    private func due<Row>(_ kind: Settling, _ job: JobID, _ find: () throws -> [Row]) rethrows -> [Row] {
        let changes = frameChanges[job] ?? 0
        if settled[kind]?[job] == changes { return [] }
        let found = try find()
        if found.isEmpty { settled[kind, default: [:]][job] = changes }
        return found
    }

    /// Only what a forecast needs, in the order the frames finished. A long job can have 100,000 of them.
    func frameTimes(of job: JobID) throws -> [(frame: Int, isDone: Bool, seconds: Double?, at: Date)] {
        try locked { database in
            try database.run(
                "SELECT frame, state, seconds, at FROM frame WHERE job = ? ORDER BY at, frame",
                [Self.value(job)]
            ).map { row in
                (
                    try row.integer("frame"), try row.text("state") == FrameRecord.State.done.rawValue,
                    row.isNull("seconds") ? nil : try row.real("seconds"), Self.date(try row.real("at"))
                )
            }
        }
    }

    public func record(_ frame: FrameRecord) throws {
        try locked { database in
            frameChanges[frame.job, default: 0] += 1
            try Self.write(frame, to: database)
        }
    }

    private static func write(_ frame: FrameRecord, to database: Database) throws {
        _ = try database.run(
            """
            INSERT OR REPLACE INTO frame
                (job, frame, state, files, seconds, attempts, scene, digest, isChecked, isAgain, bytes, reason,
                at, stamp)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                Self.value(frame.job), .integer(Int64(frame.frame)), .text(frame.state.rawValue),
                .text(try Self.json(frame.files)), frame.seconds.map { .real($0) } ?? .null,
                .integer(Int64(frame.attempts)), frame.scene.map { .text($0) } ?? .null,
                frame.digest.map { .text($0) } ?? .null, .integer(frame.isChecked ? 1 : 0),
                .integer(frame.isAgain ? 1 : 0),
                frame.bytes.map { .integer($0) } ?? .null, frame.reason.map { .text($0) } ?? .null,
                Self.value(frame.at), frame.stamp.map { .text($0) } ?? .null,
            ])
    }

    /// Forgets frames, because their files are gone or they should render again.
    public func forget(_ frames: [Int], of job: JobID) throws {
        try locked { database in
            frameChanges[job, default: 0] += 1
            try database.together {
                for frame in frames {
                    try database.run(
                        "DELETE FROM frame WHERE job = ? AND frame = ?",
                        [Self.value(job), .integer(Int64(frame))])
                }
            }
        }
    }

    public func frames(of job: JobID) throws -> [FrameRecord] {
        try locked { database in
            try database.run("SELECT * FROM frame WHERE job = ? ORDER BY frame", [Self.value(job)])
                .map(Self.frame)
        }
    }

    /// What a list of jobs says about the frames of each one.
    struct FrameSummary {
        var done: Int
        var averageSeconds: Double?
        /// All of its files that are still there together, and each frame, as far as sizes are known.
        var bytes: Int64?
        var averageBytes: Double?
        /// The one that finished last.
        var latest: FrameRecord?
    }

    /// Worked out by the database, because a long job has 100,000 frames and clients ask every second.
    func frameSummary(of job: JobID) throws -> FrameSummary {
        try locked { database in
            let numbers = try database.run(
                """
                SELECT count(*) AS done, avg(seconds) AS average, avg(bytes) AS each,
                CASE WHEN count(bytes) = count(*) THEN sum(CASE WHEN files != '[]' THEN bytes ELSE 0 END) END AS bytes
                FROM frame WHERE job = ? AND state = 'done'
                """, [Self.value(job)])[0]
            let latest = try database.run(
                """
                SELECT * FROM frame WHERE job = ? AND state = 'done' ORDER BY at DESC, frame DESC LIMIT 1
                """, [Self.value(job)]
            ).first.map(Self.frame)
            return FrameSummary(
                done: try numbers.integer("done"),
                averageSeconds: numbers.isNull("average") ? nil : try numbers.real("average"),
                bytes: numbers.isNull("bytes") ? nil : Int64(try numbers.integer("bytes")),
                averageBytes: numbers.isNull("each") ? nil : try numbers.real("each"), latest: latest)
        }
    }

    enum FrameKind {
        case failed, done
        /// Finished, and only the render program says that they are whole.
        case unchecked
        /// Rendered more than once, after a problem or because somebody asked.
        case rerendered
        case fromOtherScene(than: String)
        /// Rendering while the GPU was reset.
        case duringReset
    }

    func frames(of job: JobID, _ kind: FrameKind) throws -> FrameSet? {
        let (which, values): (String, [Database.Value]) =
            switch kind {
            case .failed: ("state = 'failed'", [])
            case .done: ("state = 'done'", [])
            case .unchecked: ("state = 'done' AND isChecked = 0", [])
            case .rerendered: ("state = 'done' AND (attempts > 1 OR isAgain)", [])
            case .fromOtherScene(let version):
                ("state = 'done' AND scene IS NOT NULL AND scene != ?", [.text(version)])
            case .duringReset:
                (
                    """
                    state = 'done' AND seconds IS NOT NULL AND EXISTS (
                        SELECT 1 FROM gpuReset WHERE gpuReset.at BETWEEN frame.at - frame.seconds AND frame.at)
                    """, []
                )
            }
        let found = try locked { database in
            try database.run("SELECT frame FROM frame WHERE job = ? AND \(which)", [Self.value(job)] + values)
                .map { try $0.integer("frame") }
        }
        return found.isEmpty ? nil : FrameSet(found)
    }

    /// A few finished frames, in the order of their numbers.
    func finished(_ frames: FrameSet, of job: JobID, limit: Int) throws -> [FrameRecord] {
        let numbers = frames.frames.prefix(limit).map(String.init).joined(separator: ",")
        return try locked { database in
            try database.run(
                "SELECT * FROM frame WHERE job = ? AND state = 'done' AND frame IN (\(numbers)) ORDER BY frame",
                [Self.value(job)]
            ).map(Self.frame)
        }
    }

    // MARK: Space

    /// Finished frames and their sizes, by job. A file that several jobs rendered counts for the last one.
    func space() throws -> [(job: JobID, frames: Int, framesWithSize: Int, bytes: Int64)] {
        let home = """
            WITH home AS MATERIALIZED (SELECT id, \(Self.place) AS place FROM job),
            shared AS MATERIALIZED (
                SELECT place FROM home WHERE place IS NOT NULL GROUP BY place HAVING count(*) > 1)
            """
        let sums =
            "SELECT job, count(*) AS frames, count(bytes) AS known, sum(ifnull(bytes, 0)) AS bytes FROM"
        let isThere = "state = 'done' AND files != '[]'"
        return try locked { database in
            let alone = try database.run(
                """
                \(home) \(sums) frame WHERE \(isThere)
                AND job IN (SELECT id FROM home WHERE place NOT IN shared) GROUP BY job
                """)
            let beside = try database.run(
                """
                \(home) \(sums) (
                    SELECT job, bytes, max(at) FROM frame JOIN home ON home.id = frame.job
                    WHERE \(isThere) AND place IN shared GROUP BY place, files) GROUP BY job
                """)
            return try (alone + beside).map {
                (
                    JobID(try $0.integer("job")), try $0.integer("frames"), try $0.integer("known"),
                    Int64(try $0.integer("bytes"))
                )
            }
        }
    }
    /// The folder on its drive. Two drives can stand at the same path, one after the other.
    private static let place = """
        rtrim(ifnull(json_extract(findings, '$.folder'), json_extract(request, '$.folder')), '/')
        || char(10) || ifnull(json_extract(findings, '$.volume.id'), '')
        """

    /// The finished frame of another job whose files a job is about to replace, the last one if there were several.
    func owner(of files: [String], beside job: JobID) throws -> FrameRecord? {
        try locked { database in
            try database.run(
                """
                SELECT * FROM frame WHERE state = 'done' AND files = ? AND job IN (
                    SELECT id FROM job WHERE id != ? AND \(Self.place) = (SELECT \(Self.place) FROM job WHERE id = ?))
                ORDER BY at DESC LIMIT 1
                """, [.text(try Self.json(files)), Self.value(job), Self.value(job)]
            ).first.map(Self.frame)
        }
    }

    /// The files are gone, and what is known about the frame stays for the history. An earlier job that rendered the same
    /// files doesn't have them any more either.
    func forgetFiles(of frame: FrameRecord) throws {
        try locked { database in
            let rows = try database.run(
                """
                SELECT job, frame FROM frame WHERE state = 'done' AND files = ? AND job IN (
                    SELECT id FROM job WHERE \(Self.place) = (SELECT \(Self.place) FROM job WHERE id = ?))
                """, [.text(try Self.json(frame.files)), Self.value(frame.job)])
            // The history shows the newest frame of each job.
            endedChanges += 1
            try database.together {
                for row in rows {
                    let job = JobID(try row.integer("job"))
                    frameChanges[job, default: 0] += 1
                    try database.run(
                        "UPDATE frame SET files = '[]' WHERE job = ? AND frame = ?",
                        [Self.value(job), .integer(Int64(try row.integer("frame")))])
                }
            }
        }
    }

    /// A finished frame of a job whose place a newer version has taken. Its files are kept apart.
    struct Replaced: Hashable, Sendable {
        var job: JobID
        var frame: Int
        /// When that was, which also names it among the kept ones.
        var at: Date
        var digest: String
        var bytes: Int64

        /// What the frame that replaced it was called. Another job may have done that.
        var name: String
        /// Which version of the scene rendered it.
        var scene: String?

        func isAbout(_ kept: ReplacedFrames) -> Bool {
            kept.id == name && abs(kept.date.timeIntervalSince(at)) < 0.001
        }
    }
    func record(_ version: Replaced) throws {
        _ = try locked {
            try $0.run(
                "INSERT OR REPLACE INTO replaced (job, frame, at, digest, bytes, name, scene) VALUES (?, ?, ?, ?, ?, ?, ?)",
                [
                    Self.value(version.job), .integer(Int64(version.frame)), Self.value(version.at),
                    .text(version.digest), .integer(version.bytes), .text(version.name),
                    version.scene.map { .text($0) } ?? .null,
                ])
        }
    }
    func forget(_ version: Replaced) throws {
        _ = try locked {
            try $0.run(
                "DELETE FROM replaced WHERE job = ? AND frame = ? AND at = ?",
                [Self.value(version.job), .integer(Int64(version.frame)), Self.value(version.at)])
        }
    }
    func replaced() throws -> [Replaced] {
        try locked {
            try $0.run("SELECT * FROM replaced ORDER BY job, frame, at").map {
                Replaced(
                    job: JobID(try $0.integer("job")), frame: try $0.integer("frame"),
                    at: Self.date(try $0.real("at")), digest: try $0.text("digest"),
                    bytes: Int64(try $0.integer("bytes")), name: try $0.text("name"),
                    scene: $0.isNull("scene") ? nil : try $0.text("scene"))
            }
        }
    }

    // MARK: Images

    static let mostImages = 20
    /// The room for the copies of all jobs together.
    static let mostImageBytes: Int64 = 2_000_000_000

    /// Keeps the small copy of an image as the newest one of its job. The oldest ones go if there are too many. The same
    /// file again, because an answer was lost or a script ran twice, takes the place of the one before.
    ///
    /// - Parameters:
    ///   - type: `jpg` or `png`, which ends the name of the copy.
    ///   - room: For the copies of all jobs, in bytes.
    func add(_ image: ImageAsk, type: String, at now: Date, room: Int64 = Store.mostImageBytes) throws {
        try locked { database in
            let old = try database.together {
                // It may have been removed while the image was on its way.
                guard
                    let job = try database.run("SELECT * FROM job WHERE id = ?", [Self.value(image.job)])
                        .first
                else { throw Problem(.noSuchJob, "There is no job \(image.job)") }
                let record = try Self.job(job)
                guard record.findings.isRemoved != true else {
                    throw Problem(
                        .notPossibleNow, "\(record.request.name) was removed from the history")
                }
                let folder: ImageFolder
                do {
                    guard let made = try ImageFolder(images, making: true) else {
                        throw ImageFolder.Failure(code: ENOENT)
                    }
                    folder = made
                } catch let failure as ImageFolder.Failure {
                    throw Problem(.notPossibleNow, failure.description)
                }
                var old = try database.run(
                    """
                    DELETE FROM image WHERE id = (SELECT max(id) FROM image WHERE job = ?)
                    AND file = ? AND bytes = ? AND modifiedAt = ? RETURNING copy
                    """,
                    [
                        Self.value(image.job), .text(image.file), .integer(image.bytes),
                        Self.value(image.modifiedAt),
                    ])
                // If this fails, there is no record either.
                while try !add(image, type: type, at: now, to: folder, database) {}
                old += try database.run(
                    """
                    DELETE FROM image WHERE job = ?1 AND id NOT IN
                    (SELECT id FROM image WHERE job = ?1 ORDER BY id DESC LIMIT ?2) RETURNING copy
                    """, [Self.value(image.job), .integer(Int64(Self.mostImages))])
                return try old.map { try $0.text("copy") } + Self.makeRoom(room, in: database)
            }
            deleteCopies(old)
            endedChanges += 1
        }
    }

    /// - Returns: `false` if a file has the name already, such as one that a service left behind when it was killed. The
    ///   next number is free, or the one after that.
    private func add(
        _ image: ImageAsk, type: String, at now: Date, to folder: ImageFolder, _ database: Database
    ) throws -> Bool {
        try database.run(
            """
            INSERT INTO image (job, file, copy, copyBytes, width, height, bytes, modifiedAt, at)
            VALUES (?, ?, '', ?, ?, ?, ?, ?, ?)
            """,
            [
                Self.value(image.job), .text(image.file), .integer(Int64(image.copyData.count)),
                .integer(Int64(image.width)), .integer(Int64(image.height)), .integer(image.bytes),
                Self.value(image.modifiedAt), Self.value(now),
            ])
        let id = Int64(database.lastID)
        let name = "job-\(image.job)-\(id).\(type)"
        guard try folder.add(image.copyData, as: name) else {
            try database.run("DELETE FROM image WHERE id = ?", [.integer(id)])
            return false
        }
        try database.run("UPDATE image SET copy = ? WHERE id = ?", [.text(name), .integer(id)])
        return true
    }

    /// Forgets the oldest images until the others fit, but never the newest one of a job that hasn't ended.
    ///
    /// - Returns: The names of their copies.
    private static func makeRoom(_ room: Int64, in database: Database) throws -> [String] {
        let all = try database.run("SELECT COALESCE(SUM(copyBytes), 0) AS bytes FROM image")[0]
        guard try all.integer("bytes") > room else { return [] }
        return try database.run(
            """
            DELETE FROM image WHERE id IN (
                SELECT id FROM (
                    SELECT id, isKept, SUM(copyBytes) OVER (ORDER BY isKept DESC, id DESC) AS bytes FROM (
                        SELECT image.id, copyBytes, state NOT IN ('finished', 'failed', 'cancelled')
                            AND image.id = (SELECT max(id) FROM image WHERE job = job.id) AS isKept
                        FROM image JOIN job ON job.id = image.job))
                WHERE bytes > ? AND NOT isKept)
            RETURNING copy
            """, [.integer(room)]
        ).map { try $0.text("copy") }
    }

    /// Newest first, without those whose copy is gone.
    func images(of job: JobID) throws -> [JobImage] {
        try locked {
            try $0.run("SELECT * FROM image WHERE job = ? ORDER BY id DESC", [Self.value(job)])
        }.compactMap(image)
    }
    /// The newest one.
    func image(of job: JobID) throws -> JobImage? { try newestImages(of: [job])[job] }

    /// The newest one of each job, all asked for at once, because a list can have 1,000 jobs.
    func newestImages(of jobs: [JobID]) throws -> [JobID: JobImage] {
        guard !jobs.isEmpty else { return [:] }
        func wanted(_ jobs: some Sequence<JobID>) -> [Database.Value] {
            [.text("[\(jobs.map(\.description).joined(separator: ","))]")]
        }
        var found: [JobID: JobImage] = [:]
        var withoutCopy: Set<JobID> = []
        let newest = try locked {
            try $0.run(
                """
                SELECT image.* FROM json_each(?) AS wanted
                JOIN image ON image.id = (SELECT max(id) FROM image WHERE job = wanted.value)
                """, wanted(jobs))
        }
        for row in newest {
            let job = JobID(try row.integer("job"))
            if let image = try image(row) { found[job] = image } else { withoutCopy.insert(job) }
        }
        guard !withoutCopy.isEmpty else { return found }
        // Somebody has deleted copies. Then the newest one that is left counts.
        let others = try locked {
            try $0.run(
                "SELECT * FROM image WHERE job IN (SELECT value FROM json_each(?)) ORDER BY id DESC",
                wanted(withoutCopy))
        }
        for row in others {
            let job = JobID(try row.integer("job"))
            if found[job] == nil { found[job] = try image(row) }
        }
        return found
    }

    private func image(_ row: Database.Row) throws -> JobImage? {
        let copy = images.appending(path: try row.text("copy")).path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: copy) else { return nil }
        return JobImage(
            file: try row.text("file"), copyFile: copy, width: try row.integer("width"),
            height: try row.integer("height"), at: Self.date(try row.real("at")),
            bytes: Int64(try row.integer("bytes")), modifiedAt: Self.date(try row.real("modifiedAt")))
    }

    /// Deletes records without their copy, copies without a record, and what there is no room for. A service that was
    /// killed, or an update that was undone, can leave those behind.
    func tidyImages(room: Int64 = Store.mostImageBytes) throws {
        try locked { database in
            // A folder that can't be read, or that isn't one, says nothing about what was in it. Then this throws.
            let there = try ImageFolder(images)?.names() ?? []
            let kept = try database.together {
                for row in try database.run("SELECT id, copy FROM image")
                where !there.contains(try row.text("copy")) {
                    try database.run(
                        "DELETE FROM image WHERE id = ?", [.integer(Int64(try row.integer("id")))])
                    endedChanges += 1
                }
                if try !Self.makeRoom(room, in: database).isEmpty { endedChanges += 1 }
                return Set(try database.run("SELECT copy FROM image").map { try $0.text("copy") })
            }
            deleteCopies(there.subtracting(kept))
        }
    }

    /// Only after their records are gone. One that can't be deleted now goes with the next `tidyImages`.
    private func deleteCopies(_ names: some Collection<String>) {
        guard !names.isEmpty, let folder = try? ImageFolder(images) else { return }
        for name in names { try? folder.delete(name) }
    }

    // MARK: Marks

    func marked(of job: JobID) throws -> FrameSet {
        FrameSet(
            try locked {
                try $0.run("SELECT frame FROM mark WHERE job = ?", [Self.value(job)]).map {
                    try $0.integer("frame")
                }
            })
    }
    func mark(_ frames: FrameSet, of job: JobID) throws {
        try setMarks("INSERT OR IGNORE INTO mark (job, frame) VALUES (?, ?)", frames, job)
    }
    func unmark(_ frames: FrameSet, of job: JobID) throws {
        try setMarks("DELETE FROM mark WHERE job = ? AND frame = ?", frames, job)
    }
    private func setMarks(_ change: String, _ frames: FrameSet, _ job: JobID) throws {
        try locked { database in
            try database.together {
                for frame in frames.frames {
                    try database.run(change, [Self.value(job), .integer(Int64(frame))])
                }
            }
        }
    }

    // MARK: Looks

    private static let isToSee = """
        frame.state = 'done' AND (look.digest IS NULL OR look.digest != ifnull(frame.digest, ''))
        """
    private static let withLooks = """
        FROM frame LEFT JOIN look ON look.job = frame.job AND look.frame = frame.frame
        """

    /// Finished frames that nobody has looked at yet, the newest first.
    func framesToSee(since: Date, or jobs: Set<JobID>, limit: Int, except: Set<JobID>) throws -> [FrameRecord]
    {
        func list(_ ids: Set<JobID>) -> String { ids.map { "\($0.number)" }.joined(separator: ",") }
        return try locked { database in
            // Job by job, because the table of frames has no order in time.
            let known = try database.run(
                """
                SELECT id FROM job WHERE (ifnull(endedAt, startedAt) >= ? OR id IN (\(list(jobs))))
                AND startedAt IS NOT NULL AND id NOT IN (\(list(except))) ORDER BY id DESC
                """, [Self.value(since)])
            for job in known {
                let id = JobID(try job.integer("id"))
                let found = try due(.looks, id) {
                    try database.run(
                        """
                        SELECT frame.* \(Self.withLooks) WHERE frame.job = ? AND \(Self.isToSee)
                        ORDER BY frame.frame LIMIT ?
                        """, [Self.value(id), .integer(Int64(limit))])
                }
                if !found.isEmpty { return try found.map(Self.frame) }
            }
            return []
        }
    }

    func record(look: FrameLook?, of frame: FrameRecord) throws {
        try locked { database in
            frameChanges[frame.job, default: 0] += 1
            _ = try database.run(
                "INSERT OR REPLACE INTO look (job, frame, digest, look) VALUES (?, ?, ?, ?)",
                [
                    Self.value(frame.job), .integer(Int64(frame.frame)), .text(frame.digest ?? ""),
                    look.map { .text(try! Self.json($0)) } ?? .null,
                ])
        }
    }

    /// Forgets how the frames of old jobs look, which is nearly all that the queue file holds about a frame. Whoever opens such
    /// a job has them looked at again. The file keeps its size, and new frames take the room.
    ///
    /// Only for jobs that are over in every way: each frame was looked at, and no command waits for that.
    func forgetLooks(endedBefore day: Date, except: Set<JobID>) throws {
        let old = try locked {
            try $0.run(
                """
                SELECT id FROM job WHERE endedAt < ? AND state IN ('finished', 'failed', 'cancelled')
                AND json_extract(findings, '$.isCommandDue') IS NULL
                AND EXISTS (SELECT 1 FROM look WHERE look.job = job.id)
                AND NOT EXISTS (SELECT 1 \(Self.withLooks) WHERE frame.job = job.id AND \(Self.isToSee))
                """, [Self.value(day)]
            ).map { JobID(try $0.integer("id")) }
        }
        for job in old where !except.contains(job) {
            // Whether a check sends frames back is settled by now. Otherwise it would want to see all of them again.
            try change(job) { if $0.state.hasEnded { $0.findings.sendsBack = nil } }
            // In parts, so that nobody has to wait for a long job.
            var isMore = true
            while isMore {
                isMore = try locked { database in
                    try !database.run(
                        """
                        DELETE FROM look WHERE job = ?1 AND frame IN
                        (SELECT frame FROM look WHERE job = ?1 LIMIT 2000) RETURNING frame
                        """, [Self.value(job)]
                    ).isEmpty
                }
            }
            locked { _ in frameChanges[job, default: 0] += 1 }
        }
    }

    struct SeenFrame: Sendable {
        var frame: FrameRecord
        fileprivate var text: String?
        var isSeen: Bool
        /// Taken apart only when somebody needs it, because that takes a moment for a long job, and the queue file is locked
        /// while it is read.
        var look: FrameLook? { text.flatMap { try? Store.value($0) } }
    }

    /// Every finished frame with its look, by number.
    func framesWithLooks(of job: JobID) throws -> [SeenFrame] {
        try locked { database in
            try database.run(
                """
                SELECT frame.*, look.look AS seen, \(Self.isToSee) AS isToSee \(Self.withLooks)
                WHERE frame.job = ? AND frame.state = 'done' ORDER BY frame.frame
                """, [Self.value(job)]
            ).map { row in
                let isSeen = try row.integer("isToSee") == 0
                let text = isSeen && !row.isNull("seen") ? try row.text("seen") : nil
                return SeenFrame(frame: try Self.frame(row), text: text, isSeen: isSeen)
            }
        }
    }

    // MARK: Copies

    private static let isToCopy = """
        frame.state = 'done' AND json_extract(job.request, '$.copyTo') IS NOT NULL
        AND (copy.digest IS NULL OR (frame.digest IS NOT NULL AND copy.digest != frame.digest))
        """
    private static let withCopies = """
        FROM frame JOIN job ON job.id = frame.job
        LEFT JOIN copy ON copy.job = frame.job AND copy.frame = frame.frame
        """

    /// Jobs with finished frames that aren't copied yet, oldest first.
    func jobsToCopy() throws -> [JobID] {
        try locked { database in
            // Asked every few seconds, and nearly always about no job at all.
            let jobs = try database.run(
                "SELECT id FROM job WHERE json_extract(request, '$.copyTo') IS NOT NULL")
            return try jobs.map { JobID(try $0.integer("id")) }.filter { job in
                try !due(.copies, job) {
                    try database.run(
                        "SELECT 1 \(Self.withCopies) WHERE frame.job = ? AND \(Self.isToCopy) LIMIT 1",
                        [Self.value(job)])
                }.isEmpty
            }
        }
    }

    /// Finished frames that aren't copied yet, with the contents of earlier copies.
    ///
    /// If the job may replace what is in its folder, that goes for the copies of these files as well: the ones an earlier
    /// job made of the same frame, from the same folder to the same one. Any other copy may be the last one there is.
    func framesToCopy(of job: JobID, except: [Int] = [], limit: Int) throws -> [(
        frame: FrameRecord, earlier: [String: String]
    )] {
        try locked { database in
            let due = try database.run(
                """
                SELECT frame.*, copy.files AS earlier \(Self.withCopies)
                WHERE frame.job = ? AND \(Self.isToCopy)
                AND frame.frame NOT IN (\(except.map(String.init).joined(separator: ",")))
                ORDER BY frame.frame LIMIT ?
                """, [Self.value(job), .integer(Int64(limit))])
            guard !due.isEmpty else { return [] }
            let place = """
                ifnull(json_extract(findings, '$.folder'), json_extract(request, '$.folder'))
                """
            let same = try database.run(
                """
                SELECT id FROM job, (
                    SELECT \(place) AS its, json_extract(request, '$.copyTo') AS goal,
                    json_extract(request, '$.replaces') AS mayReplace FROM job WHERE id = ?)
                WHERE mayReplace AND id != ? AND json_extract(request, '$.copyTo') = goal AND \(place) = its
                """, [Self.value(job), Self.value(job)]
            ).map { "\(try $0.integer("id"))" }.joined(separator: ",")
            return try due.map { row in
                let frame = try Self.frame(row)
                if !row.isNull("earlier") { return (frame, try Self.value(try row.text("earlier"))) }
                let other = try database.run(
                    "SELECT files FROM copy WHERE job IN (\(same)) AND frame = ? ORDER BY job DESC LIMIT 1",
                    [.integer(Int64(frame.frame))])
                return (frame, try other.first.map { try Self.value(try $0.text("files")) } ?? [:])
            }
        }
    }
    func copiesLeft(of job: JobID) throws -> Int {
        try locked {
            try $0.run(
                "SELECT count(*) AS n \(Self.withCopies) WHERE frame.job = ? AND \(Self.isToCopy)",
                [Self.value(job)]
            )[0].integer("n")
        }
    }
    func record(copy: FrameCopy.Copied, of frame: Int, job: JobID) throws {
        _ = try locked {
            try $0.run(
                "INSERT OR REPLACE INTO copy (job, frame, digest, files) VALUES (?, ?, ?, ?)",
                [
                    Self.value(job), .integer(Int64(frame)), .text(copy.digest),
                    .text(try Self.json(copy.files)),
                ])
        }
    }

    // MARK: Events

    /// Adds a line to the log of a job. The log is for people, so a line that can't be written stops nothing.
    ///
    /// - Returns: Whether it was written down.
    @discardableResult
    public func note(_ kind: JobEvent.Kind, _ text: String, for job: JobID, at now: Date) -> Bool {
        let written = try? locked { database in
            try database.run(
                "INSERT INTO event (job, at, kind, text) VALUES (?, ?, ?, ?)",
                [Self.value(job), Self.value(now), .text(kind.rawValue), .text(text)])
        }
        return written != nil
    }

    /// The lines after a number, oldest first.
    public func events(of job: JobID, after number: Int = 0) throws -> [JobEvent] {
        try locked { database in
            try database.run(
                "SELECT * FROM event WHERE job = ? AND number > ? ORDER BY number",
                [Self.value(job), .integer(Int64(number))]
            ).map { row in
                JobEvent(
                    number: try row.integer("number"), at: Self.date(try row.real("at")),
                    kind: try Self.state(try row.text("kind")), text: try row.text("text"))
            }
        }
    }

    /// What went wrong over all jobs, newest first.
    public func issues(since: Date, limit: Int) throws -> [(event: JobEvent, job: JobID)] {
        // Every job in a hot night has an entry, and they must not push out a crash.
        let others = try issues([.retry, .setAside, .failed, .gpuReset, .blocked], since, limit)
        let trouble = try issues([.hot, .lowMemory], since, limit)
        return (others + trouble).sorted { $0.event.number > $1.event.number }
    }

    private func issues(_ kinds: [JobEvent.Kind], _ since: Date, _ limit: Int) throws
        -> [(event: JobEvent, job: JobID)]
    {
        let kinds = kinds.map { "'\($0.rawValue)'" }
        return try locked { database in
            try database.run(
                """
                SELECT * FROM event WHERE at >= ? AND kind IN (\(kinds.joined(separator: ", ")))
                ORDER BY number DESC LIMIT ?
                """, [Self.value(since), .integer(Int64(limit))]
            ).map { row in
                (
                    JobEvent(
                        number: try row.integer("number"), at: Self.date(try row.real("at")),
                        kind: try Self.state(try row.text("kind")), text: try row.text("text")),
                    JobID(try row.integer("job"))
                )
            }
        }
    }

    // MARK: Requests

    struct RequestRecord: Hashable, Sendable {
        var id = 0
        var state = ChangeRequest.State.open
        var kind: ChangeRequest.Kind
        /// `noJob` if it isn't about a job.
        var job: JobID
        var placement: Placement?
        var ahead: JobID?
        var frames: FrameSet?
        /// Of Bullpen, for an update.
        var version: String?
        var sender: Sender
        var why: String?
        var at: Date
        var answeredAt: Date?
    }

    func add(_ request: RequestRecord) throws -> RequestRecord {
        try locked { database in
            try database.run(
                """
                INSERT INTO request (state, kind, job, placement, ahead, frames, version, sender, why, at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(request.state.rawValue), .text(request.kind.rawValue),
                    request.job == .noJob ? .null : Self.value(request.job),
                    request.placement.map { .text($0.description) } ?? .null,
                    request.ahead.map(Self.value) ?? .null,
                    request.frames.map { .text($0.description) } ?? .null,
                    request.version.map { .text($0) } ?? .null,
                    .text(try Self.json(request.sender)),
                    request.why.map { .text($0) } ?? .null, Self.value(request.at),
                ])
            var request = request
            request.id = database.lastID
            return request
        }
    }

    /// A request is about a job as it was when somebody asked. Once that is over, or the change is there already, nobody has
    /// to decide any more, and an answer must not reach what came after.
    private static func endRequests(about job: JobRecord, was old: JobRecord, in database: Database) throws {
        let isAtRest = old.request.restInBackground == true && job.request.restInBackground != true
        guard old.state != job.state || old.placement != job.placement || isAtRest else { return }
        func end(_ which: String, _ values: Database.Value...) throws {
            try database.run(
                "UPDATE request SET state = 'expired', answeredAt = ? WHERE state = 'open' AND \(which)",
                [value(Date())] + values)
        }
        func end(_ actions: ControlAsk.Action...) throws {
            for action in actions { try end("job = ? AND kind = ?", value(job.id), .text(action.rawValue)) }
        }
        if job.state.hasEnded, !old.state.hasEnded {
            // Nobody goes ahead of it any more either, and behind it there is no place.
            try end(
                "(job = ? OR ahead = ? OR placement = ?)", value(job.id), value(job.id),
                .text(Placement.byHand(.after(job.id)).description))
        }
        let couldResume = old.state.hasEnded || old.state == .paused || old.placement == .byHand(.hold)
        let canResume = job.state.hasEnded || job.state == .paused || job.placement == .byHand(.hold)
        if couldResume, !canResume { try end(.resume, .resumeReplacing) }
        if job.state == .paused { try end(.pause) }
        if old.state == .needsApproval, job.state != .needsApproval { try end(.approve) }
        // The place was for its early frames.
        if isAtRest {
            try end(
                "job = ? AND kind = ? AND placement != ?", value(job.id),
                .text(ChangeRequest.Kind.move.rawValue), .text(Placement.byHand(.hold).description))
        }
        if old.placement != job.placement {
            try end(
                "job = ? AND kind = ? AND placement = ?", value(job.id),
                .text(ChangeRequest.Kind.move.rawValue),
                .text(job.placement.description))
        }
    }

    /// It renders, and not only a trial frame, so nobody has to let it go ahead any more.
    func endRequestsToStart(_ job: JobID) throws {
        for request in try openRequests() where request.job == job && request.kind == .move {
            guard request.placement == .first || request.placement == .byHand(.next) else { continue }
            _ = try change(request: request.id, from: .open, to: .expired, at: Date())
        }
    }

    /// Nobody has to decide about a version any more that is there already, or that isn't offered any more.
    public func endUpdateRequests(
        running: String = Bullpen.version, offers: @Sendable (String) async -> Bool = { _ in true }
    ) async throws {
        guard let running = ReleaseVersion(running) else { return }
        for request in try openRequests() where request.kind == .update {
            if let name = request.version, let version = ReleaseVersion(name), version > running,
                await offers(name)
            {
                continue
            }
            _ = try change(request: request.id, from: .open, to: .expired, at: Date())
        }
    }

    /// Oldest first.
    func openRequests() throws -> [RequestRecord] { try requests("WHERE state = 'open' ORDER BY id") }
    /// Newest first.
    func answeredRequests(limit: Int) throws -> [RequestRecord] {
        try requests(
            "WHERE state != 'open' ORDER BY answeredAt DESC, id DESC LIMIT ?", [.integer(Int64(limit))])
    }
    func request(_ id: Int) throws -> RequestRecord? {
        try requests("WHERE id = ?", [.integer(Int64(id))]).first
    }

    /// Goes from one state to another, unless somebody else was faster. Returns whether it did.
    func change(request id: Int, from old: ChangeRequest.State, to new: ChangeRequest.State, at now: Date?)
        throws -> Bool
    {
        try locked { database in
            try database.together {
                let found = try database.run(
                    "SELECT id FROM request WHERE id = ? AND state = ?",
                    [.integer(Int64(id)), .text(old.rawValue)])
                guard !found.isEmpty else { return false }
                try database.run(
                    "UPDATE request SET state = ?, answeredAt = ? WHERE id = ?",
                    [.text(new.rawValue), Self.value(now), .integer(Int64(id))])
                return true
            }
        }
    }
    func change(request id: Int, why: String) throws {
        _ = try locked {
            try $0.run("UPDATE request SET why = ? WHERE id = ?", [.text(why), .integer(Int64(id))])
        }
    }

    private func requests(_ which: String, _ values: [Database.Value] = []) throws -> [RequestRecord] {
        try locked { database in
            try database.run("SELECT * FROM request \(which)", values).map { row in
                RequestRecord(
                    id: try row.integer("id"), state: .init(rawValue: try row.text("state")),
                    kind: .init(rawValue: try row.text("kind")),
                    job: row.isNull("job") ? .noJob : JobID(try row.integer("job")),
                    placement: row.isNull("placement") ? nil : Placement(try row.text("placement")),
                    ahead: row.isNull("ahead") ? nil : JobID(try row.integer("ahead")),
                    frames: row.isNull("frames") ? nil : try FrameSet(parsing: try row.text("frames")),
                    version: row.isNull("version") ? nil : try row.text("version"),
                    sender: try Self.value(try row.text("sender")),
                    why: row.isNull("why") ? nil : try row.text("why"), at: Self.date(try row.real("at")),
                    answeredAt: row.isNull("answeredAt") ? nil : Self.date(try row.real("answeredAt")))
            }
        }
    }

    // MARK: GPU resets

    public func record(gpuReset at: Date) throws {
        try locked { try $0.run("INSERT OR IGNORE INTO gpuReset (at) VALUES (?)", [Self.value(at)]) }
    }

    /// Oldest first.
    public func gpuResets() throws -> [Date] {
        try locked { try $0.run("SELECT at FROM gpuReset ORDER BY at").map { Self.date(try $0.real("at")) } }
    }

    // MARK: Presets

    func presets() throws -> [Preset] {
        try locked { database in
            try database.run("SELECT * FROM preset ORDER BY name COLLATE NOCASE").map {
                Preset(name: try $0.text("name"), options: try Self.value(try $0.text("options")))
            }
        }
    }
    func save(_ preset: Preset) throws {
        _ = try locked {
            try $0.run(
                "INSERT OR REPLACE INTO preset (name, options) VALUES (?, ?)",
                [.text(preset.name), .text(try Self.json(preset.options))])
        }
    }
    func deletePreset(_ name: String) throws {
        _ = try locked { try $0.run("DELETE FROM preset WHERE name = ?", [.text(name)]) }
    }

    // MARK: Settings

    public func setting(_ name: String) throws -> String? {
        try locked { database in
            try database.run("SELECT value FROM setting WHERE name = ?", [.text(name)]).first?.text("value")
        }
    }

    /// Sets a value, or goes back to the usual one with `nil`.
    public func set(_ name: String, to value: String?) throws {
        try locked { database in
            if let value {
                try database.run(
                    "INSERT OR REPLACE INTO setting (name, value) VALUES (?, ?)", [.text(name), .text(value)])
            } else {
                try database.run("DELETE FROM setting WHERE name = ?", [.text(name)])
            }
        }
    }

    // MARK: Rows

    private static func job(_ row: Database.Row) throws -> JobRecord {
        let placement = try row.text("placement")
        guard let place = Placement(placement) else { throw newer(placement) }
        return JobRecord(
            id: JobID(try row.integer("id")), request: try value(try row.text("request")),
            state: try state(try row.text("state")), placement: place,
            placedAt: date(try row.real("placedAt")), addedAt: date(try row.real("addedAt")),
            startedAt: row.isNull("startedAt") ? nil : date(try row.real("startedAt")),
            endedAt: row.isNull("endedAt") ? nil : date(try row.real("endedAt")),
            reason: row.isNull("reason") ? nil : try row.text("reason"),
            isApproved: try row.integer("isApproved") != 0,
            findings: try value(try row.text("findings")))
    }

    private static func frame(_ row: Database.Row) throws -> FrameRecord {
        FrameRecord(
            job: JobID(try row.integer("job")), frame: try row.integer("frame"),
            state: try state(try row.text("state")), files: try value(try row.text("files")),
            seconds: row.isNull("seconds") ? nil : try row.real("seconds"),
            attempts: try row.integer("attempts"),
            scene: row.isNull("scene") ? nil : try row.text("scene"),
            digest: row.isNull("digest") ? nil : try row.text("digest"),
            stamp: row.isNull("stamp") ? nil : try row.text("stamp"),
            isChecked: try row.integer("isChecked") != 0, isAgain: try row.integer("isAgain") != 0,
            bytes: row.isNull("bytes") ? nil : Int64(try row.integer("bytes")),
            reason: row.isNull("reason") ? nil : try row.text("reason"), at: date(try row.real("at")))
    }

    private static func state<S: RawRepresentable<String>>(_ text: String) throws -> S {
        guard let state = S(rawValue: text) else { throw newer(text) }
        return state
    }

    private static func newer(_ text: String) -> Database.Failure {
        Database.Failure(message: "\"\(text)\" in the queue file comes from a newer version of Bullpen")
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
    private static func value(_ id: JobID) -> Database.Value { .integer(Int64(id.number)) }
    private static func value(_ date: Date?) -> Database.Value {
        date.map { .real($0.timeIntervalSince1970) } ?? .null
    }
    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    private static func value<V: Decodable>(_ text: String) throws -> V {
        try JSONDecoder().decode(V.self, from: Data(text.utf8))
    }
}

/// Makes sure that only one service uses a queue. Two would each start jobs. The claim ends with the program.
private final class Claim: Sendable {
    private let file: Int32

    /// If this throws after the file was opened, `deinit` still closes it.
    init(_ path: String, patience: Duration) throws {
        file = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            throw Database.Failure(message: "The queue can't be locked: \(String(cString: strerror(errno)))")
        }
        let end = ContinuousClock.now + patience
        repeat {
            if flock(file, LOCK_EX | LOCK_NB) == 0 { return }
            usleep(50_000)
        } while ContinuousClock.now < end
        throw Store.InUse()
    }
    deinit { if file >= 0 { close(file) } }
}
