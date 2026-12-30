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
                case .looking: Color.clear.background { Stripes() }
                case .connected where queue.screen == .live:
                    LiveScreen(queue: queue, headings: Headings(isPlain: hasPlainHeadings))
                case .connected where queue.screen == .frames: FramesScreen(queue: queue)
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
        .preferredColorScheme(theme.scheme)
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
                if isLit { lights }
            }
            .animation(keepsStill ? nil : .easeInOut(duration: 0.6), value: isLit)
        }
        .overlay(alignment: .bottom) { palette.line.frame(height: 1) }
    }

    private var lights: some View {
        GeometryReader { place in
            let glow = scheme == .dark ? Color.hex(0xfffae8).opacity(0.3) : .white.opacity(0.95)
            ForEach([0.3, 0.7], id: \.self) { x in
                EllipticalGradient(
                    colors: [glow, .clear], center: UnitPoint(x: 0.5, y: 0), endRadiusFraction: 0.5
                )
                .frame(width: place.size.width * 0.52, height: place.size.height * 2.2)
                .position(x: place.size.width * x, y: place.size.height * 1.1)
            }
        }
        .clipped()
        .overlay(alignment: .top) { Color.hex(0xfff6dc).frame(height: 2) }
        .accessibilityHidden(true)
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
            Text("This takes less than a minute. The queue and all finished frames stay as they are.")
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
                    ?? "It keeps the queue and runs your renders. To install or start it, run this in Terminal:"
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
    @AppStorage("plainHeadings") private var hasPlainHeadings = false

    public init(queue: Queue) { self.queue = queue }

    public var body: some Commands {
        CommandGroup(before: .toolbar) {
            Button("Live") { queue.screen = .live }.keyboardShortcut("1")
            Button("Frames") { queue.screen = .frames }.keyboardShortcut("2")
            Button("Mac") { queue.screen = .mac }.keyboardShortcut("3")
            Button("Settings") { queue.screen = .settings }.keyboardShortcut(",")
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
