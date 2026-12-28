import Darwin
import Foundation

/// A program that Bullpen started before its service was restarted. macOS no longer tells the service when it ends.
public enum LeftOverProgram {
    /// Ends the program and its group: politely first, then less so. Returns when they are gone.
    ///
    /// Only for programs that Bullpen started itself, because they lead a group of their own. Anything else is left alone.
    public static func stop(_ program: ProcessIdentity, patience: Duration = .seconds(10)) async {
        for signal in [SIGINT, SIGTERM, SIGKILL] {
            // Looked up right before every signal, so it can't reach another program that got the same number.
            guard leadsItsGroup(program) else { break }
            killpg(program.pid, signal)
            let end = ContinuousClock.now + patience
            while isRunning(program), ContinuousClock.now < end {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The program itself, or what it left behind in its group. Until the Mac restarts, macOS gives no new process the
    /// number of a group that still has members.
    private static func isRunning(_ program: ProcessIdentity) -> Bool {
        if let now = ProcessTable.identity(of: program.pid) { return now == program }
        return program.session == ProcessIdentity.thisSession
            && ProcessGroup.hasOthers(than: program.pid)
    }

    private static func leadsItsGroup(_ program: ProcessIdentity) -> Bool {
        guard program.pid > 1, isRunning(program) else { return false }
        return ProcessTable.identity(of: program.pid) == nil || getpgid(program.pid) == program.pid
    }
}
