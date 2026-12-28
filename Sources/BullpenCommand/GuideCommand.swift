import ArgumentParser
import Foundation

struct GuideCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guide", abstract: "Show how scripts and AI agents use Bullpen.",
        discussion: """
            The same text is the skill for Claude Code and Codex. To install it by hand, save the output of
            bullpen guide --skill  as SKILL.md in one of these folders:

              ~/.claude/skills/bullpen/
              ~/.agents/skills/bullpen/
            """)
    @Flag(name: .long, help: "Print the whole skill file, with the part that tells an agent when to use it.")
    var skill = false

    func run() { Out.write(skill ? Self.file : Self.text, to: STDOUT_FILENO) }

    static let file = String(decoding: PackageResources.SKILL_md, as: UTF8.self)

    /// Without the header that only agents read.
    static var text: String {
        let parts = file.split(separator: "---\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return file }
        return String(parts[2].drop { $0.isNewline })
    }
}
