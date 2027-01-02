import Darwin
import Foundation

/// The folder with the small copies of images, held open so that nothing can take its place meanwhile. Nothing is
/// written or deleted through a link, and only regular files with Bullpen's names count as copies.
final class ImageFolder {
    struct Failure: Error, CustomStringConvertible {
        let code: Int32
        var description: String {
            [ELOOP, ENOTDIR].contains(code)
                ? "Bullpen's folder for images is a link or a file, so Bullpen leaves it alone. Move it away to keep images again"
                : "Bullpen's folder for images can't be used: \(String(cString: strerror(code)))"
        }
    }

    static func isCopy(_ name: String) -> Bool { name.wholeMatch(of: /job-\d+-\d+\.(?:jpg|png)/) != nil }

    private let folder: Int32

    /// - Returns: `nil` if there is no such folder, and it isn't to be made.
    init?(_ url: URL, making: Bool = false) throws {
        // With a slash at its end, macOS would follow a link.
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if making, mkdir(path, 0o700) != 0, errno != EEXIST { throw Failure(code: errno) }
        folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder < 0 else { return }
        guard errno == ENOENT else { throw Failure(code: errno) }
        return nil
    }
    deinit { if folder >= 0 { close(folder) } }

    /// The copies in it.
    func names() throws -> Set<String> {
        let list = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard list >= 0 else { throw Failure(code: errno) }
        guard let entries = fdopendir(list) else {
            let code = errno
            close(list)
            throw Failure(code: code)
        }
        defer { closedir(entries) }
        var names: Set<String> = []
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                // Half a list would look as if the other copies were gone.
                guard errno == 0 else { throw Failure(code: errno) }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if Self.isCopy(name), isFile(name) { names.insert(name) }
        }
    }

    /// - Returns: Whether the name was free. What has it already stays as it is.
    func add(_ data: Data, as name: String) throws -> Bool {
        let file = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            guard errno == EEXIST else { throw Failure(code: errno) }
            return false
        }
        defer { close(file) }
        do {
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
        } catch {
            unlinkat(folder, name, 0)
            throw error
        }
        return true
    }

    func delete(_ name: String) throws {
        guard Self.isCopy(name), isFile(name), unlinkat(folder, name, 0) != 0, errno != ENOENT else { return }
        throw Failure(code: errno)
    }

    private func isFile(_ name: String) -> Bool {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFREG
    }
}
