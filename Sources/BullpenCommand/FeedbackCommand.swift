import ArgumentParser
import BullpenProtocol
import Foundation

struct FeedbackCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "feedback",
        abstract: "Save a draft about something that's missing. This doesn't post anything.",
        discussion: """
            Without options, this lists the drafts. The owner of the Mac reads them and decides which ones to post.

              bullpen feedback --title "Read a frame list from a file" --tried "…" --missing "…" --instead "…"
              bullpen feedback 3
              bullpen feedback --open 3
            """)

    @Argument(help: "The number of a draft to show.") var draft: Int?
    @Option(name: .long, help: "What's missing, in a few words.") var title: String?
    @Option(name: .long, help: "What you were trying to do.") var tried: String?
    @Option(name: .long, help: "What was missing or got in the way.") var missing: String?
    @Option(name: .long, help: "What you did instead.") var instead: String?
    @Option(
        name: .long,
        help: "Open a draft as a prefilled GitHub issue in the browser. Check it for private details first.")
    var open: Int?
    @Option(name: .long, help: "Throw a draft away.") var discard: Int?
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func run() async throws {
        let box = Drafts(folder: Service.home.feedback)
        let style = Style.usual()
        if title != nil || tried != nil || missing != nil || instead != nil {
            guard let title, let tried, let missing else {
                throw ValidationError(
                    "A draft needs --title, --tried and --missing, so that someone can act on it")
            }
            guard [title, tried, missing, instead ?? ""].allSatisfy({ $0.count <= Redaction.longest }) else {
                throw ValidationError(
                    "Keep each part under \(Redaction.longest) characters, and put the most important things first"
                )
            }
            let project = Caller.project(of: FileManager.default.currentDirectoryPath)
            let clean = Redaction(project: project)
            let system = ProcessInfo.processInfo.operatingSystemVersion
            let saved = try box.add(
                Draft(
                    number: 0, title: clean(title), tried: clean(tried), missing: clean(missing),
                    instead: instead.map { clean($0) }, sender: who.sender.name,
                    versions:
                        "\(Self.publicName(of: who.sender)), Bullpen \(Bullpen.version), macOS \(system.majorVersion).\(system.minorVersion)",
                    at: Date()))
            if common.json { return try printJSON(saved) }
            Out.line("\(style.good("Saved draft \(saved.number).")) \(style.dim("Nothing was posted."))")
            let count = clean.count(in: [title, tried, missing, instead ?? ""])
            Out.line(
                "  \(style.dim("Removed".padded(10)))\(count == 0 ? "nothing" : count == 1 ? "1 private detail" : "\(count) private details")"
            )
            Out.line("\n\(saved.text(style, isShort: true))\n")
            Out.line("  \(style.dim("Next".padded(10)))The owner reads it and decides whether to post it")
            Out.line(
                "  \(style.dim("Note".padded(10)))Check it for private details that are left, or words that are missing. To delete it and start over:  bullpen feedback --discard \(saved.number)"
            )
        } else if let open {
            let draft = try box.find(open)
            let browser = Process()
            browser.executableURL = URL(filePath: "/usr/bin/open")
            browser.arguments = [try draft.issue().absoluteString]
            try browser.run()
            browser.waitUntilExit()
            guard browser.terminationStatus == 0 else {
                throw Problem(.notPossibleNow, "macOS couldn't open a browser")
            }
            Out.line("\(style.good("Opened in the browser")) as a prefilled GitHub issue.")
            Out.line(
                style.dim(
                    "Issues are public. Read it closely before you submit it, because names and paths can slip through."
                ))
            Out.line("\(style.dim("To throw the draft away:  "))bullpen feedback --discard \(open)")
        } else if let discard {
            try box.remove(discard)
            Out.line("Deleted draft \(discard).")
        } else if let draft {
            let draft = try box.find(draft)
            if common.json { return try printJSON(draft) }
            Out.line(draft.text(style))
        } else {
            let drafts = try box.all()
            if common.json { return try printJSON(["drafts": drafts]) }
            if drafts.isEmpty { return Out.line("No drafts.") }
            Out.line(
                "\(style.bold(drafts.count == 1 ? "1 draft" : "\(drafts.count) drafts"))   \(style.dim("on this Mac"))"
            )
            for draft in drafts {
                Out.line(
                    "  \(style.dim("\(draft.number)".padded(4)))\(draft.title.padded(40))\(style.dim("\(draft.sender), \(Reading.day(draft.at))"))"
                )
            }
        }
    }
}

