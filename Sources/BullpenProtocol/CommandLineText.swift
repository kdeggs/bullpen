import Foundation

/// Commands as people type them.
public enum CommandLineText {
    /// The words as one line that a shell reads back as the same words.
    public static func quoted(_ command: [String]) -> String {
        command.map { word in
            // A shell writes `{a,b}` out as two words, and looks up a program for `=name`.
            let isWrittenOut = word.contains("{") && (word.contains(",") || word.contains(".."))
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
        var words: [String] = []
        var word: String?
        var quote: Character?
        /// Since an open brace that isn't quoted.
        var brace: String?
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
            case (nil, _) where sign.isWhitespace:
                if let done = word { words.append(done) }
                (word, brace) = (nil, nil)
            case (nil, "=") where word == nil: throw .needsShell(sign)
            case (nil, ",") where brace != nil, (nil, ".") where brace?.last == ".":
                throw .needsShell("{")
            case (nil, _) where "|&;<>()$`*?[#".contains(sign): throw .needsShell(sign)
            case (nil, "~")
            where word == nil && (rest.isEmpty || rest.first == "/" || rest.first!.isWhitespace):
                word = NSHomeDirectory()
            case (nil, _):
                word = (word ?? "") + String(sign)
                brace = sign == "{" ? "" : sign == "}" ? nil : brace.map { $0 + String(sign) }
            }
        }
        guard quote == nil else { throw .openQuote }
        return words + (word.map { [$0] } ?? [])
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
