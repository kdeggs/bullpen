import Foundation

/// The programs as `make install` puts them: `bin/bullpen`, and `libexec/bullpen` with the service and what it brings.
public struct InstalledPrograms: Hashable, Sendable {
    public let prefix: URL
    private var command: URL { prefix.appending(path: "bin/bullpen") }
    private var folder: URL { prefix.appending(path: "libexec/bullpen", directoryHint: .isDirectory) }

    /// Nil if the service program isn't in such a place, as in a build folder.
    public init?(service: String) {
        let program = URL(filePath: service).resolvingSymlinksInPath()
        guard Array(program.pathComponents.suffix(3)) == ["libexec", "bullpen", "bullpend"] else {
            return nil
        }
        prefix = program.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Deletes them. Other programs in the same folders stay. A program that is running can be deleted.
    public func remove() throws {
        let files = FileManager.default
        for program in [command, folder.appending(path: "bullpend"), folder.appending(path: "macmon")] {
            // An install that was interrupted leaves a copy with one of these endings.
            for ending in ["", ".new", ".sign", ".new.cstemp"] {
                let path = program.path(percentEncoded: false) + ending
                if files.fileExists(atPath: path) { try files.removeItem(atPath: path) }
            }
        }
        // Only if nothing else is in them.
        rmdir(folder.path(percentEncoded: false))
        rmdir(folder.deletingLastPathComponent().path(percentEncoded: false))
    }
}
