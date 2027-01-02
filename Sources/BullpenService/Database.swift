import Foundation
import SQLite3

/// The few parts of SQLite that Bullpen needs. macOS comes with the library.
///
/// It isn't safe to use from two threads at once, so `Store` keeps it behind a lock.
final class Database {
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    /// A value in a table.
    enum Value: Hashable {
        case integer(Int64)
        case real(Double)
        case text(String)
        case null
    }

    /// One row of an answer, by column name.
    struct Row {
        fileprivate var values: [String: Value]

        func text(_ name: String) throws -> String {
            guard case .text(let value)? = values[name] else { throw Self.wrong(name) }
            return value
        }
        func integer(_ name: String) throws -> Int {
            guard case .integer(let value)? = values[name] else { throw Self.wrong(name) }
            return Int(value)
        }
        func real(_ name: String) throws -> Double {
            switch values[name] {
            case .real(let value)?: value
            case .integer(let value)?: Double(value)
            default: throw Self.wrong(name)
            }
        }
        func isNull(_ name: String) -> Bool { values[name] == .null }

        private static func wrong(_ name: String) -> Failure {
            Failure(message: "The queue file has no usable value for \"\(name)\"")
        }
    }

    private let handle: OpaquePointer

    init(path: String) throws {
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &opened, flags, nil) == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "no memory"
            sqlite3_close(opened)
            throw Failure(message: "The queue file can't be opened: \(message)")
        }
        handle = opened
        // Another copy of the service may still be closing.
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit { sqlite3_close(handle) }

    /// For tests: every question, and how many rows came back.
    var onAnswer: ((_ sql: String, _ rows: Int) -> Void)?

    var lastID: Int { Int(sqlite3_last_insert_rowid(handle)) }

    @discardableResult
    func run(_ sql: String, _ values: [Value] = []) throws -> [Row] {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(prepared) }
        for (index, value) in values.enumerated() {
            let place = Int32(index + 1)
            let result =
                switch value {
                case .integer(let number): sqlite3_bind_int64(prepared, place, number)
                case .real(let number): sqlite3_bind_double(prepared, place, number)
                case .text(let text): sqlite3_bind_text(prepared, place, text, -1, Self.copies)
                case .null: sqlite3_bind_null(prepared, place)
                }
            guard result == SQLITE_OK else { throw failure() }
        }
        var rows: [Row] = []
        while true {
            switch sqlite3_step(prepared) {
            case SQLITE_ROW: rows.append(row(prepared))
            case SQLITE_DONE:
                onAnswer?(sql, rows.count)
                return rows
            default: throw failure()
            }
        }
    }

    /// Runs all of it or none of it.
    func together<Result>(_ work: () throws -> Result) throws -> Result {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try run("COMMIT")
            return result
        } catch {
            _ = try? run("ROLLBACK")
            throw error
        }
    }

    private func row(_ statement: OpaquePointer?) -> Row {
        var values: [String: Value] = [:]
        for column in 0..<sqlite3_column_count(statement) {
            let name = String(cString: sqlite3_column_name(statement, column))
            values[name] =
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: .integer(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: .real(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(statement, column)))
                default: .null
                }
        }
        return Row(values: values)
    }

    private func failure() -> Failure { Failure(message: String(cString: sqlite3_errmsg(handle))) }

    /// Tells SQLite to copy the text, because Swift may free it right after the call.
    private static let copies = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
