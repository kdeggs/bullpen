import ArgumentParser
import BullpenProtocol
import Foundation

struct PluginsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plugins", abstract: "Let Bullpen render frame by frame with more programs.",
        discussion: """
            A plug-in is a folder with a plugin.json and a driver. The driver is a program that runs on this Mac under \
            your account, so only add plug-ins you trust. Only the owner of this Mac can add or remove them.

              bullpen plugins add ~/Downloads/sample
              bullpen plugins remove Sample

            How to write one:  https://github.com/kdeggs/bullpen/blob/main/docs/plugins.md
            """, subcommands: [List.self, Add.self, Remove.self], defaultSubcommand: List.self)

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the plug-ins and their programs.")
        @OptionGroup var common: Common
        func run() async throws {
            let answer = try await Service.ask(PluginsAsk())
            if common.json { return try printJSON(answer) }
            Out.line(PluginsCommand.text(answer.plugins, .usual()))
        }
    }

    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a plug-in. Bullpen copies the folder, so you can move or delete the original.")
        @Argument(help: "The folder that contains plugin.json.") var folder: String
        @Flag(name: .long, help: "Replace a plug-in with the same name. The old one won't be kept.")
        var replace =
            false
        @OptionGroup var who: AsOption
        @OptionGroup var common: Common
        func run() async throws {
            let folder = JobOptions.whole(folder, in: FileManager.default.currentDirectoryPath)
            let answer = try await Service.ask(
                PluginsAsk(add: folder, replaces: replace ? true : nil, sender: who.sender))
            if common.json { return try printJSON(answer) }
            guard let plugin = answer.plugin else { return }
            Out.line(PluginsCommand.added(plugin, replaced: answer.replaced, .usual()))
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a plug-in, unless unfinished jobs still need it.")
        @Argument(help: "The name of the plug-in.") var name: String
        @OptionGroup var who: AsOption
        @OptionGroup var common: Common
        func run() async throws {
            let answer = try await Service.ask(PluginsAsk(remove: name, sender: who.sender))
            if common.json { return try printJSON(answer) }
            Out.line("Removed.")
        }
    }

    static func added(_ plugin: PluginReport, replaced: PluginReport?, _ style: Style) -> String {
        let what =
            replaced.map { "\(plugin.name) \(plugin.version) has replaced \($0.version)." }
            ?? "Added \(plugin.name) \(plugin.version)."
        return "\(style.good(what)) \(style.dim("It \(plugin.does)."))"
    }

    static func text(_ plugins: [PluginReport], _ style: Style) -> String {
        guard !plugins.isEmpty else { return "No plug-ins yet. To add one:  bullpen plugins add <folder>" }
        return plugins.map {
            "\(style.bold("\($0.name) \($0.version)"))\n  \(style.dim("It \($0.does)"))"
        }
        .joined(separator: "\n")
    }
}
