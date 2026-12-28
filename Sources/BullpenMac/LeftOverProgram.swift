import Darwin
import Foundation

/// A program that Bullpen started before its service was restarted. macOS no longer tells the service when it ends.
public enum LeftOverProgram {
    /// Ends the program and its group: politely first, then less so. Returns when it is gone.
    ///
    /// Only for programs that Bullpen started itself, because they lead a group of their own. Anything else is left alone.
    public static func stop(_ program: ProcessIdentity, patience: Duration = .seconds(10)) async {
        for signal in [SIGINT, SIGTERM, SIGKILL] {
            // Looked up right before every signal, so it can't reach another program that got the same number.
            guard isLeader(program) else { break }
            killpg(program.pid, signal)
            let end = ContinuousClock.now + patience
            while isRunning(program), ContinuousClock.now < end {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// A process that is just ending has no group any more, and isn't gone yet.
    private static func isRunning(_ program: ProcessIdentity) -> Bool {
        ProcessTable.identity(of: program.pid) == program
    }

    private static func isLeader(_ program: ProcessIdentity) -> Bool {
        program.pid > 1 && isRunning(program) && getpgid(program.pid) == program.pid
    }
}
