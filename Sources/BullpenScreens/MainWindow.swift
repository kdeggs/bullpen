import BullpenCore
import BullpenProtocol
import SwiftUI

/// Everything in the window: the bar on top, one screen, and the Mac in one line.
public struct MainWindow: View {
    @Bindable private var queue: Queue
    @AppStorage("plainHeadings") private var hasPlainHeadings = false
    @AppStorage("theme") private var theme = Theme.system
    @Environment(\.scenePhase) private var phase

    public init(queue: Queue) { self.queue = queue }

    public var body: some View {
        VStack(spacing: 0) {
            Header(queue: queue)
            Group {
                switch queue.connection {
                case .looking: AfterAMoment { LiveLoading() }.background { Stripes() }
                case .connected where queue.screen == .live:
                    LiveScreen(queue: queue, headings: Headings(isPlain: hasPlainHeadings))
                case .connected where queue.screen == .frames: FramesScreen(queue: queue)
                case .connected where queue.screen == .history: HistoryScreen(queue: queue)
                case .connected where queue.screen == .mac: MacScreen(queue: queue)
                case .connected where queue.screen == .settings: SettingsScreen(queue: queue)
                case .connected: NewRenderScreen(queue: queue)
                case .notRunning where queue.isUpdating: Updating(queue: queue)
                case .notRunning: NotConnected(reason: nil)
                case .refused(let reason): NotConnected(reason: reason)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let mac = queue.mac { Footer(mac: mac, senders: queue.senders) }
        }
        .sheet(item: $queue.logOf) {
            LogSheet(job: $0.job, queue: queue).modifier(Looks()).modifier(Typing(queue: queue))
        }
        .modifier(Looks())
        .onChange(of: theme, initial: true) { theme.apply() }
        .ignoresSafeArea(edges: .top)
        .frame(minWidth: 1120, minHeight: 680)
        // Nobody sees a hidden window, so it asks nothing.
        .task(id: phase == .background) { if phase != .background { await queue.whileShown() } }
    }
}

private struct Header: View {
    let queue: Queue
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var keepsStill

    /// The floodlights are on while something renders.
    private var isLit: Bool { !queue.rendering.isEmpty }

    var body: some View {
        HStack(spacing: 18) {
            HStack(spacing: 8) {
                Mark()
                Text("Bullpen").font(.text(15, .semibold))
            }
            .accessibilityHidden(true)
            HStack(spacing: 2) {
                tab("Live", .live)
                tab("Frames", .frames)
                tab("History", .history)
                tab("Mac", .mac)
                tab("Settings", .settings)
            }
            Spacer()
            SearchField(queue: queue).disabled(queue.connection != .connected)
            Button("New render") { queue.screen = .new }
                .buttonStyle(PlainButton(isOn: true))
                .disabled(queue.connection != .connected)
        }
        // Room for the buttons of the window.
        .padding(.leading, 84).padding(.trailing, 16)
        .frame(height: 48)
        .background {
            ZStack {
                palette.panel
                Floodlights(isLit: isLit, isDark: scheme == .dark, keepsStill: keepsStill)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) { palette.line.frame(height: 1) }
    }

    private func tab(_ title: String, _ screen: Queue.Screen) -> some View {
        let isOn = queue.screen == screen
        return Button {
            queue.screen = screen
        } label: {
            Text(title)
                .font(.text(13, .medium))
                .foregroundStyle(isOn ? palette.text : palette.quiet)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(isOn ? palette.button : .clear, in: .rect(cornerRadius: 6))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct Footer: View {
    let mac: MacReport
    let senders: [(name: String, jobs: Int)]
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 21) {
            item("GPU", mac.gpuPercent.map(Wording.percent))
            item("Memory", Wording.memory(mac))
            item(
                mac.systemWatts == nil ? "GPU power" : "Power",
                (mac.systemWatts ?? mac.gpuWatts).map { "\(Wording.whole($0)) W" })
            item("Disk", mac.diskFreeBytes.map { "\(Words.disk($0)) free" })
            item("Battery", Wording.battery(mac))
            Spacer()
            if senders.isEmpty {
                Text("No jobs in the queue").foregroundStyle(palette.quiet)
            } else {
                HStack(spacing: 8) {
                    Text("Jobs from").foregroundStyle(palette.quiet)
                    ForEach(senders.prefix(4), id: \.name) { sender in
                        AppIcon(path: AppIcon.path(of: sender.name), size: 14)
                        Text("\(sender.name) \(sender.jobs)")
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.small)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 30)
        .background(palette.panel)
        .overlay(alignment: .top) { palette.line.frame(height: 1) }
    }

    @ViewBuilder private func item(_ name: String, _ value: String?) -> some View {
        if let value {
            HStack(spacing: 4) {
                Text(name).foregroundStyle(palette.quiet)
                Text(value)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// For the few seconds in which one service has ended and the next one hasn't answered yet.
struct Updating: View {
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Installing version \(queue.coming)")
                .font(.text(24, .semibold)).accessibilityAddTraits(.isHeader)
            Text("The queue and all finished frames are kept.")
                .foregroundStyle(palette.quiet)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { Stripes() }
    }
}

/// The app without the service has nothing to show. It says how to start it.
struct NotConnected: View {
    let reason: String?
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(reason == nil ? "The Bullpen service isn't running" : "The Bullpen service can't be reached")
                .font(.text(24, .semibold)).accessibilityAddTraits(.isHeader)
            Text(
                reason
                    ?? "The service runs your jobs. To install or start it, run this in Terminal:"
            )
            .foregroundStyle(palette.quiet)
            if reason == nil { CommandBox(command: "bullpen service install") }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { Stripes() }
    }
}

/// The menus of the app that belong to the queue.
public struct QueueCommands: Commands {
    private let queue: Queue
    /// Opens the window, or brings it to the front.
    private let open: () -> Void
    @AppStorage("plainHeadings") private var hasPlainHeadings = false

    public init(queue: Queue, open: @escaping () -> Void) { (self.queue, self.open) = (queue, open) }

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(queue.isCheckingForUpdates ? "Checking for Updates…" : "Check for Updates…") {
                Task { if await queue.checkForUpdates() { open() } }
            }
            .disabled(queue.isCheckingForUpdates)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                queue.screen = .settings
                open()
            }
            .keyboardShortcut(",")
        }
        CommandGroup(before: .toolbar) {
            Button("Live") { queue.screen = .live }.keyboardShortcut("1")
            Button("Frames") { queue.screen = .frames }.keyboardShortcut("2")
            Button("History") { queue.screen = .history }.keyboardShortcut("3")
            Button("Mac") { queue.screen = .mac }.keyboardShortcut("4")
            Button("New Render") { queue.screen = .new }.keyboardShortcut("n")
            Divider()
            Toggle("Plain Queue Headings", isOn: $hasPlainHeadings)
            Divider()
        }
        CommandMenu("Job") {
            // Only for a job somebody can see, together with what becomes of it.
            if queue.screen == .live, let job = queue.shown {
                Text(job.name)
                Divider()
                JobMenu(job: job, queue: queue)
            } else {
                Text("No Job Selected")
            }
        }
    }
}
