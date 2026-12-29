import Foundation

extension FramePlacer {
    /// Removes `.bullpen` from the output folder, unless there are frames in it or somebody else uses it.
    ///
    /// - Parameter isOwn: Whether the staging folder with this name belongs to the queue that goes away. Another queue
    ///   may render into the same output folder.
    /// - Returns: Whether it is gone.
    public func removeHiddenFolder(clearing isOwn: (String) -> Bool) throws -> Bool {
        let hidden = HiddenFolder(output: output)
        guard try moves.look(hidden.root) != nil else { return true }
        // Saved in full, only never moved into place.
        let finished = Set(try finished(since: .distantPast))
        _ = try recover { isOwn($0) && !finished.contains($0) }
        return try hidden.withLock {
            try moves.removeEmptyFolders(hidden.replaced)
            guard try moves.names(in: hidden.staging).isEmpty, try moves.names(in: hidden.moving).isEmpty,
                try moves.look(hidden.replaced) == nil,
                try moves.files(under: hidden.root).allSatisfy({ $0 == "lock" })
            else { return false }
            try moves.delete(hidden.root)
            return true
        }
    }
}
