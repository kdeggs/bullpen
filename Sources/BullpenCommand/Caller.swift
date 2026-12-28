import BullpenMac
import BullpenProtocol
import Darwin
import Foundation

/// Who runs the command: a person, an agent or a script.
///
/// Agents say so in the variables they set. Going by those prevents mistakes. It isn't a security barrier.
enum Caller {
    static func sender(
        as name: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
        folder: String = FileManager.default.currentDirectoryPath,
        isTerminal: Bool = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO].contains { isatty($0) == 1 }
    ) -> Sender {
        let project = project(of: folder)
        let agent = agent(in: environment)
        if let name = name ?? environment["BULLPEN_AS"], !name.isEmpty {
            return Sender(name: name, project: project, session: agent?.session)
        }
        if let agent { return Sender(name: agent.name, project: project, session: agent.session) }
        return isTerminal
            ? Sender(name: "You", project: project, isPerson: true) : Sender(name: "Script", project: project)
    }

    /// One agent can start another, and then the variables of both are set. The nearer one runs the command.
    static func agent(
        in environment: [String: String], startedBy: () -> String? = nearestAgent
    ) -> (name: String, session: String?)? {
        let claude = ("Claude Code", environment["CLAUDE_CODE_SESSION_ID"])
        // Codex doesn't document these. If they go away, `--as Codex` still works.
        let codex = ("Codex", environment["CODEX_THREAD_ID"])
        let isCodex = environment["CODEX_THREAD_ID"] != nil || environment["CODEX_SANDBOX"] != nil
        switch (environment["CLAUDECODE"] == "1", isCodex) {
        case (true, true): return startedBy() == claude.0 ? claude : codex
        case (true, false): return claude
        case (false, true): return codex
        case (false, false): return nil
        }
    }

    /// The agent closest above this command. Nil if a sandbox hides the programs above it.
    static func nearestAgent() -> String? {
        ProcessTable.readAncestors(of: getpid()).lazy.compactMap(agent(running:)).first
    }

    static func agent(running program: RunningProcess) -> String? {
        for path in [program.executable].compactMap(\.self) + (program.arguments ?? []).prefix(2) {
            let parts = path.split(separator: "/")
            // Its download is named after the kind of Mac.
            if parts.last == "codex" || parts.last?.hasPrefix("codex-aarch64") == true { return "Codex" }
            // The program can also be named after its version, inside a folder of this name. A sandbox may leave only
            // the version.
            if parts.last == "claude" || path.contains("/claude/versions/")
                || path.wholeMatch(of: /\d+\.\d+\.\d+/) != nil
            {
                return "Claude Code"
            }
        }
        return nil
    }

    /// The Git repository a folder is in, or the folder itself.
    static func project(of folder: String) -> String {
        var url = URL(filePath: folder).standardizedFileURL
        while url.pathComponents.count > 1 {
            if FileManager.default.fileExists(atPath: url.appending(path: ".git").path(percentEncoded: false))
            {
                let path = url.path(percentEncoded: false)
                return path.hasSuffix("/") ? String(path.dropLast()) : path
            }
            url.deleteLastPathComponent()
        }
        return folder
    }
}
