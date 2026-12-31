import AppKit
import BullpenProtocol
import BullpenSetup
import Observation
import SwiftUI

/// Whoever installs the service and the command. The app does it for real, and tests pretend.
public protocol SettingUp: Sendable {
    var hasPrograms: Bool { get }
    var isInstalled: Bool { get }
    var obstacle: String? { get }
    var command: CommandLink? { get }
    func start() async throws
    func connect(_ change: @escaping @Sendable ([String]) -> Void) async throws
}
extension AppSetup: SettingUp {}

/// How far the app is with setting up the service. It goes on while somebody looks at another screen.
@MainActor @Observable
public final class Setup {
    enum Step: Hashable {
        case idle, working
        /// What has to end first, so that nothing is cut off.
        case waiting([String])
        case failed(String)
    }
    private(set) var step = Step.idle
    @ObservationIgnored let parts: any SettingUp
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(_ parts: any SettingUp = AppSetup(home: BullpenHome())) { self.parts = parts }

    /// `nil` in a copy that has nothing to install.
    var stepWithPrograms: Step? { parts.hasPrograms ? step : nil }

    var isBusy: Bool {
        switch step {
        case .working, .waiting: true
        case .idle, .failed: false
        }
    }

    func start() { perform { parts, _ in try await parts.start() } }
    /// Brings the service to the version and the place of this app.
    func connect() { perform { try await $0.connect($1) } }
    /// Calls off what still waits. An install that has begun goes on to its end.
    func cancel() { task?.cancel() }
    /// Returns once it is over.
    func wait() async { await task?.value }

    private func perform(
        _ work:
            @escaping @Sendable (any SettingUp, @escaping @Sendable ([String]) -> Void) async throws -> Void
    ) {
        guard !isBusy else { return }
        step = .working
        task = Task { [parts] in
            let (news, teller) = AsyncStream<[String]>.makeStream()
            let listener = Task {
                for await names in news { step = names.isEmpty ? .working : .waiting(names) }
            }
            var end = Step.idle
            do { try await work(parts) { teller.yield($0) } } catch is CancellationError {
            } catch {
                end = .failed((error as? ServiceAgent.Failure)?.description ?? error.localizedDescription)
            }
            teller.finish()
            await listener.value
            step = end
        }
    }
}

/// The app without the service has nothing to show, so it offers to install or start it.
struct NotConnected: View {
    let setup: Setup
    let reason: String?
    @State private var isInstalled = false
    @Environment(\.palette) private var palette

