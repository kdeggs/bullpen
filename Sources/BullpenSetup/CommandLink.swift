import Foundation

/// `bullpen` for Terminal, scripts and agents: a link to the command inside a downloaded app, so that both are always the
/// same version. It needs no administrator, and nothing but the link is ever added or removed.
public struct CommandLink: Sendable {
    public enum State: Hashable, Sendable {
        case off, on
        /// It leads to a copy of Bullpen in another place, or to one that was moved.
        case otherCopy
        /// The command of a copy that was built from source. It works just as well.
        case fromSource
        /// Another program has this name.
        case foreign
    }

    private let target: String
    private let user: URL
    public let file: URL
    /// Marks the folders that weren't there before, so that only those go away with the link.
    private static let mark = "dev.bullpen.made"

    /// - Parameter user: The home folder of the owner.
    public init(to release: InstalledRelease, user: URL = .homeDirectory) {
        target = release.command.path(percentEncoded: false)
        self.user = user
        file = user.appending(path: ".local/bin/bullpen")
    }

    private var path: String { file.path(percentEncoded: false) }
    private var folder: URL { file.deletingLastPathComponent() }

    public var state: State {
        guard (try? FileManager.default.attributesOfItem(atPath: path)) != nil else { return .off }
        guard let leadsTo = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
            let service = folder.appending(path: "../libexec/bullpen/bullpend").standardized
            return FileManager.default.fileExists(atPath: service.path(percentEncoded: false))
                ? .fromSource : .foreign
        }
        if leadsTo == target { return .on }
        return leadsTo.hasSuffix(".app/Contents/Helpers/bullpen") ? .otherCopy : .foreign
    }

    public func turnOn() throws {
        switch state {
        case .foreign:
            throw ServiceAgent.Failure(
                description: "There's already another program at \(path). Move it somewhere else first")
        case .fromSource: return
        case .off, .on, .otherCopy: break
        }
        for one in [folder.deletingLastPathComponent(), folder] {
            let path = one.path(percentEncoded: false)
            guard !FileManager.default.fileExists(atPath: path) else { continue }
            try FileManager.default.createDirectory(at: one, withIntermediateDirectories: true)
            setxattr(path, Self.mark, "", 0, 0, 0)
        }
        // In one step, so that a script never finds nothing there, and under a name that nobody else uses.
        let new = folder.appending(path: ".bullpen-\(UUID().uuidString)").path(percentEncoded: false)
        guard symlink(target, new) == 0, rename(new, path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(new)
            throw ServiceAgent.Failure(description: "The command can't be added at \(path): \(reason)")
        }
    }

    /// Takes the link away, also one to another copy, and the folders that were made for it if nothing else is in them.
    public func turnOff() throws {
        guard [.on, .otherCopy].contains(state) else { return }
        guard unlink(path) == 0 else {
            throw ServiceAgent.Failure(
                description: "The command can't be removed from \(path): \(String(cString: strerror(errno)))")
        }
        for one in [folder, folder.deletingLastPathComponent()] {
            let path = one.path(percentEncoded: false)
            guard getxattr(path, Self.mark, nil, 0, 0, 0) >= 0 else { return }
            rmdir(path)
        }
    }

    /// What somebody can run once in Terminal so that it finds the command. `nil` if it does already.
    ///
    /// Only the shell knows, because everybody can set it up differently. One that doesn't answer counts as one that
    /// doesn't find it: adding the folder twice does no harm.
    public func missingPath(
        shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh",
        patience: Duration = .seconds(5)
    ) async -> String? {
        let own = folder.path(percentEncoded: false)
        let places = await Self.path(of: shell, patience).map { $0.split(separator: ":").map(String.init) }
        if places?.contains(where: { $0 == own || $0 + "/" == own }) == true { return nil }
        switch (shell as NSString).lastPathComponent {
        case "fish": return "fish_add_path ~/.local/bin"
        case "bash":
            // Bash reads only the first of these files that is there.
            let names = [".bash_profile", ".bash_login", ".profile"]
            let there = names.first {
                FileManager.default.fileExists(atPath: user.appending(path: $0).path(percentEncoded: false))
            }
            return Self.line(for: "~/\(there ?? names[0])")
        default: return Self.line(for: "~/.zshrc")
        }
    }
    private static func line(for file: String) -> String {
        "echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> \(file)"
    }

    private static func path(of shell: String, _ patience: Duration) async -> String? {
        let mark = "bullpen-path:"
        // A file takes whatever a shell prints when it starts. A pipe could be full, or stay open for good.
        let place = URL.temporaryDirectory.appending(path: "bullpen-path-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: place) }
        guard FileManager.default.createFile(atPath: place.path(percentEncoded: false), contents: nil),
            let output = try? FileHandle(forWritingTo: place)
        else { return nil }
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(filePath: shell)
        // As in a new Terminal window, where it reads all of its own files.
        process.arguments = ["-l", "-i", "-c", "echo; echo \"\(mark)$PATH\""]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { (over: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in over.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                return over.resume()
            }
            // An interactive shell doesn't listen to a polite request.
            let id = process.processIdentifier
            Task {
                try? await Task.sleep(for: patience)
                if process.isRunning { kill(id, SIGKILL) }
            }
        }
        let text = (try? Data(contentsOf: place)).map { String(decoding: $0, as: UTF8.self) }
        return text?.split(separator: "\n").last { $0.hasPrefix(mark) }.map {
            String($0.dropFirst(mark.count))
        }
    }
}
