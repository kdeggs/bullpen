import Darwin
import Foundation

/// How this program was started, before it changed anything. A script gets exactly that.
struct Inherited: @unchecked Sendable {
    /// Signals the caller wants ignored, as `nohup` does with SIGHUP.
    let ignored: Set<Int32>
    let mask: sigset_t

    static let start: Inherited = {
        let ignored = (Int32(1)..<32).filter { number in
            var action = sigaction()
            return sigaction(number, nil, &action) == 0
                && unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == 1
        }
        var mask = sigset_t()
        pthread_sigmask(SIG_SETMASK, nil, &mask)
        return Inherited(ignored: Set(ignored), mask: mask)
    }()

    /// The words after `--` as bytes, because a file name doesn't have to be text.
    static func rawCommand() -> [UnsafeMutablePointer<CChar>] {
        let words = (0..<Int(CommandLine.argc)).compactMap { CommandLine.unsafeArgv[$0] }
        guard let dashes = words.firstIndex(where: { strcmp($0, "--") == 0 }) else { return [] }
        return Array(words[(dashes + 1)...])
    }
}

/// Whether a person in this very window can type to this program. One in the background must leave the window alone.
var isInForeground: Bool {
    isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == getpgrp()
}
