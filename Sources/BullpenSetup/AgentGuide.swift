import BullpenProtocol
import CryptoKit
import Foundation

/// The guide that tells an AI agent how to use Bullpen, as a skill in the owner's own folder.
///
/// The owner turns it on, and turning it off leaves the folder as it was before. Bullpen remembers what it wrote and which
/// folders it made, so it never removes anything else, and nothing the owner has changed without asking.
public struct AgentGuide: Sendable {
    public enum Agent: String, CaseIterable, Codable, Sendable {
        case claudeCode = "claude-code"
        case codex

        public var title: String { self == .claudeCode ? "Claude Code" : "Codex" }
        /// Where new sessions look for skills.
        fileprivate var path: [String] { [self == .claudeCode ? ".claude" : ".agents", "skills", "bullpen"] }
    }

    public enum State: String, Codable, Sendable {
        case off, on
        /// The same text, and Bullpen didn't put it there. It can be part of the owner's own files, so it stays.
        case byHand = "by_hand"
        /// From another version of Bullpen, and otherwise untouched.
        case outdated
        /// Bullpen wrote it, and the owner has changed it since.
        case edited
        /// There is a guide of this name that Bullpen didn't write.
        case foreign
    }

    /// The whole file, with the part that tells an agent when to use it.
    public static let text = String(decoding: PackageResources.SKILL_md, as: UTF8.self)

    private struct Record: Codable, Hashable {
        /// Of every version that Bullpen wrote there.
        var digests: Set<String>
        /// The folders that weren't there before, outermost first.
        var folders: [String]
    }

    private let home: BullpenHome
    private let user: URL

    /// - Parameter user: The home folder of the owner.
    public init(home: BullpenHome, user: URL = .homeDirectory) {
        self.home = home
        self.user = user
    }

    /// The home folder of the owner, or another one, so that tests leave the real one alone.
    public static var userFolder: URL {
        ProcessInfo.processInfo.environment["BULLPEN_USER_FOLDER"].map { URL(filePath: $0) } ?? .homeDirectory
    }

    public func file(for agent: Agent) -> URL {
        agent.path.reduce(user) { $0.appending(path: $1, directoryHint: .isDirectory) }.appending(
            path: "SKILL.md")
    }

    public func state(of agent: Agent) -> State {
        let file = file(for: agent)
        // A file that can't be read isn't one that Bullpen has written.
        guard let digest = digest(of: file) else { return Self.exists(file) ? .foreign : .off }
        if digest == Self.digest(Self.text) { return hasAdded(agent) ? .on : .byHand }
        guard let record = records()[agent.rawValue] else { return .foreign }
        return record.digests.contains(digest) ? .outdated : .edited
    }

    /// Whether the guide there came from this Bullpen, and not by hand or from a second one.
    public func hasAdded(_ agent: Agent) -> Bool { records()[agent.rawValue] != nil }

    /// Whether the text of this version was never written there, so that a guide with changes comes from another one.
    public func isFromAnotherVersion(_ agent: Agent) -> Bool {
        records()[agent.rawValue].map { !$0.digests.contains(Self.digest(Self.text)) } ?? false
    }

    /// Brings every guide up to date that this Bullpen wrote and nobody has changed since. All others stay as they are.
    ///
    /// One that can't be written stays outdated, so that the next try finds it again. So does one that the owner has moved
    /// somewhere else and linked to, because nobody asked about that place. The button in Settings still updates it.
    ///
    /// - Returns: The agents whose guide is a new one now.
    public func updateOutdated() -> [Agent] {
        Agent.allCases.filter {
            state(of: $0) == .outdated && !isLinked($0) && (try? turnOn($0)) != nil
        }
    }

    /// Whether the guide or its own folder is a link, which Bullpen never makes.
    private func isLinked(_ agent: Agent) -> Bool {
        let file = file(for: agent)
        return [file, file.deletingLastPathComponent()].contains {
            (try? FileManager.default.destinationOfSymbolicLink(atPath: $0.path)) != nil
        }
    }

    /// Adds the guide, or brings it up to date.
    ///
    /// - Parameter replacing: Whether one that the owner wrote or changed may go.
    public func turnOn(_ agent: Agent, replacing: Bool = false) throws {
        let (file, state) = (file(for: agent), state(of: agent))
        if state == .on || state == .byHand { return }
        if state == .edited || state == .foreign, !replacing {
            throw ServiceAgent.Failure(
                description: state == .edited
                    ? "You've changed this guide, so Bullpen left it as it is: \(file.path(percentEncoded: false))"
                    : "There is a guide already that Bullpen didn't add: \(file.path(percentEncoded: false))")
        }
        var missing: [URL] = []
        var folder = user
        for name in agent.path {
            folder.append(path: name, directoryHint: .isDirectory)
            if !Self.exists(folder) { missing.append(folder) }
        }
        var records = records()
        let old = records[agent.rawValue]
        var made = old?.folders ?? []
        for folder in missing.map({ $0.path(percentEncoded: false) }) where !made.contains(folder) {
            made.append(folder)
        }
        // First what will be there, so that it can be taken away again whatever happens in between.
        records[agent.rawValue] = Record(
            digests: (old?.digests ?? []).union([Self.digest(Self.text)]), folders: made)
        try save(records)
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(Self.text.utf8).write(to: file, options: .atomic)
        } catch {
            for folder in missing.reversed() { rmdir(folder.path(percentEncoded: false)) }
            records[agent.rawValue] = old
            try? save(records)
            throw error
        }
    }

    /// Takes it away, with the folders that were made for it, as long as nothing else is in them.
    ///
    /// - Parameter removingEdited: Whether one that the owner has changed may go.
    public func turnOff(_ agent: Agent, removingEdited: Bool = false) throws {
        let file = file(for: agent)
        switch state(of: agent) {
        case .off, .on, .outdated: break
        case .edited where removingEdited: break
        case .edited:
            throw ServiceAgent.Failure(
                description:
                    "You've changed this guide, so Bullpen didn't remove it: \(file.path(percentEncoded: false))"
            )
        case .foreign, .byHand:
            throw ServiceAgent.Failure(
                description:
                    "Bullpen didn't add this guide, so it wasn't removed: \(file.path(percentEncoded: false))"
            )
        }
        if Self.exists(file) { try FileManager.default.removeItem(at: file) }
        var records = records()
        // Does nothing to one with something in it.
        for folder in (records[agent.rawValue]?.folders ?? []).reversed() { rmdir(folder) }
        records[agent.rawValue] = nil
        try save(records)
    }

    // MARK: What Bullpen remembers

    private var recordFile: URL { home.folder.appending(path: Self.recordName) }
    public static let recordName = "agents.json"

    private func records() -> [String: Record] {
        (try? Data(contentsOf: recordFile)).flatMap {
            try? JSONDecoder().decode([String: Record].self, from: $0)
        }
            ?? [:]
    }

    private func save(_ records: [String: Record]) throws {
        guard !records.isEmpty else {
            if Self.exists(recordFile) { try FileManager.default.removeItem(at: recordFile) }
            return
        }
        try FileManager.default.createDirectory(
            at: home.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(records).write(to: recordFile, options: .atomic)
    }

    private func digest(of file: URL) -> String? {
        (try? Data(contentsOf: file)).map { Self.digest(String(decoding: $0, as: UTF8.self)) }
    }
    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }
}
