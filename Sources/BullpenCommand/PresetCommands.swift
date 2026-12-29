import ArgumentParser
import BullpenProtocol
import Foundation

struct PresetsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "presets", abstract: "Save options for jobs under a name, and use them again.",
        discussion: """
            What you type beside a preset counts first.

              bullpen presets save final --test-frames 1,120 --rest-in-background
              bullpen add --preset final -- blender -b opening.blend -a
              bullpen presets delete final
            """, subcommands: [List.self, Save.self, Delete.self], defaultSubcommand: List.self)

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the saved presets.")
        @OptionGroup var common: Common
        func run() async throws {
            let answer = try await Service.ask(PresetsAsk())
            if common.json { return try printJSON(answer) }
            Out.line(PresetsCommand.text(answer.presets, .usual()))
        }
    }

    struct Save: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save options under a name. One of the same name is replaced.")
        @Argument(help: "What to call it.") var name: String
        @OptionGroup var render: RenderOptions
        @OptionGroup var common: Common
        func run() async throws {
            let answer = try await Service.ask(PresetsAsk(preset: name, options: render.options))
            if common.json { return try printJSON(answer) }
            Out.line(
                "\(Style.usual().good("Saved.")) \(Style.usual().dim("bullpen add --preset \(CommandLineText.quoted([name])) -- <command>"))"
            )
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete a preset. Jobs that used it stay as they are.")
        @Argument(help: "The name of the preset.") var name: String
        @OptionGroup var common: Common
        func run() async throws {
            let answer = try await Service.ask(PresetsAsk(preset: name))
            if common.json { return try printJSON(answer) }
            Out.line("Deleted.")
        }
    }

    static func text(_ presets: [Preset], _ style: Style) -> String {
        guard !presets.isEmpty else {
            return "No presets yet. To save one:  bullpen presets save <name> --frames 1-240"
        }
        return presets.map {
            "\(style.bold($0.name))\n  \(style.dim(CommandLineText.quoted($0.options.typed)))"
        }
        .joined(separator: "\n")
    }
}
