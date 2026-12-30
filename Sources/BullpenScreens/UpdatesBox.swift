import AppKit
import BullpenProtocol
import BullpenSetup
import SwiftUI

/// What the app says about new versions, in the same words everywhere.
struct UpdateWords: Equatable {
    enum Action: Hashable {
        case look
        case install(String)
        case tryAgain(String)
        case notes(String)
        case cancel
        case log, report, showApp, reopen
        case copy(String)

        var title: String {
            switch self {
            case .look: "Check now"
            case .install(let version): "Install \(version)"
            case .tryAgain: "Try again"
            case .notes: "Release notes"
            case .cancel: "Cancel update"
            case .log: "Open log"
            case .report: "Report a problem"
            case .showApp: "Show in Finder"
            case .reopen: "Open again"
            case .copy: "Copy command"
            }
        }
        var isMain: Bool {
            switch self {
            case .install, .tryAgain, .reopen: true
            default: false
            }
        }
    }
    var title = ""
    var detail = ""
    /// `nil` if there is nothing to say yet, good or not.
    var isGood: Bool?
    var changes: [String] = []
    /// To be typed in Terminal.
    var command: String?
    /// The detail for a place that has no room for the command.
    var withoutCommand: String?
    var note: String?
    var actions: [Action] = []
    /// Whether the switch for the daily look stands above it. Not while something else matters more.
    var hasSwitch = false

