import BullpenCore
import BullpenProtocol
import Foundation
import GRDB

/// The queue, its history and the settings, in one SQLite file that only the owner can open.
///
/// Every change is on disk before the call returns, so a service that is killed at any moment comes back with the same
/// queue.
public final class Store: Sendable {
    private let database: DatabaseQueue

    public init(folder: URL) throws {
        let files = FileManager.default
        try files.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The folder may be older than this version of Bullpen.
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        var configuration = Configuration()
        configuration.prepareDatabase { database in
            try database.execute(sql: "PRAGMA journal_mode = WAL")
            // The Mac may lose power right after a frame is recorded.
            try database.execute(sql: "PRAGMA synchronous = FULL")
            try database.execute(sql: "PRAGMA fullfsync = ON")
        }
        database = try DatabaseQueue(
            path: folder.appending(path: "bullpen.sqlite").path, configuration: configuration)
        try Self.migrations.migrate(database)
    }

    private static var migrations: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("1.0") { database in
            try database.create(table: "job") { table in
                // Numbers are never used twice, because people and logs refer to them.
                table.autoIncrementedPrimaryKey("id")
                table.column("state", .text).notNull().indexed()
                table.column("request", .text).notNull()
                table.column("placement", .text).notNull()
                table.column("placedAt", .double).notNull()
                table.column("addedAt", .double).notNull()
                table.column("startedAt", .double)
                table.column("endedAt", .double)
                table.column("reason", .text)
                table.column("isApproved", .boolean).notNull()
            }
            try database.create(table: "frame") { table in
                table.belongsTo("job", onDelete: .cascade).notNull()
                table.column("frame", .integer).notNull()
                table.column("state", .text).notNull()
                table.column("files", .text).notNull()
                table.column("seconds", .double)
                table.column("attempts", .integer).notNull()
                table.column("scene", .text)
                table.column("at", .double).notNull()
                table.primaryKey(["jobId", "frame"])
            }
            try database.create(table: "setting") { table in
                table.primaryKey("name", .text)
                table.column("value", .text).notNull()
            }
        }
        return migrator
    }

    // MARK: Jobs

    /// Puts a job in the queue and gives it its number.
    public func add(
        _ request: JobRecord.Request, placement: Placement = .automatic, at now: Date
    ) throws -> JobRecord {
        try database.write { database in
            try database.execute(
                sql: """
                    INSERT INTO job (state, request, placement, placedAt, addedAt, isApproved)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    JobRecord.State.waiting.rawValue, try Self.text(request), try Self.text(placement),
                    now.timeIntervalSince1970, now.timeIntervalSince1970, false,
                ])
            return JobRecord(
                id: JobID(Int(database.lastInsertedRowID)), request: request, state: .waiting,
                placement: placement, placedAt: now, addedAt: now, isApproved: false)
        }
    }

    /// Changes a job in one step, so two changes at the same moment can't undo each other.
    @discardableResult
    public func change(_ id: JobID, _ change: (inout JobRecord) throws -> Void) throws -> JobRecord? {
        try database.write { database in
            guard
                var record = try Row.fetchOne(
                    database, sql: "SELECT * FROM job WHERE id = ?", arguments: [id.number]
                ).map(Self.job)
            else { return nil }
            try change(&record)
            try database.execute(
                sql: """
                    UPDATE job SET state = ?, request = ?, placement = ?, placedAt = ?, startedAt = ?,
                    endedAt = ?, reason = ?, isApproved = ? WHERE id = ?
                    """,
                arguments: [
                    record.state.rawValue, try Self.text(record.request), try Self.text(record.placement),
                    record.placedAt.timeIntervalSince1970, record.startedAt?.timeIntervalSince1970,
                    record.endedAt?.timeIntervalSince1970, record.reason, record.isApproved, id.number,
                ])
            return record
        }
    }

    public func job(_ id: JobID) throws -> JobRecord? {
        try database.read { database in
            try Row.fetchOne(database, sql: "SELECT * FROM job WHERE id = ?", arguments: [id.number])
                .map(Self.job)
        }
    }

    /// Every job that hasn't ended, oldest first.
    public func queue() throws -> [JobRecord] {
        try database.read { database in
            try Row.fetchAll(
                database,
                sql: "SELECT * FROM job WHERE state NOT IN ('finished', 'failed', 'cancelled') ORDER BY id"
            ).map(Self.job)
        }
    }

    /// The jobs that ended last, newest first.
    public func history(limit: Int) throws -> [JobRecord] {
        try database.read { database in
            try Row.fetchAll(
                database,
                sql: """
                    SELECT * FROM job WHERE state IN ('finished', 'failed', 'cancelled')
                    ORDER BY endedAt DESC, id DESC LIMIT ?
                    """, arguments: [limit]
            ).map(Self.job)
        }
    }

    // MARK: Frames

    public func record(_ frame: FrameRecord) throws {
        try database.write { database in
            try database.execute(
                sql: """
                    INSERT OR REPLACE INTO frame (jobId, frame, state, files, seconds, attempts, scene, at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    frame.job.number, frame.frame, frame.state.rawValue, try Self.text(frame.files),
                    frame.seconds, frame.attempts, frame.scene, frame.at.timeIntervalSince1970,
                ])
        }
    }

    /// Forgets a frame, because its file is gone or it should render again.
    public func forget(_ frames: [Int], of job: JobID) throws {
        try database.write { database in
            for frame in frames {
                try database.execute(
                    sql: "DELETE FROM frame WHERE jobId = ? AND frame = ?", arguments: [job.number, frame])
            }
        }
    }

    public func frames(of job: JobID) throws -> [FrameRecord] {
        try database.read { database in
            try Row.fetchAll(
                database, sql: "SELECT * FROM frame WHERE jobId = ? ORDER BY frame", arguments: [job.number]
            ).map(Self.frame)
        }
    }

    // MARK: Settings

    public func setting(_ name: String) throws -> String? {
        try database.read { database in
            try String.fetchOne(
                database, sql: "SELECT value FROM setting WHERE name = ?", arguments: [name])
        }
    }

    /// Sets a value, or goes back to the usual one with `nil`.
    public func set(_ name: String, to value: String?) throws {
        try database.write { database in
            if let value {
                try database.execute(
                    sql: "INSERT OR REPLACE INTO setting (name, value) VALUES (?, ?)",
                    arguments: [name, value])
            } else {
                try database.execute(sql: "DELETE FROM setting WHERE name = ?", arguments: [name])
            }
        }
    }

    // MARK: Rows

    private static func job(_ row: Row) throws -> JobRecord {
        JobRecord(
            id: JobID(row["id"]), request: try value(row["request"]),
            state: try state(row["state"]), placement: try value(row["placement"]),
            placedAt: date(row["placedAt"]), addedAt: date(row["addedAt"]),
            startedAt: (row["startedAt"] as Double?).map(date),
            endedAt: (row["endedAt"] as Double?).map(date),
            reason: row["reason"], isApproved: row["isApproved"])
    }

    private static func frame(_ row: Row) throws -> FrameRecord {
        FrameRecord(
            job: JobID(row["jobId"]), frame: row["frame"], state: try state(row["state"]),
            files: try value(row["files"]), seconds: row["seconds"], attempts: row["attempts"],
            scene: row["scene"], at: date(row["at"]))
    }

    private static func state<S: RawRepresentable<String>>(_ text: String) throws -> S {
        guard let state = S(rawValue: text) else {
            throw DatabaseError(message: "\"\(text)\" comes from a newer version of Bullpen")
        }
        return state
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }
    private static func text(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
    private static func value<V: Decodable>(_ text: String) throws -> V {
        try JSONDecoder().decode(V.self, from: Data(text.utf8))
    }
}
