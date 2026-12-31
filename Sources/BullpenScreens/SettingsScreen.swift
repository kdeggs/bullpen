import BullpenCore
import BullpenProtocol
import SwiftUI

enum Theme: String, CaseIterable {
    case system, dark, light
    var title: String {
        self == .system ? "Same as macOS" : rawValue.prefix(1).uppercased() + rawValue.dropFirst()
    }
    /// For every window of the app and the menu bar panel. SwiftUI's own way keeps the last look when the choice goes back
    /// to the one of macOS.
    @MainActor func apply(to app: NSApplication = .shared) {
        app.appearance =
            switch self {
            case .system: nil
            case .dark: NSAppearance(named: .darkAqua)
            case .light: NSAppearance(named: .aqua)
            }
    }
}

/// How the Mac is shared, and how the app behaves. A setting is here only if it does something.
struct SettingsScreen: View {
    let queue: Queue
    @AppStorage("plainHeadings") private var hasPlainHeadings = false
    @AppStorage("overlay") private var overlay = Overlay.basic
    @AppStorage("theme") private var theme = Theme.system
    @AppStorage(Notifications.key(.finished)) private var tellsFinished = true
    @AppStorage(Notifications.key(.needsYou)) private var tellsNeeds = true
    @AppStorage(Notifications.key(.firstFrames)) private var tellsFrames = true
    @State private var asksForMore = false
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollViewReader { reader in
            boxes.onChange(of: queue.showsUpdates, initial: true) {
                guard queue.showsUpdates else { return }
                queue.showsUpdates = false
                // Once the boxes have their places.
                Task { reader.scrollTo(Self.updates, anchor: .bottom) }
            }
        }
    }
    private static let updates = "updates"

    private var boxes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Settings").font(.title).accessibilityAddTraits(.isHeader)
                if let problem = queue.problem { Notice(text: problem) { queue.problem = nil } }
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 12) {
                        together
                        activity
                        output
                    }
                    VStack(spacing: 12) {
                        order
                        recovery
                        UpdatesBox(queue: queue).id(Self.updates)
                    }
                    VStack(spacing: 12) {
                        if let link = queue.setup.parts.command { CommandLineBox(link: link) }
                        AgentsBox()
                        notifications
                        appearance
                        PluginsBox(queue: queue)
                    }
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Stripes() }
    }

    // MARK: Boxes

    private var together: some View {
        SettingsBox(title: "Running jobs together") {
            if queue.settings.isEmpty { AfterAMoment { VStack(spacing: 0) { SkeletonLines(count: 3) } } }
            gpuJobs
            number(
                .gigabytes(
                    "memory-free", from: Limits.leastMemoryToKeepFree,
                    to: (queue.mac?.memoryTotalBytes).map(Limits.mostMemoryToKeepFree), step: 1, 1024),
                "Free memory to keep",
                "Jobs wait when starting them would leave less than this")
            number(
                .gigabytes("disk-free", step: 10, 1000), "Free disk space to keep",
                "Jobs pause when the drive they save to has less than this")
        }
    }

    /// How many this Mac allows.
    private var mostGPUJobs: Int {
        queue.settings["gpu-jobs"]?.most.flatMap(Int.init) ?? Limits.mostGraphicsJobs
    }

    @ViewBuilder private var gpuJobs: some View {
        if let setting = queue.settings["gpu-jobs"] {
            SettingsLine(title: "GPU jobs at once", detail: Self.gpuWords(queue.mac, most: mostGPUJobs)) {
                Stepping(
                    title: "GPU jobs at once", kind: .count("gpu-jobs", in: 1...Double(mostGPUJobs)),
                    setting: setting
                ) { next in
                    // The step from one to several is the one with a price.
                    if setting.value == "1", next != "1" {
                        asksForMore = true
                    } else {
                        change("gpu-jobs", next)
                    }
                }
            }
            .alert("Run 2 GPU jobs at once?", isPresented: $asksForMore) {
                Button("Keep One at a Time", role: .cancel) {}
                Button("Allow 2 at Once") { change("gpu-jobs", "2") }
            } message: {
                Text(Self.priceOfMore(resetWait: queue.settings["reset-wait"]?.value))
            }
            if setting.value != "1" {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Light(kind: .look)
                    Text(
                        "Two heavy scenes at once can overload the GPU. If macOS has to reset it, Bullpen goes back to one job at a time."
                    )
                    .font(.small).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 10)
            }
        }
    }

    static func gpuWords(_ mac: MacReport?, most: Int) -> String {
        let reset = mac?.gpuResetAt.map { "The last GPU reset was \(Reading.day($0))" }
        return ["Up to \(most) can share the GPU, but each one gets slower", reset].compactMap(\.self).joined(
            separator: ". ")
    }
    static func priceOfMore(resetWait: String?) -> String {
        let wait =
            resetWait.flatMap { $0 == "off" ? nil : TypedAmount.seconds($0) }.map {
                "waits \(Words.length($0)) and "
            } ?? ""
        return
            "The two jobs share one GPU, so each of them gets slower. If that's too much for the GPU, macOS resets it: the screen can freeze for a moment, and you lose the frames that were rendering. Bullpen then \(wait)goes back to one GPU job at a time and renders those frames again."
    }

    private var activity: some View {
        SettingsBox(title: "Battery and activity") {
            if queue.settings.isEmpty { AfterAMoment { VStack(spacing: 0) { SkeletonLines(count: 2) } } }
            if let battery = queue.settings["battery"] {
                line("Pause on battery", "Resumes when plugged in") {
                    Switch(title: "Pause on battery", isOn: battery.value != "off") { isOn in
                        change("battery", isOn ? "20%" : "off")
                    }
                }
                if battery.value != "off" {
                    number(
                        .init(
                            name: "battery", step: 5, range: 5...100, unit: "%",
                            read: { Double($0.dropLast()) }, write: { "\(Int($0))%" }),
                        "Battery level to pause at", nil)
                }
            }
            choice(
                "in-use", "While you use the Mac", "Until the Mac has been idle for 5 minutes",
                [
                    ("no-limits", "No limits"), ("one-job", "One job at a time"),
                    ("pause", "Pause between frames"),
                ])
        }
    }

    private var output: some View {
        SettingsBox(title: "Output") {
            if queue.settings.isEmpty { AfterAMoment { VStack(spacing: 0) { SkeletonLines(count: 1) } } }
            choice(
                "frames-go-to", "Frames go to", "For jobs without an output folder",
                [
                    ("scene", "As set in the scene"), ("project", "Renders, next to the project"),
                    ("", "One folder"),
                ])
            if queue.settings["frames-go-to"].map({ $0.value != "scene" }) == true {
                choice(
                    "folder-names", "Name of the folder", nil,
                    [
                        ("name", "Name of the job"), ("name-date", "Name and date"),
                        ("name-version", "Name and version"),
                    ])
            }
        }
    }

    private var order: some View {
        SettingsBox(title: "Queue") {
            if queue.settings.isEmpty { AfterAMoment { VStack(spacing: 0) { SkeletonLines(count: 4) } } }
            choice(
                "order", "Order", nil,
                [("automatic", "Automatic"), ("as-added", "As added"), ("manual", "Manual")])
            number(
                .minutes("quick-job", in: 1...1440), "Longest quick job",
                "Can run between two frames of a longer render")
            number(
                .minutes("quick-share", in: 0...60), "Time for quick jobs",
                "Per hour of a longer render")
            if let hours = queue.settings["hours"] { HoursLine(value: hours.value) { change("hours", $0) } }
        }
    }

    private var recovery: some View {
        SettingsBox(title: "Recovery") {
            if queue.settings.isEmpty { AfterAMoment { VStack(spacing: 0) { SkeletonLines(count: 4) } } }
            number(
                .count("retries", in: 0...20), "Retries for a failed frame",
                "After that, Bullpen skips the frame. Three failed frames in a row end the job")
            if let flagged = queue.settings["rerender-flagged"] {
                line(
                    "Re-render flagged frames",
                    "Once, for transparent or solid frames, sudden jumps and GPU resets"
                ) {
                    Switch(title: "Re-render flagged frames", isOn: flagged.value == "on") {
                        change("rerender-flagged", $0 ? "on" : "off")
                    }
                }
            }
            number(
                .init(
                    name: "keep-replaced", step: 1, range: 0...365, unit: "days",
                    read: { $0 == "always" ? 0 : Double($0.dropLast()) },
                    write: { $0 == 0 ? "always" : "\(Int($0))d" }), "Keep previous versions of frames",
                queue.settings["keep-replaced"]?.value == "always"
                    ? "Set to 0 to keep them until you delete them" : "After that, they go to the Trash")
            number(
                .init(
                    name: "reset-wait", step: 1, range: 0...60, unit: "min",
                    read: { $0 == "off" ? 0 : TypedAmount.seconds($0).map { $0 / 60 } },
                    write: { $0 == 0 ? "off" : "\(Int($0))m" }), "Wait after a GPU reset",
                "After that, only one GPU job runs at a time")
        }
    }

    private var notifications: some View {
        SettingsBox(title: "Notifications") {
            line("Render finished", nil) {
                Switch(title: "Render finished", isOn: tellsFinished) { tellsFinished = $0 }
            }
            line("Needs you", "Requests, failures and jobs that need attention") {
                Switch(title: "Needs you", isOn: tellsNeeds) { tellsNeeds = $0 }
            }
            line("Test frames ready to review", nil) {
                Switch(title: "Test frames ready to review", isOn: tellsFrames) { tellsFrames = $0 }
            }
        }
    }

    private var appearance: some View {
        SettingsBox(title: "Appearance") {
            line("Baseball queue headings", "On the mound, On deck, In the books") {
                Switch(title: "Baseball queue headings", isOn: !hasPlainHeadings) { hasPlainHeadings = !$0 }
            }
            line("Frame overlay", nil) {
                Choice(
                    title: "Frame overlay", shown: overlay.title,
                    options: Overlay.allCases.map { ($0.rawValue, $0.title) }
                ) {
                    overlay = Overlay(rawValue: $0) ?? .basic
                }
            }
            line("Theme", nil) {
                Choice(
                    title: "Theme", shown: theme.title,
                    options: Theme.allCases.map { ($0.rawValue, $0.title) }
                ) {
                    theme = Theme(rawValue: $0) ?? .system
                }
            }
        }
    }

    // MARK: Lines

    private func change(_ name: String, _ value: String) { Task { await queue.set(name, to: value) } }

    private func line(_ title: String, _ detail: String?, @ViewBuilder control: () -> some View) -> some View
    {
        SettingsLine(title: title, detail: detail, control: control)
    }

    @ViewBuilder
    private func number(_ kind: NumberSetting, _ title: String, _ detail: String?) -> some View {
        if let setting = queue.settings[kind.name] {
            SettingsLine(title: title, detail: detail) {
                Stepping(title: title, kind: kind, setting: setting) { change(kind.name, $0) }
            }
        }
    }

    private static func chooseFolder() -> String? {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.canCreateDirectories) = (true, false, true)
        panel.message = "Choose the folder that holds the frames of every job"
        guard panel.runModal() == .OK, let path = panel.url?.path(percentEncoded: false) else { return nil }
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    @ViewBuilder
    private func choice(_ name: String, _ title: String, _ detail: String?, _ options: [(String, String)])
        -> some View
    {
        if let setting = queue.settings[name] {
            SettingsLine(title: title, detail: detail) {
                Choice(
                    title: title, shown: options.first { $0.0 == setting.value }?.1 ?? setting.text,
                    options: options
                ) { chosen in
                    // An empty one stands for a folder that somebody chooses now.
                    if let value = chosen.isEmpty ? Self.chooseFolder() : chosen { change(name, value) }
                }
            }
        }
    }
}