    /// - Parameters:
    ///   - rendering: What runs now.
    ///   - canReopen: Whether opening this app again would bring the version of the service.
    ///   - isExporting: Whether this app makes a video, which would end with it.
    ///   - own: The command inside this app, if it has one.
    init(
        _ report: UpdateReport, rendering: [JobReport] = [], canReopen: Bool = false,
        isExporting: Bool = false,
        own: String? = Self.ownCommand,
        now: Date = Date()
    ) {
        if let progress = report.progress, progress.state.isUnderWay {
            show(progress)
            return
        }
        // Before the end of the last try, because nothing can be installed until the two belong together.
        if let from = report.movedFrom {
            title = "The Bullpen app was moved"
            detail = "The service was installed from \(from), and the app isn't there any more. "
            isGood = false
            if let own {
                detail += "To connect it to this one, run this in Terminal:"
                let words = "\(CommandLineText.quoted([own])) service install"
                (command, actions) = (words, [.copy(words)])
                withoutCommand = "The command to connect it again is in Settings"
            } else {
                detail += "Move it back there."
            }
            return
        }
        if let app = report.appVersion {
            title = "The app is version \(app), and the service is still \(report.version)"
            isGood = false
            guard !report.hasOlderApp else {
                title = "The app is version \(app), and the service is newer"
                detail = "Replace the app with version \(report.version)."
                actions = [.notes(Self.page(report.version))]
                return
            }
            detail = "To bring them together, run this in Terminal:"
            let words = "\(own.map { CommandLineText.quoted([$0]) } ?? "bullpen") service install"
            (command, actions) = (words, [.copy(words)])
            withoutCommand = "The command to bring them together is in Settings"
            return
        }
        let newest = report.newest
        if let progress = report.progress, progress.version == newest?.version ?? report.version {
            // How the last try ended matters until there is something newer.
            switch progress.state {
            case .updated where report.version == progress.version:
                if canReopen {
                    title = "Updated to version \(progress.version)"
                    detail =
                        isExporting
                        ? "Open Bullpen again once your video is exported, to use the new version here."
                        : "Open Bullpen again to use the new version here."
                    actions = isExporting ? [] : [.reopen]
                    note = report.problem.map(Reading.sentence)
                    return
                }
                let resumes =
                    progress.paused.isEmpty || now.timeIntervalSince(progress.at) > 600
                    ? ""
                    : ". \(Reading.list(progress.paused)) \(progress.paused.count == 1 ? "resumes on its own" : "resume on their own")"
                let isToday = now.timeIntervalSince(progress.at) < 86_400
                if isToday {
                    (title, detail) = (
                        "Updated to version \(progress.version)",
                        Reading.upper(Reading.day(progress.at, now: now)) + resumes + "."
                    )
                    (isGood, hasSwitch) = (true, true)
                    note = report.problem.map(Reading.sentence)
                    actions = [.notes(Self.page(progress.version))]
                    return
                }
            case .undone where newest != nil:
                (title, detail) = (
                    "Version \(progress.version) didn't start",
                    "Version \(progress.from) is running again, with the same queue. All finished frames are kept."
                )
                (isGood, actions, hasSwitch) = (
                    false, [.tryAgain(progress.version), .look, .log, .report], true
                )
                // Looking again may have failed, too.
                note = report.problem.map(Reading.sentence)
                return
            case .failed where newest != nil:
                (title, detail) = (
                    "Version \(progress.version) wasn't installed",
                    Reading.sentence(progress.reason ?? "The service log may say why")
                )
                (isGood, actions, hasSwitch) = (
                    false, [.tryAgain(progress.version), .look, .notes(Self.page(progress.version))], true
                )
                // Looking again may have failed, too.
                note = report.problem.map(Reading.sentence)
                return
            default: break
            }
        }
        if let newest {
            title = "Version \(newest.version) is available"
            isGood = false
            if report.isBuiltFromSource {
                detail =
                    "Version \(report.version) was built from source. To update it, run this in its source folder:"
                command = "git pull && make install\nbullpen service install"
                withoutCommand =
                    "You have version \(report.version). The command to update it is in Settings."
                actions = [.copy("git pull && make install && bullpen service install"), .notes(newest.page)]
            } else if let blocked = report.blocked {
                detail = blocked
                actions = [.showApp, .notes(newest.page)]
            } else {
                (detail, changes) = ("You have version \(report.version)", newest.changes)
                actions = [.install(newest.version), .notes(newest.page)]
                let pausing = rendering.filter(Reading.hasFramesLeft).map(\.name)
                if pausing.count == 1 {
                    note = "\(pausing[0]) pauses after the current frame and resumes after the update."
                }
                if pausing.count > 1 {
                    note =
                        "\(Reading.list(pausing)) pause after the current frame and resume after the update."
                }
            }
            // It may be old news.
            if let problem = report.problem {
                note = [Reading.sentence(problem), note].compactMap(\.self).joined(separator: " ")
            }
            return
        }
        hasSwitch = true
        actions = [.look]
        if let problem = report.problem {
            (title, detail, isGood) = ("Version \(report.version)", Reading.sentence(problem), false)
        } else if let looked = report.lookedAt {
            (title, detail, isGood) = (
                "Version \(report.version) is the newest", "Checked \(Reading.day(looked, now: now))", true
            )
        } else {
            (title, detail) = ("Version \(report.version)", "Bullpen hasn't checked for updates yet.")
        }
    }

    /// A copy that was built from source has none.
    static let ownCommand: String? = {
        let file = Bundle.main.bundleURL.appending(path: "Contents/Helpers/bullpen").path(
            percentEncoded: false)
        return FileManager.default.isExecutableFile(atPath: file) ? file : nil
    }()

