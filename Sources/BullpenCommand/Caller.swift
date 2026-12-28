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

    static func agent(in environment: [String: String]) -> (name: String, session: String?)? {
        if environment["CLAUDECODE"] == "1" { return ("Claude Code", environment["CLAUDE_CODE_SESSION_ID"]) }
        // Codex doesn't document these. If they go away, `--as Codex` still works.
        if environment["CODEX_THREAD_ID"] != nil || environment["CODEX_SANDBOX"] != nil {
            return ("Codex", environment["CODEX_THREAD_ID"])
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