/// A setting that goes up and down in steps.
struct NumberSetting {
    var name: String
    var step: Double
    var range: ClosedRange<Double>
    var unit: String
    /// From and to the way it is typed.
    var read: (String) -> Double?
    var write: (Double) -> String

    static func count(_ name: String, in range: ClosedRange<Double>) -> NumberSetting {
        .init(name: name, step: 1, range: range, unit: "", read: { Double($0) }, write: { "\(Int($0))" })
    }
    static func gigabytes(
        _ name: String, from least: Int64 = 0, to most: Int64? = nil, step: Double, _ size: Double
    )
        -> NumberSetting
    {
        .init(
            name: name, step: step, range: Self.range(least, most, size * size * size), unit: "GB",
            read: { TypedAmount.bytes($0, step: size).map { Double($0) / (size * size * size) } },
            write: { "\(Int($0))GB" })
    }
    private static func range(_ least: Int64, _ most: Int64?, _ gigabyte: Double) -> ClosedRange<Double> {
        let start = Double(least) / gigabyte
        return start...max(start, most.map { (Double($0) / gigabyte).rounded(.down) } ?? 10_000)
    }
    static func minutes(_ name: String, in range: ClosedRange<Double>) -> NumberSetting {
        .init(
            name: name, step: 1, range: range, unit: "min", read: { TypedAmount.seconds($0).map { $0 / 60 } },
            write: { "\(Int($0))m" })
    }