    /// For the menu bar, in fewer words. `nil` if there is nothing that somebody could do or has to wait for.
    init?(
        menu report: UpdateReport, rendering: [JobReport] = [], canReopen: Bool = false,
        isExporting: Bool = false,
        now: Date = Date()
    ) {
        self.init(report, rendering: rendering, canReopen: canReopen, isExporting: isExporting, now: now)
        guard isGood != true,
            !actions.isEmpty || report.movedFrom != nil || report.progress?.state.isUnderWay == true,
            actions != [.look]
        else {
            return nil
        }
        (changes, note, command) = ([], nil, nil)
        detail = withoutCommand ?? detail
        // The rest is in Settings.
        actions = Array(actions.filter { $0 != .look }.prefix(2))
        if case .install? = actions.first {
            detail =
                rendering.isEmpty
                ? "Ready to install"
                : rendering.allSatisfy { $0.framesTotal != nil }
                    ? "Installs after the current frame" : "Installs once nothing would be cut off"
        }
        if report.movedFrom != nil || report.appVersion != nil {
            actions = []
        }
        if let progress = report.progress, progress.state == .waiting, !progress.waitsFor.isEmpty {
            detail = "Waiting for \(Reading.list(progress.waitsFor))"
        }
    }

    private mutating func show(_ progress: UpdateReport.Progress) {
        isGood = false
        switch progress.state {
        case .waiting where !progress.waitsFor.isEmpty:
            title = "Version \(progress.version) is waiting to install"
            detail =
                "Waiting for \(Reading.list(progress.waitsFor)). No new job starts until then. Scripts keep running."
            actions = [.cancel]
        case .installing:
            title = "Installing version \(progress.version)"
            detail = "The queue and all finished frames are kept."
        default:
            title = "Downloading version \(progress.version)"
            detail = "Renders continue during the download."
            actions = [.cancel]
        }
    }

    static func page(_ version: String) -> String {
        "https://github.com/kdeggs/bullpen/releases/tag/v\(version)"
    }
}

extension UpdateReport {
    /// Whether an update is under way, or the parts of Bullpen don't belong together. Both matter more than a new version.
    var isBusy: Bool { progress?.state.isUnderWay == true || movedFrom != nil || appVersion != nil }
}

/// New versions, in Settings.
struct UpdatesBox: View {
    let queue: Queue
    @State private var isLooking = false
    @Environment(\.palette) private var palette

    var body: some View {
        SettingsBox(title: "Updates") {
            if let report = queue.updates {
                let words = UpdateWords(
                    report, rendering: queue.rendering, canReopen: queue.canReopen,
                    isExporting: queue.isExporting)
                if words.hasSwitch {
                    SettingsLine(
                        title: "Check for updates daily",
                        detail: "Asks GitHub. You choose when to install."
                    ) {
                        Switch(title: "Check for updates daily", isOn: report.looksDaily) { isOn in
                            Task { await queue.looksForUpdates(isOn) }
                        }
                    }
                }
                palette.line.frame(height: 1)
                state(words)
            } else {
                AfterAMoment { VStack(spacing: 0) { SkeletonLines(count: 2) } }
            }
        }
    }

    private func state(_ words: UpdateWords) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if let isGood = words.isGood { Light(kind: isGood ? .good : .look).padding(.top, 4) }
            VStack(alignment: .leading, spacing: 2) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(words.title).font(.strong)
                    Text(words.detail).font(.small).foregroundStyle(palette.quiet)
                }
                .accessibilityElement(children: .combine)
                ForEach(words.changes, id: \.self) { change in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•").accessibilityHidden(true)
                        Text(change)
                    }
                    .font(.small)
                }
                .padding(.top, 5)
                if let command = words.command {
                    Text(command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .foregroundStyle(Color.hex(0xededea)).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11).padding(.vertical, 9)
                        .background(Color.hex(0x101111), in: .rect(cornerRadius: 6)).padding(.top, 8)
                }
                if !words.actions.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        buttons(words.actions)
                        VStack(alignment: .leading, spacing: 8) {
                            buttons(Array(words.actions.prefix(2)))
                            buttons(Array(words.actions.dropFirst(2)))
                        }
                    }
                    .padding(.top, 10)
                }
                if let note = words.note {
                    Text(note).font(.small).foregroundStyle(palette.quiet).padding(.top, 8)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 10)
    }
}

extension UpdatesBox {
    private func buttons(_ actions: [UpdateWords.Action]) -> some View {
        HStack(spacing: 8) { UpdateButtons(actions, queue: queue, isLooking: $isLooking) }.fixedSize()
    }
}