extension FeedbackCommand {
    /// Only names that say nothing about a person. Anybody can call themselves anything with `--as`.
    static func publicName(of sender: Sender) -> String {
        ["Claude Code", "Codex", "Script"].contains(sender.name)
            ? sender.name : sender.isPerson == true ? "A person" : "Another agent"
    }
}

struct Draft: Codable, Hashable {
    var number: Int
    var title: String
    var tried: String
    var missing: String
    var instead: String?
    var sender: String
    var versions: String
    var at: Date

    func text(_ style: Style, isShort: Bool = false) -> String {
        var lines = ["\(style.bold(title))   \(style.dim("draft \(number)"))"]
        for (name, words) in [
            ("Tried", tried), ("Missing", missing), ("Instead", instead), ("Versions", versions),
        ] {
            if let words { lines.append("  \(style.dim(name.padded(10)))\(words)") }
        }
        if isShort { return lines.joined(separator: "\n") }
        lines += [
            "", "\(style.dim("Post it:    "))bullpen feedback --open \(number)",
            "\(style.dim("Discard it: "))bullpen feedback --discard \(number)",
        ]
        return lines.joined(separator: "\n")
    }

    /// The form for agent feedback, filled in. The person still has to submit it.
    func issue() throws -> URL {
        var parts = URLComponents(string: "https://github.com/kdeggs/bullpen/issues/new")
        parts?.queryItems = [
            .init(name: "template", value: "agent-feedback.yml"), .init(name: "title", value: title),
            .init(name: "tried", value: tried), .init(name: "missing", value: missing),
            .init(name: "instead", value: instead ?? ""), .init(name: "versions", value: versions),
        ]
        // A plus sign means a space in a form.
        let query = parts?.percentEncodedQuery?.replacing("+", with: "%2B")
        parts?.percentEncodedQuery = query
        guard let url = parts?.url else { throw Problem(.internalError, "The draft can't be opened") }
        return url
    }
}

/// Drafts are small files of their own, so they work without the service.
struct Drafts {
    let folder: URL

    func all() throws -> [Draft] {
        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            try? Wire.decoder.decode(Draft.self, from: Data(contentsOf: folder.appending(path: name)))
        }.sorted { $0.number > $1.number }
    }

    func add(_ draft: Draft) throws -> Draft {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var draft = draft
        draft.number = (try all().first?.number ?? 0) + 1
        while true {
            do {
                // Two agents may save one at the same moment.
                try Wire.encode(draft, isReadable: true).write(
                    to: file(draft.number), options: .withoutOverwriting)
                return draft
            } catch CocoaError.fileWriteFileExists { draft.number += 1 }
        }
    }

    func find(_ number: Int) throws -> Draft {
        guard let draft = try all().first(where: { $0.number == number }) else {
            throw Problem(.notPossibleNow, "There is no draft \(number)")
        }
        return draft
    }

    func remove(_ number: Int) throws {
        _ = try find(number)
        try FileManager.default.removeItem(at: file(number))
    }

    private func file(_ number: Int) -> URL { folder.appending(path: "\(number).json") }
}

/// Takes out what mustn't become public. An agent is told to leave it out, and this catches most of what it forgets. It
/// can't know every name, so a person still has to read the draft.
struct Redaction {
    private let rules: [(pattern: NSRegularExpression, word: String)]

