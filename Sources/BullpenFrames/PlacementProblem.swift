/// Why finished files couldn't be moved into the output folder. Nothing is lost in any of these cases.
public enum PlacementProblem: Error, Hashable, Sendable, CustomStringConvertible {
    /// These files are already in the output folder, and nobody asked to replace them.
    case exists([String])
    /// A staged file didn't pass its check. It stays in the staging folder.
    case notWhole(FrameProblem)
    /// The render program left no files in the staging folder.
    case nothingStaged(String)
    /// A crash interrupted an earlier move with this name. `FramePlacer.recover` finishes it.
    case interrupted(String)
    /// The name can't be used for a file or folder.
    case badName(String)
    /// Something other than a file or folder is in the way.
    case inTheWay(String)
    /// Bullpen's own record of a move can't be read, so its files are left alone.
    case unknownRecord(String)
    case system(file: String, code: Int32)

    /// Which files are there, as part of a sentence. Empty for anything else.
    public var there: String {
        guard case .exists(let files) = self else { return "" }
        return files.count == 1
            ? "\(files[0]) exists already"
            : "\(files.count) files with the same names exist already, starting with \(files[0])"
    }

    public var description: String {
        switch self {
        case .exists(let files):
            files.count == 1
                ? "\(files[0]) already exists. It was kept"
                : "\(files.count) files already exist, starting with \(files[0]). They were kept"
        case .notWhole(let problem): problem.description
        case .nothingStaged(let id): "The render program saved no file for \(id)"
        case .interrupted(let id): "Moving the files of \(id) was interrupted"
        case .badName(let name): "\"\(name)\" can't be used as a name"
        case .inTheWay(let name): "\(name) is in the way. It isn't an ordinary file"
        case .unknownRecord(let name): "\(name) can't be read. Its files were left where they are"
        case .system(let file, let code): "\(file) can't be moved or saved: \(systemReason(code))"
        }
    }
}
