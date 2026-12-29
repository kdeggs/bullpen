import Foundation

/// Commands as people type them.
public enum CommandLineText {
    /// The words as one line that a shell reads back as the same words.
    public static func quoted(_ command: [String]) -> String {
        command.map { word in
            // A shell writes `{a,b}` out as two words, and looks up a program for `=name`.
            let braces = word.filter { "{}".contains($0) }
            let isWrittenOut =
                !braces.isEmpty
                && (word.contains(",") || word.contains("..")
                    || braces != String(repeating: "{}", count: braces.count / 2))
            let isPlain =
                !word.isEmpty && !isWrittenOut && !word.hasPrefix("=")
                && word.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:,+@%{}".contains($0) }
            return isPlain ? word : "'" + word.replacing("'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    public enum Problem: Error, Hashable, Sendable {
        case openQuote
        /// Something only a shell understands, such as a pipe or a pattern.
        case needsShell(Character)

        public var sentence: String {
            switch self {
            case .openQuote: "A quotation mark isn't closed"
            case .needsShell(let sign): "Only a shell understands \"\(sign)\". Put the command into a script"
            }
        }
    }

    /// Splits a line into words with the quotation rules of a shell. It runs nothing, and refuses what only a shell can do
    /// instead of passing it on as text.
    public static func words(_ line: String) throws(Problem) -> [String] {
        /// Unlike a space that doesn't break, which is part of a word.
        func isSpace(_ sign: Character) -> Bool { [" ", "\t", "\n", "\r", "\r\n"].contains(sign) }
        var words: [String] = []
        var word: String?
        var quote: Character?
        /// Open braces that aren't quoted.
        var braces = 0
        var rest = line[...]
        while let sign = rest.popFirst() {
            switch (quote, sign) {
            case ("'", "'"), ("\"", "\""): quote = nil
            case ("'", _): word = (word ?? "") + String(sign)
            case ("\"", "\\"):
                guard let next = rest.popFirst() else { throw .openQuote }
                if next.isNewline { continue }
                word = (word ?? "") + ("\\\"$`".contains(next) ? String(next) : "\\" + String(next))
            case (_?, "$"), (_?, "`"): throw .needsShell(sign)
            case (_?, _): word = (word ?? "") + String(sign)
            case (nil, "'"), (nil, "\""): (quote, word) = (sign, word ?? "")
            case (nil, "\\"):
                guard let next = rest.popFirst() else { throw .openQuote }
                // One command over several lines.
                if !next.isNewline { word = (word ?? "") + String(next) }
            case (nil, _)
            where sign.isNewline && !(words.isEmpty && word == nil) && !rest.allSatisfy(\.isWhitespace):
                throw .needsShell("\u{21B5}")
            case (nil, _) where isSpace(sign):
                if let done = word { words.append(done) }
                guard braces == 0 else { throw .needsShell("{") }
                word = nil
            case (nil, "=") where word == nil: throw .needsShell(sign)
            case (nil, ",") where braces > 0, (nil, ".") where braces > 0 && rest.first == ".":
                throw .needsShell("{")
            case (nil, "}") where braces == 0: throw .needsShell(sign)
            case (nil, _) where "|&;<>()$`*?[#".contains(sign): throw .needsShell(sign)
            case (nil, "~")
            where word == nil && (rest.isEmpty || rest.first == "/" || isSpace(rest.first!)):
                word = NSHomeDirectory()
            // Another account.
            case (nil, "~") where word == nil: throw .needsShell(sign)
            case (nil, _):
                word = (word ?? "") + String(sign)
                braces += sign == "{" ? 1 : sign == "}" ? -1 : 0
            }
        }
        guard quote == nil else { throw .openQuote }
        guard braces == 0 else { throw .needsShell("{") }
        return words + (word.map { [$0] } ?? [])
    }

    /// Whether these words let Blender render frames, which Bullpen can then split and count.
    public static func isBlenderRender(_ words: [String]) -> Bool {
        guard let name = words.first?.split(separator: "/").last?.lowercased(),
            name == "blender" || name.hasPrefix("blender-")
        else { return false }
        // What comes after two dashes belongs to a script.
        return words.prefix { $0 != "--" }.contains {
            ["-a", "--render-anim", "-f", "--render-frame"].contains($0)
        }
    }

    /// Blender for Mac is an app and usually not in the `PATH`, so `blender` alone finds it in Applications too.
    public static func found(
        _ command: [String], path: String,
        applications: [String] = ["/Applications", NSHomeDirectory() + "/Applications"]
    ) -> [String] {
        let files = FileManager.default
        guard command.first == "blender",
            !path.split(separator: ":").contains(where: { files.isExecutableFile(atPath: "\($0)/blender") }),
            let app = applications.map({ $0 + "/Blender.app/Contents/MacOS/Blender" })
                .first(where: files.isExecutableFile)
        else { return command }
        return [app] + command.dropFirst()
    }
}