    private static let programs =
        "blender|ffmpeg|ffprobe|python3?|node|ruby|bash|zsh|sh|curl|git|rsync|scp|ssh|cp|mv|rm"
    /// Folder names that say nothing, and would take these words out of every sentence.
    private static let everyday: Set<String> = [
        "app", "assets", "blender", "bullpen", "code", "desktop", "documents", "downloads", "film", "films",
        "frame", "frames",
        "home", "images", "movie", "movies", "output", "project", "projects", "queue", "render", "renders",
        "scene", "scenes",
        "script", "scripts", "shot", "shots", "src", "temp", "test", "tests", "tmp", "video", "videos",
        "work",
    ]
    /// More than anybody reads. It also keeps the search quick.
    static let longest = 4_000

    private static let files =
        "blend1?|c4d|hip(?:nc|lc)?|m[ab]|max|psd|psb|ai|aep|prproj|drp|nk|kra|obj|fbx|gltf|glb|usd[acz]?|abc|vdb|stl|ply"
        + "|mov|mp4|mkv|avi|webm|mxf|wav|aiff?|mp3|m4a|flac|png|exr|jpe?g|tiff?|tga|dpx|hdr|webp|gif|svg|pdf|txt|json|ya?ml"
        + "|csv|xml|log|zip|tar|gz|py|sh|js|rb|swift|toml|cfg|ini|plist"