/// While something with this is on screen, the app doesn't open again by itself, so that nothing typed gets lost.
struct Typing: ViewModifier {
    let queue: Queue
    func body(content: Content) -> some View {
        content.onAppear { queue.openForms += 1 }.onDisappear { queue.openForms -= 1 }
    }
}

/// The buttons for what somebody can do about a new version.
struct UpdateButtons: View {
    let actions: [UpdateWords.Action]
    let queue: Queue
    @Binding var isLooking: Bool

    init(_ actions: [UpdateWords.Action], queue: Queue, isLooking: Binding<Bool> = .constant(false)) {
        (self.actions, self.queue, _isLooking) = (actions, queue, isLooking)
    }

    var body: some View {
        ForEach(actions, id: \.self) { action in
            Button(action == .look && isLooking ? "Checking" : action.title) { perform(action) }
                .buttonStyle(PlainButton(isOn: action.isMain))
                .disabled(action == .look && isLooking)
        }
    }

    private func perform(_ action: UpdateWords.Action) {
        switch action {
        case .look:
            isLooking = true
            Task {
                await queue.lookForUpdates()
                isLooking = false
            }
        case .install(let version), .tryAgain(let version): Task { await queue.install(update: version) }
        case .cancel: Task { await queue.cancelUpdate() }
        case .notes(let page): Self.open(page)
        case .report: Self.open("https://github.com/kdeggs/bullpen/issues/new?template=bug.yml")
        case .log: NSWorkspace.shared.open(URL(filePath: BullpenHome().serviceLog))
        case .showApp: NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        case .reopen: Reopening.now()
        case .copy(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    /// Only pages of Bullpen itself, whatever an answer from outside says.
    private static func open(_ page: String) {
        guard page.hasPrefix("https://github.com/kdeggs/bullpen/"), let url = URL(string: page) else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

/// After an update, the app that is open still belongs to the version before.
@MainActor
public enum Reopening {
    /// Whether another version stands in the place this app was opened from.
    static func isDue(for service: String, app: URL = Bundle.main.bundleURL, own: String = Bullpen.version)
        -> Bool
    {
        guard service != own, let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
        else {
            return false
        }
        return info["CFBundleShortVersionString"] as? String == service
    }

    /// Ends the app and opens it again.
    public static func now() {
        let wait = Process()
        wait.executableURL = URL(filePath: "/bin/sh")
        wait.arguments = [
            "-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$1\"",
            "\(getpid())",
            Bundle.main.bundleURL.path(percentEncoded: false),
        ]
        guard (try? wait.run()) != nil else { return }
        NSApplication.shared.terminate(nil)
    }
}

/// A question at the first run, with what happens if the answer is yes.
struct OptionalSetup: View {
    let queue: Queue
    @AppStorage("skipsUpdateQuestion") private var isSkipped = false
    @Environment(\.palette) private var palette

    var body: some View {
        if let updates = queue.updates, !updates.looksDaily, !isSkipped {
            VStack(alignment: .leading, spacing: 10) {
                Text("Optional setup").font(.text(15, .semibold)).accessibilityAddTraits(.isHeader)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Updates").font(.text(13, .medium))
                        Text("Asks GitHub once a day. You choose when to install.")
                            .font(.small).foregroundStyle(palette.quiet)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    Button("Skip") { isSkipped = true }.buttonStyle(PlainButton())
                        .accessibilityHint("You can turn it on in Settings")
                    Button("Turn on") { Task { await queue.looksForUpdates(true) } }
                        .buttonStyle(PlainButton(isOn: true)).accessibilityLabel(
                            "Check for updates daily")
                }
            }
            .padding(16).frame(maxWidth: 560, alignment: .leading)
            .background(palette.box, in: .rect(cornerRadius: 6))
        }
    }
}
