import ArgumentParser
import BullpenProtocol
import BullpenSetup
import Foundation

struct GuideCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guide", abstract: "Show how scripts and AI agents use Bullpen.",
        discussion: """
            The same text is the skill for Claude Code and Codex. To add it there:

              bullpen agents on codex
            """)
    @Flag(
        name: .long,
        help: "Print the whole skill file, including the part that tells an agent when to use it.")
    var skill = false

    func run() { Out.write(skill ? Self.file : Self.text, to: STDOUT_FILENO) }

    static let file = AgentGuide.text

    /// Without the header that only agents read.
    static var text: String {
        let parts = file.split(separator: "---\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return file }
        return String(parts[2].drop { $0.isNewline })
    }
}

struct AgentsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agents", abstract: "Show, install or remove agent guides.",
        discussion: """
            The guide tells an agent how to use Bullpen. It's one file in your home folder that new sessions can read, \
            and turning it off removes that file again.

              bullpen agents on claude-code
              bullpen agents off codex
            """, subcommands: [List.self, On.self, Off.self], defaultSubcommand: List.self)

    static var guide: AgentGuide { AgentGuide(home: Service.home, user: user) }
    /// Another home folder, so that tests leave the real one alone.
    private static var user: URL {
        ProcessInfo.processInfo.environment["BULLPEN_USER_FOLDER"].map { URL(filePath: $0) } ?? .homeDirectory
    }

    struct Entry: Codable, Sendable {
        var agent: String
        var title: String
        var state: AgentGuide.State
        var file: String
    }

    struct Entries: Codable, Sendable { var agents: [Entry] }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show which agent guides are installed.")
        @OptionGroup var common: Common
        func run() async throws {
            let entries = AgentGuide.Agent.allCases.map {
                Entry(
                    agent: $0.rawValue, title: $0.title, state: guide.state(of: $0),
                    file: guide.file(for: $0).path(percentEncoded: false))
            }
            if common.json { return try printJSON(Entries(agents: entries)) }
            let style = Style.usual()
            for entry in entries {
                let word = AgentsCommand.words(entry.state)
                Out.line(
                    "\(style.bold(entry.title.padded(14)))\(word.padded(34))\(style.dim(entry.file.tilde))")
            }
            Out.line("\n\(style.dim("Any other agent or script can run:  "))bullpen guide")
        }
    }

    struct On: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add the guide for an agent, or update it.")
        @Argument(help: "claude-code or codex.") var agent: AgentGuide.Agent
        @Flag(name: .long, help: "Add the guide without showing it and asking first.") var yes = false
        @Flag(name: .long, help: "Replace a guide that you wrote or changed.") var replace = false
        func run() async throws {
            let file = guide.file(for: agent).path(percentEncoded: false).tilde
            if !yes, ![.on, .byHand].contains(guide.state(of: agent)) {
                guard isatty(STDIN_FILENO) == 1 else {
                    throw ValidationError(
                        "This needs your confirmation. To add \(file) without asking, use --yes")
                }
                Out.line(AgentGuide.text)
                Out.write("Save this as \(file)? [y/N] ", to: STDOUT_FILENO)
                guard readLine()?.lowercased().hasPrefix("y") == true else {
                    return Out.line("Nothing was added.")
                }
            }
            do { try guide.turnOn(agent, replacing: replace) } catch let failure as ServiceAgent.Failure {
                throw Problem(
                    .notPossibleNow,
                    "\(failure.description)\nTo replace it:  bullpen agents on \(agent.rawValue) --replace")
            }
            Out.line(
                "\(Style.usual().good("New \(agent.title) sessions know Bullpen.")) \(Style.usual().dim(file))"
            )
        }
    }

    struct Off: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove the guide for an agent.")
        @Argument(help: "claude-code or codex.") var agent: AgentGuide.Agent
        @Flag(name: .long, help: "Remove the guide even if you've changed it.") var evenEdited = false
        func run() async throws {
            let wasThere = guide.state(of: agent) != .off
            // Exit code 3 is only for a service that can't be reached.
            do { try guide.turnOff(agent, removingEdited: evenEdited) } catch let failure
                as ServiceAgent.Failure
            {
                throw Problem(.notPossibleNow, failure.description)
            }
            Out.line(wasThere ? "The guide for \(agent.title) is removed." : "\(agent.title) had no guide.")
        }
    }

    static func words(_ state: AgentGuide.State) -> String {
        switch state {
        case .off: "off"
        case .on: "on"
        case .byHand: "on, added by hand"
        case .outdated: "on, from another version"
        case .edited: "on, and changed by you"
        case .foreign: "there is one, not from Bullpen"
        }
    }
}

extension AgentGuide.Agent: ExpressibleByArgument {}
