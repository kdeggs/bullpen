import AppKit
import BullpenProtocol
import SwiftUI

/// The plug-ins for render programs, with a way to add and to remove one.
struct PluginsBox: View {
    let queue: Queue
    @State private var asks: Ask?

    /// What somebody has to agree to first.
    enum Ask: Equatable {
        case add(PluginReport, from: String, replacing: PluginReport?)
        case remove(PluginReport)

        var title: String {
            switch self {
            case .add(let plugin, _, nil): "Add \(plugin.name) \(plugin.version)?"
            case .add(let plugin, _, let old?):
                "Replace \(old.name) \(old.version) with \(plugin.version)?"
            case .remove(let plugin): "Remove \(plugin.name)?"
            }
        }
        var detail: String {
            switch self {
            case .add(let plugin, let folder, let old):
                "A plug-in is a program that runs on this Mac under your account, so only add it if you trust where it comes from.\n\nIt \(plugin.does)."
                    + (old == nil ? "" : " The old version won't be kept.")
                    + "\n\n\((folder as NSString).abbreviatingWithTildeInPath)"
            case .remove(let plugin):
                "New jobs with \(plugin.programs.joined(separator: ", ")) won't render frame by frame any more. The frames you've already rendered aren't affected."
            }
        }
        var action: String {
            switch self {
            case .add(_, _, nil): "Add plug-in"
            case .add: "Replace plug-in"
            case .remove: "Remove plug-in"
            }
        }
    }

    var body: some View {
        SettingsBox(title: "Plug-ins") {
            ForEach(queue.plugins, id: \.name) { plugin in
                SettingsLine(title: "\(plugin.name) \(plugin.version)", detail: Self.detail(plugin)) {
                    Button("Remove") { asks = .remove(plugin) }.buttonStyle(PlainButton())
                        .accessibilityLabel("Remove \(plugin.name) \(plugin.version)")
                        .accessibilityHint(Self.detail(plugin))
                }
            }
            SettingsLine(title: "Other render programs", detail: "Blender and ffmpeg need no plug-in") {
                Button("Add plug-in") { choose() }.buttonStyle(PlainButton())
            }
        }
        .alert(
            asks?.title ?? "", isPresented: Binding(get: { asks != nil }, set: { if !$0 { asks = nil } }),
            presenting: asks
        ) { ask in
            Button(ask.action, role: isRemoval(ask) ? .destructive : nil) { Task { await perform(ask) } }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(ask.detail)
        }
    }

    static func detail(_ plugin: PluginReport) -> String { "R" + plugin.does.dropFirst() }

    private func isRemoval(_ ask: Ask) -> Bool {
        if case .remove = ask { true } else { false }
    }

    private func choose() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles) = (true, false)
        panel.message = "Choose the folder of the plug-in"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let folder = NewRender.whole(url.path(percentEncoded: false))
        Task {
            guard let found = await queue.look(atPlugin: folder), let plugin = found.plugin else { return }
            asks = .add(plugin, from: folder, replacing: found.replaced)
        }
    }

    private func perform(_ ask: Ask) async {
        switch ask {
        case .add(let plugin, let folder, let old):
            await queue.add(plugin: folder, replaces: old != nil, expects: plugin)
        case .remove(let plugin): await queue.remove(plugin: plugin.name)
        }
    }
}