    /// The way VoiceOver says it, because "5m" sounds like five meters. `nil` for a value that is a word, such as "off".
    func spoken(_ value: String) -> String? {
        guard let number = read(value), number > 0 || unit.isEmpty else { return nil }
        let words = number.formatted(.number.precision(.fractionLength(0...1)))
        return switch unit {
        case "min": "\(words) \(number == 1 ? "minute" : "minutes")"
        case "days": "\(words) \(number == 1 ? "day" : "days")"
        case "", "%": words + unit
        default: "\(words) \(unit)"
        }
    }

    /// The next step from a value, on the grid even if somebody typed one in between. `nil` at the end.
    func next(after value: String, up: Bool) -> String? {
        guard let now = read(value) else { return nil }
        let steps = now / step
        let next = (up ? steps.rounded(.down) + 1 : steps.rounded(.up) - 1) * step
        let target = min(range.upperBound, max(range.lowerBound, next))
        // A value that somebody typed can be past the end already.
        return (up ? target > now : target < now) ? write(target) : nil
    }
}

// MARK: - Controls

struct SettingsBox<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.text(15, .semibold)).padding(.bottom, 10).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.box)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

struct SettingsLine<Control: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let control: Control
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            palette.line.frame(height: 1)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.text(13, .medium))
                    if let detail { Text(detail).font(.small).foregroundStyle(palette.quiet) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The control says the title itself.
                .accessibilityHidden(true)
                control
            }
            .padding(.vertical, 9)
        }
    }
}

