import BullpenProtocol
import BullpenSetup
import CryptoKit
import Foundation
import Testing

@Suite("The guide for agents")
final class AgentGuideTests {
    private let root = URL.temporaryDirectory.appending(path: "bullpen-guide-\(UUID().uuidString)")
    private let user: URL
    private let guide: AgentGuide

    init() throws {
        user = root.appending(path: "user")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        guide = AgentGuide(
            home: BullpenHome(environment: ["BULLPEN_HOME": root.appending(path: "home").path]), user: user)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    /// Every file and folder of the owner, with what is in the files.
    private func everything() throws -> [String: String] {
        let names = try FileManager.default.subpathsOfDirectory(atPath: user.path)
        return Dictionary(
            uniqueKeysWithValues: names.map {
                ($0, (try? String(contentsOf: user.appending(path: $0), encoding: .utf8)) ?? "folder")
            })
    }
    private func write(_ text: String, to path: String) throws {
        let file = user.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    @Test("On and off leaves everything as it was", arguments: AgentGuide.Agent.allCases, [false, true])
    func roundTrip(_ agent: AgentGuide.Agent, hasOthers: Bool) throws {
        if hasOthers {
            try write("mine", to: ".claude/skills/other/SKILL.md")
            try write("mine", to: ".agents/notes.md")
        }
        let before = try everything()
        #expect(guide.state(of: agent) == .off)
        try guide.turnOn(agent)
        #expect(guide.state(of: agent) == .on && guide.hasAdded(agent))
        #expect(try String(contentsOf: guide.file(for: agent), encoding: .utf8) == AgentGuide.text)
        try guide.turnOn(agent)
        try guide.turnOff(agent)
        #expect(try everything() == before)
        #expect(guide.state(of: agent) == .off && !guide.hasAdded(agent))
    }

    @Test("A folder stays if something else is in it by now")
    func folderInUse() throws {
        try guide.turnOn(.codex)
        try write("mine", to: ".agents/skills/other/SKILL.md")
        try guide.turnOff(.codex)
        #expect(
            try everything() == [
                ".agents": "folder", ".agents/skills": "folder", ".agents/skills/other": "folder",
                ".agents/skills/other/SKILL.md": "mine",
            ])
    }

    @Test("One that the owner changed goes or is replaced only when they say so")
    func edited() throws {
        let before = try everything()
        try guide.turnOn(.claudeCode)
        try write("mine", to: ".claude/skills/bullpen/SKILL.md")
        #expect(guide.state(of: .claudeCode) == .edited)
        #expect(throws: ServiceAgent.Failure.self) { try guide.turnOff(.claudeCode) }
        #expect(throws: ServiceAgent.Failure.self) { try guide.turnOn(.claudeCode) }
        #expect(try String(contentsOf: guide.file(for: .claudeCode), encoding: .utf8) == "mine")
        try guide.turnOff(.claudeCode, removingEdited: true)
        #expect(try everything() == before)
    }

    @Test("One from somewhere else is never removed")
    func foreign() throws {
        try write("theirs", to: ".claude/skills/bullpen/SKILL.md")
        let before = try everything()
        #expect(guide.state(of: .claudeCode) == .foreign)
        #expect(throws: ServiceAgent.Failure.self) { try guide.turnOn(.claudeCode) }
        #expect(throws: ServiceAgent.Failure.self) { try guide.turnOff(.claudeCode, removingEdited: true) }
        #expect(try everything() == before)
    }

    @Test("The same text that somebody else put there stays, also behind a link to their own files")
    func byHand() throws {
        try write(AgentGuide.text, to: "checkout/skills/bullpen/SKILL.md")
        try FileManager.default.createDirectory(
            at: user.appending(path: ".claude/skills"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: user.appending(path: ".claude/skills/bullpen"),
            withDestinationURL: user.appending(path: "checkout/skills/bullpen"))
        let before = try everything()
        #expect(guide.state(of: .claudeCode) == .byHand)
        try guide.turnOn(.claudeCode)
        #expect(!guide.hasAdded(.claudeCode))
        #expect(throws: ServiceAgent.Failure.self) { try guide.turnOff(.claudeCode, removingEdited: true) }
        #expect(try everything() == before)
    }

    @Test("Without the file, turning it off still removes the folders that were made for it")
    func deleted() throws {
        try guide.turnOn(.codex)
        try FileManager.default.removeItem(at: guide.file(for: .codex))
        #expect(guide.state(of: .codex) == .off && guide.hasAdded(.codex))
        try guide.turnOff(.codex)
        #expect(try everything().isEmpty && !guide.hasAdded(.codex))
    }

    @Test("A guide that can't be added leaves nothing behind")
    func failure() throws {
        try write("a file, not a folder", to: ".agents")
        let before = try everything()
        #expect(throws: (any Error).self) { try guide.turnOn(.codex) }
        #expect(try everything() == before)
        #expect(!guide.hasAdded(.codex))
    }

    /// As if another version with another text had added it.
    private func turnOnOlder(_ agent: AgentGuide.Agent) throws {
        try guide.turnOn(agent)
        let record = root.appending(path: "home").appending(path: AgentGuide.recordName)
        try "older".write(to: guide.file(for: agent), atomically: true, encoding: .utf8)
        var saved = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: [String: Any]])
        saved[agent.rawValue]?["digests"] = [Self.digest("older")]
        try JSONSerialization.data(withJSONObject: saved).write(to: record)
    }

