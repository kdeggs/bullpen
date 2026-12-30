import BullpenCore
import Foundation

/// A folder that teaches Bullpen to render with one more program, frame by frame. `docs/plugins.md` describes it.
///
/// The driver in it runs in place of the program, and speaks to `DriverWorker`.
public struct Plugin: Hashable, Sendable {
    /// Why a folder can't be used, as a sentence for whoever wrote it.
    public struct Problem: Error, Hashable, Sendable {
        public var sentence: String
        public init(_ sentence: String) { self.sentence = sentence }
    }

    /// The newest `format` that this version of Bullpen reads.
    public static let newestFormat = 1
    public static let fileName = "plugin.json"

    public let folder: URL
    public let name: String
    public let version: String
    /// The command names it takes, in lowercase.
    public let programs: [String]
    /// Whether its jobs usually need the GPU.
    public let usesGPU: Bool
    private let driver: [String]

    /// Reads the folder, and looks whether everything that `plugin.json` names is there.
    public init(folder: URL) throws(Problem) {
        let file = folder.appending(path: Self.fileName).path(percentEncoded: false)
        var info = stat()
        guard stat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Problem(
                "There is no \(Self.fileName) in \(folder.lastPathComponent), so it isn't a plug-in")
        }
        guard info.st_size <= 1 << 20, let data = FileManager.default.contents(atPath: file) else {
            throw Problem("\(Self.fileName) can't be read")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
            let entries = object as? [String: Any]
        else {
            throw Problem("\(Self.fileName) isn't valid JSON, or not one object in braces")
        }
        // First, because everything else may look different in another one.
        guard let format = Self.number(entries["format"]), format > 0 else {
            throw Self.wrong("format", in: entries, "the number \(Self.newestFormat)")
        }
        guard format <= Self.newestFormat else {
            throw Problem(
                "This plug-in uses format \(format), and this version of Bullpen reads up to \(Self.newestFormat). "
                    + "Update Bullpen to use it")
        }
        self.folder = folder
        name = try Self.name(in: entries)
        guard let version = entries["version"] as? String, Self.isLine(version, atMost: 50) else {
            throw Self.wrong("version", in: entries, "text such as \"1.0\"")
        }
        self.version = version
        programs = try Self.programs(in: entries)
        if let value = entries["gpu"] {
            guard let isGPU = Self.onOrOff(value) else {
                throw Self.wrong("gpu", in: entries, "true or false")
            }
            usesGPU = isGPU
        } else {
            // Careful, like for any other command.
            usesGPU = true
        }
        driver = try Self.driver(in: entries, folder)
    }

    /// Whether the program in this command is one of its own.
    public func takes(_ command: [String]) -> Bool {
        Self.program(of: command).map(programs.contains) ?? false
    }

    /// The driver, followed by the whole command it stands in for.
    public func driven(_ command: [String]) -> [String] { driver + command }

    /// The last part of the path, in lowercase.
    public static func program(of command: [String]) -> String? {
        command.first?.split(separator: "/").last?.lowercased()
    }

    /// Names of programs that Bullpen handles itself.
    static func isTaken(_ program: String) -> Bool {
        let name = program.lowercased()
        return ["blender", "ffmpeg", "bullpen", "bullpend"].contains(name) || name.hasPrefix("blender-")
            || name.hasPrefix("ffmpeg-")
    }

    /// Names that stand in front of all kinds of commands. A plug-in would take every one of them.
    static func isGeneral(_ program: String) -> Bool {
        let name = program.lowercased()
        let known: Set = [
            "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish", "env", "sudo", "nice", "nohup", "time",
            "timeout",
            "gtimeout", "command", "exec", "arch", "xargs", "ssh", "git", "docker", "podman", "deno", "bun",
            "lua", "tclsh",
            "cp", "mv", "rm", "cat", "echo", "test", "curl", "rsync", "awk", "sed", "find", "xcrun",
            "taskpolicy", "conda", "mamba", "poetry", "pipx",
            "caffeinate", "open", "make", "perl", "ruby", "node", "npx", "npm", "uv", "uvx", "swift", "java",
            "php",
            "osascript",
        ]
        return known.contains(name) || name.wholeMatch(of: /(python|pypy)w?([\d.\-].*)?/) != nil
    }

    // MARK: Reading

    private static func name(in entries: [String: Any]) throws(Problem) -> String {
        guard let name = entries["name"] as? String, isLine(name, atMost: 50), !name.hasPrefix("."),
            name.allSatisfy({ $0.isLetter || $0.isNumber || " -_.+".contains($0) })
        else {
            throw wrong(
                "name", in: entries,
                "text of up to 50 letters, numbers, spaces and - _ . +, without a dot at the start")
        }
        guard !isTaken(name) else { throw Problem("A plug-in can't be called \(name). Choose another name") }
        return name
    }

    private static func programs(in entries: [String: Any]) throws(Problem) -> [String] {
        guard let programs = entries["programs"] as? [String], !programs.isEmpty,
            programs.allSatisfy({ isLine($0, atMost: 100) && !$0.contains("/") })
        else {
            throw wrong(
                "programs", in: entries, "a list of command names without folders, such as [\"sampler\"]")
        }
        for program in programs where isTaken(program) {
            throw Problem("A plug-in can't take \(program). Bullpen handles that program itself")
        }
        for program in programs where isGeneral(program) {
            throw Problem(
                "A plug-in can't take \(program), because all kinds of commands begin with it. Choose a name of its own"
            )
        }
        return programs.map { $0.lowercased() }
    }

    /// Words that begin with `./` are files of the plug-in. All others stay as they are.
    private static func driver(in entries: [String: Any], _ folder: URL) throws(Problem) -> [String] {
        guard let words = entries["driver"] as? [String], let program = words.first, !program.isEmpty,
            program.hasPrefix("./") || program.hasPrefix("/") || !program.contains("/"),
            !words.contains(where: { $0.contains("\0") })
        else {
            throw wrong(
                "driver", in: entries,
                "a command as a list of words, such as [\"./driver.py\"]. Files of the plug-in begin with ./")
        }
        var found: [String] = []
        for (place, word) in words.enumerated() {
            guard word.hasPrefix("./") else {
                found.append(word)
                continue
            }
            guard !word.split(separator: "/").contains("..") else {
                throw Problem("driver names \(word), which leads out of the plug-in's folder")
            }
            let path = folder.appending(path: String(word.dropFirst(2))).path(percentEncoded: false)
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw Problem("driver names \(word), and there is no such file in the plug-in's folder")
            }
            if place == 0, access(path, X_OK) != 0 {
                throw Problem("\(word) can't be run. To allow it:  chmod +x \(word)")
            }
            found.append(path)
        }
        return found
    }

    private static func wrong(_ key: String, in entries: [String: Any], _ wanted: String) -> Problem {
        Problem(
            entries[key] == nil
                ? "\(fileName) has no \(key). It takes \(wanted)"
                : "\(key) in \(fileName) has a wrong value. It takes \(wanted)")
    }

    private static func isLine(_ text: String, atMost length: Int) -> Bool {
        1...length ~= text.count && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            && !text.contains(where: \.isNewline)
    }

    /// JSON's own `true` is a number too, as far as Foundation is concerned.
    private static func onOrOff(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
    private static func number(_ value: Any?) -> Int? {
        guard let value, onOrOff(value) == nil, let number = value as? Double else { return nil }
        return Int(exactly: number)
    }
}