    init(setup: Setup, reason: String?) {
        (self.setup, self.reason) = (setup, reason)
        _isInstalled = State(initialValue: setup.parts.isInstalled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.text(24, .semibold)).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 620, alignment: .leading)
            if reason == nil {
                if isInstalled || setup.parts.hasPrograms && setup.parts.obstacle == nil {
                    Button(label) { setup.start() }.buttonStyle(PlainButton(isOn: true)).disabled(
                        setup.isBusy)
                } else if !setup.parts.hasPrograms {
                    CommandBox(command: "bullpen service install")
                }
                if case .failed(let problem) = setup.step { Notice(text: problem) }
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { Stripes() }
        .onChange(of: setup.step) { isInstalled = setup.parts.isInstalled }
        // The command can install or remove it, too.
        .task {
            while !Task.isCancelled {
                if !setup.isBusy, isInstalled != setup.parts.isInstalled { isInstalled.toggle() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var title: String {
        if reason != nil { return "The Bullpen service can't be reached" }
        if isInstalled, setup.isBusy { return "Starting the Bullpen service" }
        return isInstalled ? "The Bullpen service isn't running" : "Set up Bullpen"
    }
    private var detail: String {
        if let reason { return reason }
        if isInstalled { return "The queue and all finished frames are kept." }
        if let obstacle = setup.parts.obstacle { return obstacle }
        let about =
            "Bullpen uses a background service to run your jobs, so they keep going even when this window is closed. It starts automatically when you log in, and it's only installed for your account."
        return setup.parts.hasPrograms ? about : "\(about) To install it, run this in Terminal:"
    }
    private var label: String {
        if isInstalled { return setup.isBusy ? "Starting" : "Start service" }
        return setup.isBusy ? "Installing" : "Install service"
    }
}

/// The command for Terminal, in a copy that has it inside.
struct CommandLineBox: View {
    let link: CommandLink
    @State private var state: CommandLink.State
    /// What Terminal still needs to find it.
    @State private var missing: String?
    @State private var problem: String?
    @Environment(\.palette) private var palette

    init(link: CommandLink, missing: String? = nil) {
        self.link = link
        _missing = State(initialValue: missing)
        _state = State(initialValue: link.state)
    }

    var body: some View {
        SettingsBox(title: "Terminal") {
            SettingsLine(title: "bullpen command", detail: Self.words(state)) {
                if state != .fromSource {
                    Switch(title: "bullpen command", isOn: state == .on) { change($0) }
                }
            }
            if let missing, state == .on { MissingPath(command: missing).padding(.bottom, 10) }
            if let problem {
                Text(problem).font(.small).foregroundStyle(palette.amber)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
            }
        }
        .task(id: state) { await look() }
        // Somebody may come back from Terminal.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
            _ in
            if missing != nil { Task { await look() } }
        }
        // Another window or an uninstall may have changed it.
        .task {
            while !Task.isCancelled {
                if state != link.state { state = link.state }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func look() async { missing = state == .on ? await link.missingPath() : nil }

    static func words(_ state: CommandLink.State) -> String {
        switch state {
        case .off: "Use Bullpen from Terminal, scripts and AI agents"
        case .on: "In ~/.local/bin"
        case .otherCopy: "Belongs to another copy of Bullpen"
        case .fromSource: "In ~/.local/bin, from a copy that was built from source"
        case .foreign: "Another program is at ~/.local/bin/bullpen"
        }
    }

    private func change(_ isOn: Bool) {
        problem = nil
        do { try isOn ? link.turnOn() : link.turnOff() } catch {
            problem = (error as? ServiceAgent.Failure)?.description ?? error.localizedDescription
        }
        state = link.state
    }
}

/// What to run once so that Terminal finds the command.
private struct MissingPath: View {
    let command: String
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Terminal can't find the command yet. Run this once, and then open a new Terminal window:")
                .font(.small).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            CommandBox(command: command)
        }
    }
}

/// What Terminal still needs, until somebody closes it. An answer of the shell that comes later doesn't bring it back.
struct TerminalHint: Equatable {
    private(set) var command: String?
    private var isClosed = false

    mutating func show(_ command: String?) { if !isClosed { self.command = command } }
    mutating func close() { (command, isClosed) = (nil, true) }
}

/// Questions at the first run, with what happens if the answer is yes. Settings has the same switches.
struct OptionalSetup: View {
    let queue: Queue
    @AppStorage("skipsUpdateQuestion") private var skipsUpdates = false
    @AppStorage("skipsCommandQuestion") private var skipsCommand = false
    @State private var hasCommand: Bool
    @State private var isAdding = false
    @State private var hint = TerminalHint()
    @State private var problem: String?
    @Environment(\.palette) private var palette

    init(queue: Queue) {
        self.queue = queue
        _hasCommand = State(initialValue: queue.setup.parts.command?.state != .off)
    }

    private var asksUpdates: Bool { queue.updates.map { !$0.looksDaily } == true && !skipsUpdates }
    private var link: CommandLink? {
        skipsCommand || hasCommand && hint.command == nil ? nil : queue.setup.parts.command
    }

    var body: some View {
        if asksUpdates || link != nil {
            VStack(alignment: .leading, spacing: 10) {
                Text("Optional setup").font(.text(15, .semibold)).accessibilityAddTraits(.isHeader)
                if let link {
                    question(
                        "bullpen command",
                        "Lets you use Bullpen from Terminal, in scripts and with AI agents."
                    ) {
                        if hasCommand {
                            Button("Done") { hint.close() }.buttonStyle(PlainButton(isOn: true))
                        } else {
                            Button("Skip") { skipsCommand = true }.buttonStyle(PlainButton())
                                .accessibilityHint("You can turn it on in Settings")
                            Button("Turn on") { add(link) }.buttonStyle(PlainButton(isOn: true)).disabled(
                                isAdding
                            )
                            .accessibilityLabel("Add the bullpen command")
                        }
                    }
                    if let command = hint.command { MissingPath(command: command) }
                    if let problem {
                        Text(problem).font(.small).foregroundStyle(palette.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if asksUpdates {
                    question("Updates", "Checks GitHub once a day. Nothing is installed until you say so.") {
                        Button("Skip") { skipsUpdates = true }.buttonStyle(PlainButton())
                            .accessibilityHint("You can turn it on in Settings")
                        Button("Turn on") { Task { await queue.looksForUpdates(true) } }
                            .buttonStyle(PlainButton(isOn: true)).accessibilityLabel(
                                "Check for updates daily")
                    }
                }
            }
            .padding(16).frame(maxWidth: 560, alignment: .leading)
            .background(palette.box, in: .rect(cornerRadius: 6))
            // Somebody may come back from Terminal.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
                _ in
                if hint.command != nil, let link { Task { hint.show(await link.missingPath()) } }
            }
        }
    }

    private func question(_ title: String, _ detail: String, @ViewBuilder _ answers: () -> some View)
        -> some View
    {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.text(13, .medium))
                Text(detail).font(.small).foregroundStyle(palette.quiet)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            answers()
        }
    }

    private func add(_ link: CommandLink) {
        problem = nil
        do { try link.turnOn() } catch {
            problem = (error as? ServiceAgent.Failure)?.description ?? error.localizedDescription
            return
        }
        isAdding = true
        Task {
            hint.show(await link.missingPath())
            (hasCommand, isAdding) = (true, false)
        }
    }
}