    @Test("One from another version is brought up to date")
    func outdated() throws {
        try turnOnOlder(.codex)
        #expect(guide.state(of: .codex) == .outdated)
        try guide.turnOn(.codex)
        #expect(guide.state(of: .codex) == .on)
        try guide.turnOff(.codex)
        #expect(try everything().isEmpty)
    }

    @Test("Updating brings only outdated guides up to date", arguments: AgentGuide.Agent.allCases)
    func updateOutdated(_ agent: AgentGuide.Agent) throws {
        #expect(guide.updateOutdated().isEmpty)
        #expect(try everything().isEmpty, "nobody turned one on")
        try turnOnOlder(agent)
        #expect(guide.updateOutdated() == [agent])
        #expect(guide.state(of: agent) == .on)
        #expect(guide.updateOutdated().isEmpty)
        try guide.turnOff(agent)
        #expect(try everything().isEmpty)
    }

    @Test("Updating leaves a guide with changes as it is, even if it is from another version")
    func updateLeavesEdited() throws {
        try guide.turnOn(.codex)
        try write("mine", to: ".agents/skills/bullpen/SKILL.md")
        #expect(guide.state(of: .codex) == .edited && !guide.isFromAnotherVersion(.codex))
        try turnOnOlder(.claudeCode)
        #expect(guide.isFromAnotherVersion(.claudeCode))
        try write("older, and mine", to: ".claude/skills/bullpen/SKILL.md")
        #expect(guide.state(of: .claudeCode) == .edited && guide.isFromAnotherVersion(.claudeCode))
        let before = try everything()
        #expect(guide.updateOutdated().isEmpty)
        #expect(try everything() == before)
    }

    @Test("Updating leaves guides alone that this Bullpen didn't write")
    func updateLeavesOthers() throws {
        try turnOnOlder(.claudeCode)
        try write(AgentGuide.text, to: ".agents/skills/bullpen/SKILL.md")
        let before = try everything()
        let second = AgentGuide(
            home: BullpenHome(environment: ["BULLPEN_HOME": root.appending(path: "second").path]), user: user)
        #expect(second.updateOutdated().isEmpty)
        #expect(try everything() == before)
        #expect(guide.updateOutdated() == [.claudeCode])
        #expect(guide.state(of: .codex) == .byHand)
    }

    @Test("Updating doesn't write through a link, or replace one", arguments: [true, false])
    func updateLeavesLinks(_ isFolder: Bool) throws {
        try turnOnOlder(.claudeCode)
        let file = guide.file(for: .claudeCode)
        let linked = isFolder ? file.deletingLastPathComponent() : file
        let elsewhere = root.appending(path: "elsewhere")
        try FileManager.default.moveItem(at: linked, to: elsewhere)
        // Without the slash at the end that a folder has.
        let path = linked.path.hasSuffix("/") ? String(linked.path.dropLast()) : linked.path
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: elsewhere.path)
        #expect(guide.state(of: .claudeCode) == .outdated && guide.updateOutdated().isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path) == elsewhere.path)
        #expect(try String(contentsOf: file, encoding: .utf8) == "older")
    }

    @Test("A guide that can't be written now is updated the next time")
    func updateFails() throws {
        try turnOnOlder(.codex)
        let folder = guide.file(for: .codex).deletingLastPathComponent().path
        chmod(folder, 0o500)
        defer { chmod(folder, 0o700) }
        #expect(guide.updateOutdated().isEmpty)
        #expect(guide.state(of: .codex) == .outdated)
        chmod(folder, 0o700)
        #expect(guide.updateOutdated() == [.codex])
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
