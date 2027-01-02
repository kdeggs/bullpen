import BullpenProtocol
import BullpenSetup
import Foundation
import Testing

@testable import BullpenScreens

/// Installs nothing.
struct PretendSetup: SettingUp {
    var hasPrograms = true
    var isInstalled = false
    var obstacle: String?
    var command: CommandLink?
    var problem: String?
    /// Goes on once this ends.
    var room: (@Sendable () async throws -> Void)?

    func start() async throws {
        if let problem { throw ServiceAgent.Failure(description: problem) }
    }
    func connect(_ change: @escaping @Sendable ([String]) -> Void) async throws {
        change(["Opening shot to finish its frame"])
        try await room?()
        change([])
        try await start()
    }

    static let states: [(String, PretendSetup)] = [
        ("new", .init()),
        (
            "download",
            .init(
                obstacle:
                    "Move Bullpen to your Applications folder and open it from there. macOS is running this download from a temporary location, where the service can't be installed."
            )
        ),
        ("stopped", .init(isInstalled: true)),
        ("failed", .init(problem: "This program isn't allowed to change ~/Library/LaunchAgents")),
    ]
}

@MainActor
@Suite("Setting up from the app")
struct SetupTests {
    @Test("The hint about Terminal stays closed, whatever the shell answers afterwards")
    func hint() {
        var hint = TerminalHint()
        hint.show("add it")
        hint.show("add it there")
        #expect(hint.command == "add it there")
        hint.close()
        hint.show("add it")
        #expect(hint.command == nil)
    }

    @Test("Says what kept it from working, and can try again")
    func failure() async {
        let setup = Setup(PretendSetup(problem: "The disk is full"))
        setup.start()
        #expect(setup.isBusy)
        await setup.wait()
        #expect(setup.step == .failed("The disk is full") && !setup.isBusy)
        setup.start()
        #expect(setup.isBusy)
        await setup.wait()
    }

    @Test("Connecting waits for what would be cut off, and can be called off")
    func connecting() async throws {
        let setup = Setup(PretendSetup { try await Task.sleep(for: .seconds(60)) })
        setup.connect()
        for _ in 0..<500 where setup.step == .working { try await Task.sleep(for: .milliseconds(10)) }
        #expect(setup.step == .waiting(["Opening shot to finish its frame"]))
        setup.cancel()
        await setup.wait()
        #expect(setup.step == .idle)
        // The app ends once nothing is halfway any more.
        let queue = Queue(
            PretendService(), setup: Setup(PretendSetup { try await Task.sleep(for: .seconds(60)) }))
        #expect(Quitting.answer(for: queue, asking: { false }, done: { _ in }) == .terminateNow)
        queue.setup.connect()
        for _ in 0..<500 where queue.setup.step == .working { try await Task.sleep(for: .milliseconds(10)) }
        let hasEnded = await withCheckedContinuation { over in
            #expect(
                Quitting.answer(
                    for: queue, asking: { false }, done: { over.resume(returning: $0 && !queue.setup.isBusy) }
                )
                    == .terminateLater)
        }
        #expect(hasEnded)
        // Also before the service has said what it waits for.
        let early = Setup(PretendSetup { try await Task.sleep(for: .seconds(60)) })
        early.connect()
        early.cancel()
        await early.wait()
        #expect(early.step == .idle)
        let quick = Setup(PretendSetup())
        quick.connect()
        await quick.wait()
        #expect(quick.step == .idle)
        #expect(Setup(PretendSetup(hasPrograms: false)).stepWithPrograms == nil)
    }
}