struct Switch: View {
    let title: String
    let isOn: Bool
    let change: (Bool) -> Void
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var keepsStill

    var body: some View {
        Button {
            change(!isOn)
        } label: {
            Capsule().fill(isOn ? palette.text : palette.bar)
                .frame(width: 36, height: 22)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle().fill(palette.panel).frame(width: 16, height: 16).padding(3)
                }
                .animation(keepsStill ? nil : .easeOut(duration: 0.15), value: isOn)
        }
        .buttonStyle(BareButton(radius: 13))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits([.isButton, .isToggle])
        .accessibilityAction { change(!isOn) }
    }
}

struct Choice: View {
    let title: String
    let shown: String
    let options: [(value: String, title: String)]
    let change: (String) -> Void

    var body: some View {
        Menu {
            ForEach(options, id: \.value) { option in Button(option.title) { change(option.value) } }
        } label: {
            HStack(spacing: 7) {
                Text(shown)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(PlainLook())
        .fixedSize()
        .modifier(FocusRing(radius: 8, outset: 3))
        .accessibilityLabel(title)
        .accessibilityValue(shown)
    }
}

private struct Stepping: View {
    let title: String
    let kind: NumberSetting
    let setting: SettingsAsk.Setting
    let change: (String) -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            button("minus", up: false)
            Flap(text: shown, size: 26, height: 36, width: 46, turns: true)
            button("plus", up: true)
            if !kind.unit.isEmpty { Text(kind.unit).foregroundStyle(palette.quiet) }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(kind.spoken(setting.value) ?? setting.text)
        .accessibilityAdjustableAction { direction in
            if let next = kind.next(after: setting.value, up: direction == .increment) { change(next) }
        }
    }

    private var shown: String {
        kind.read(setting.value).map { $0.formatted(.number.precision(.fractionLength(0...1))) }
            ?? setting.text
    }

    private func button(_ symbol: String, up: Bool) -> some View {
        let next = kind.next(after: setting.value, up: up)
        return Button {
            if let next { change(next) }
        } label: {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 4)
        }
        .buttonStyle(PlainButton())
        .disabled(next == nil)
        .help(up ? "Increase \(title.lowercased())" : "Decrease \(title.lowercased())")
    }
}

/// The part of the day in which long renders run.
private struct HoursLine: View {
    let value: String
    let change: (String) -> Void
    private static let usual = "22:00-07:00"

    var body: some View {
        SettingsLine(
            title: "Limit long renders to set hours",
            detail: "Applies to renders with over 1 h left or no estimate"
        ) {
            Switch(title: "Limit long renders to set hours", isOn: value != "off") {
                change($0 ? Self.usual : "off")
            }
        }
        if value != "off" {
            let ends = value.split(separator: "-").map(String.init)
            SettingsLine(title: "Allowed hours", detail: nil) {
                HStack(spacing: 6) {
                    end("Long renders allowed from", ends.first ?? "") { change("\($0)-\(ends.last ?? "")") }
                    end("Long renders allowed until", ends.last ?? "") { change("\(ends.first ?? "")-\($0)") }
                }
            }
        }
    }

    private func end(_ title: String, _ time: String, _ change: @escaping (String) -> Void) -> some View {
        Choice(
            title: title, shown: Self.shown(time), options: Self.times.map { ($0, Self.shown($0)) },
            change: change)
    }

    static let times = (0..<24).map { ($0 < 10 ? "0\($0)" : "\($0)") + ":00" }

    /// The way the clock of this Mac reads.
    static func shown(_ time: String) -> String {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2,
            let date = Calendar.current.date(from: DateComponents(hour: parts[0], minute: parts[1]))
        else { return time }
        return Reading.time(date)
    }
}