    init(
        project: String, user: String = NSUserName(), fullName: String = NSFullUserName(),
        host: String = ProcessInfo.processInfo.hostName
    ) {
        // What contains other things comes first. Words have a longest length, so that no text takes long to search.
        let word = #"[^\s"'`,;:()/]"#
        let part = #"[^\n"'`,;:()/]{0,80}"#
        let file = #"\#(word){1,80}\.(?:\#(Self.files))\b"#
        // What only a command has: an option, a path, or a file.
        let sign = #"(?:--?[a-z]|~?/|\.{1,2}/|[^\s`]{1,80}/|\#(file))"#
        // The rest of a command goes up to the end of the sentence, or to a word that goes on with it.
        let rest =
            #"(?:[ \t]+(?!(?:and|but|then|it|which|because|so|when|while|after|before|failed|crashed|stopped)\b)[^\s`]{1,99}(?<![.,;:]))*(?:[ \t]+(?!(?:and|but|then|it|which)\b)[^\s`]{1,99}(?=[.,;:](?:\s|$)))?"#
        var rules: [(pattern: String, word: String, isExact: Bool)] = [
            (#"[^\s/]{200,}"#, "[long text]", false),
            (#"`(?!bullpen\b|[\w.-]{1,80}`)[^`\n]{1,500}`"#, "[command]", false),
            // How Bullpen was called is worth knowing. What it was to run, and names in there, aren't.
            (
                #"\b(bullpen[ \t]+[a-z]{2,12}[^\n`]{0,200}?[ \t]--[ \t]+)[^\s`]{1,200}\#(rest)"#,
                "$1[command]", false
            ),
            (#"(--(?:name|note|as)[ \t=]+)(?:"[^"\n]*"|'[^'\n]*'|[^\s`]+)"#, "$1[name]", false),
            (
                #"\b(?:\#(Self.programs))(?:[ \t]+[a-z]{1,12}){0,2}[ \t]+(?=\#(sign))[^\s`]{1,200}(?:(?<=[.,;:])|\#(rest))"#,
                "[command]", false
            ),
            (#"[A-Z0-9._%+-]{1,64}@[A-Z0-9.-]{1,99}\.[A-Z]{2,}"#, "[address]", false),
            (#"\b[a-z][a-z0-9+.-]{0,20}://[^\s"'`<>]+"#, "[address]", false),
            (#"\b[A-Z][A-Z0-9_]{2,40}=(?:"[^"]*"|'[^']*'|\S+)"#, "[variable]", true),
            (#"\bbearer\s+[\w.~+/=-]{6,}"#, "[key]", false),
            (#"\b[\w-]{0,40}(?:key|token|secret|password|passwd)\s?=\s?\S+"#, "[variable]", false),
            (
                #"\b(?:password|passwd)\s?:\s?\S+|\b[\w-]{0,40}(?:key|token|secret)\s?:\s?(?=[^\s]*\d)\S+"#,
                "[variable]", false
            ),
            // From the root, the home folder or here. Folders may have spaces, and so may a file with a known ending, or a
            // last folder whose words start with capitals.
            (
                #"(?<![\w/])(?:~|\.{1,2})?/(?:\#(part)/)*+(?:\#(part)?\.(?:\#(Self.files))\b|\#(word){0,80}[^\s"'`,;:().](?-i:(?:[ ][A-Z][\w-]{0,40})*)|)"#,
                "[path]", false
            ),
            // Two slashes and something that nobody writes in a sentence, or one beside it. "and/or" and "1/2" are neither.
            (#"(?=[^\s]{0,200}[_\d.]\w)\#(word){1,80}(?:/\#(word){1,80}){2,}"#, "[path]", false),
            (
                #"(?=\#(word){0,80}/)(?=[^\s]{0,160}(?:_|[a-z]\d|\.[a-z]))\#(word){1,80}/\#(word){1,80}"#,
                "[path]", false
            ),
            (file, "[file]", false),
            (#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, "[address]", false),
            (#"\b[\w-]{1,64}\.(?:local|lan|home|internal)\b"#, "[computer]", false),
            // Keys look like nothing else: a known start, or a long run of letters and digits.
            (#"\b(?:sk|pk|rk|ghp|gho|ghs|github_pat|xox[a-z]|AKIA|glpat)[-_A-Z0-9]{8,}"#, "[key]", false),
            (#"\b(?=[A-Z_-]{0,199}\d)(?=[0-9_-]{0,199}[A-Z])[A-Z0-9_-]{24,199}\b"#, "[key]", false),
        ]
        let name = project.split(separator: "/").last.map(String.init) ?? ""
        if !Self.everyday.contains(name.lowercased()) {
            rules += Self.names(name).map { ($0, "[project]", false) }
        }
        rules += Self.names(fullName).map { ($0, "[name]", false) }
        rules += Self.names(user).map { ($0, "[name]", false) }
        rules += Self.names(host.split(separator: ".").first.map(String.init) ?? "").map {
            ($0, "[computer]", false)
        }
        // One part of a name can be an everyday word, so it only counts when it is written like a name.
        for part in fullName.split(separator: " ") where part.count > 2 {
            let safe = NSRegularExpression.escapedPattern(for: String(part))
            rules.append((#"(?<![A-Za-z0-9])\#(safe)(?![a-rt-z0-9])"#, "[name]", true))
        }
        self.rules = rules.compactMap { pattern, word, isExact in
            (try? NSRegularExpression(pattern: pattern, options: isExact ? [] : .caseInsensitive)).map {
                ($0, word)
            }
        }
    }

    /// A name in every way it gets written: `Night Bus`, `night_bus`, `NightBus` and `night-bus-v2`.
    private static func names(_ name: String) -> [String] {
        let words = name.matches(of: /[A-Z]+(?![a-z])|[A-Z]?[a-z]+|\d+|[^\sA-Za-z0-9_\-.]+/).map {
            NSRegularExpression.escapedPattern(for: String($0.0))
        }
        guard words.joined().count > 2 else { return [] }
        return [
            #"(?<![A-Za-z0-9])\#(words.joined(separator: #"[\s_.\-]*"#))(?![A-Za-z0-9])(?:[_\-][A-Za-z0-9_\-]+)?"#
        ]
    }

    func callAsFunction(_ text: String) -> String { clean(text).text }

    func count(in texts: [String]) -> Int { texts.reduce(0) { $0 + clean($1).found } }

    private func clean(_ text: String) -> (text: String, found: Int) {
        rules.reduce(into: (text, 0)) { result, rule in
            let text = NSMutableString(string: result.0)
            result.1 += rule.pattern.replaceMatches(
                in: text, range: NSRange(location: 0, length: text.length), withTemplate: rule.word)
            result.0 = text as String
        }
    }
}
