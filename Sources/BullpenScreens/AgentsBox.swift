import BullpenProtocol
import BullpenSetup
import SwiftUI

extension EnvironmentValues {
    /// The guide for agents in the owner's folder. Pictures and tests have one of their own.
    @Entry public var agentGuide = AgentGuide(home: BullpenHome())
}

/// One switch for each agent that can learn how to use Bullpen.
struct AgentsBox: View {
    @Environment(\.agentGuide) private var guide
    @Environment(\.palette) private var palette
    @State private var states: [AgentGuide.Agent: AgentGuide.State] = [:]
    @State private var asks: Ask?
    @State private var problem: String?

    /// What somebody has to agree to first.
    struct Ask: Identifiable {
        var agent: AgentGuide.Agent
        var turnsOn: Bool
        var state: AgentGuide.State
        var id: String { "\(agent.rawValue)-\(turnsOn)" }
    }

    var body: some View {
        SettingsBox(title: "AI agents") {
            ForEach(AgentGuide.Agent.allCases, id: \.self) { agent in
                let state = states[agent] ?? guide.state(of: agent)
                SettingsLine(
                    title: agent.title,
                    detail: Self.words(state, isFromAnotherVersion: guide.isFromAnotherVersion(agent))
                ) {
                    HStack(spacing: 8) {
                        if state == .outdated {
                            Button("Update") { asks = Ask(agent: agent, turnsOn: true, state: state) }
                                .buttonStyle(PlainButton())
                                .accessibilityLabel("Update the guide for \(agent.title)")
                        }
                        Switch(title: agent.title, isOn: state != .off && state != .foreign) {
                            change(agent, $0)
                        }
                    }
                }
            }
            if let problem {
                Text(problem).font(.small).foregroundStyle(palette.amber)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
            }
        }
        // Another window or the command may have changed them.
        .task {
            while !Task.isCancelled {
                look()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(item: $asks) { ask in
            GuideSheet(ask: ask, file: guide.file(for: ask.agent).path(percentEncoded: false)) { agreed in
                asks = nil
                if agreed { perform(ask) }
            }
            .modifier(Looks())
        }
    }

    static func words(_ state: AgentGuide.State, isFromAnotherVersion: Bool) -> String {
        switch state {
        case .off: "Guide not installed"
        case .on: "Guide installed"
        case .byHand: "Guide added by hand"
        case .outdated: "Guide from another version of Bullpen"
        case .edited:
            isFromAnotherVersion ? "Guide edited, from another version of Bullpen" : "Guide edited"
        case .foreign: "Another guide already exists at this path"
        }
    }

    private func look() {
        let now = Dictionary(
            uniqueKeysWithValues: AgentGuide.Agent.allCases.map { ($0, guide.state(of: $0)) })
        if states != now { states = now }
    }

    private func change(_ agent: AgentGuide.Agent, _ isOn: Bool) {
        let ask = Ask(agent: agent, turnsOn: isOn, state: guide.state(of: agent))
        // Taking away exactly what was added needs no question.
        if !isOn, ask.state != .edited { perform(ask) } else { asks = ask }
    }

    private func perform(_ ask: Ask) {
        problem = nil
        do {
            // Only what they were asked about may go. If it has changed since, it stays, and they hear why.
            if ask.turnsOn {
                try guide.turnOn(ask.agent, replacing: ask.state == .foreign || ask.state == .edited)
            } else {
                try guide.turnOff(ask.agent, removingEdited: ask.state == .edited)
            }
        } catch { problem = (error as? ServiceAgent.Failure)?.description ?? error.localizedDescription }
        look()
    }
}

/// Shows the guide before it is added, or asks before one with changes goes.
struct GuideSheet: View {
    let ask: AgentsBox.Ask
    let file: String
    let answer: (Bool) -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            Text(file.replacing(NSHomeDirectory(), with: "~", maxReplacements: 1))
                .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            if ask.turnsOn {
                ScrollView {
                    Text(AgentGuide.text)
                        .font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                .frame(height: 380)
                .background(palette.box)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { answer(false) }.buttonStyle(PlainButton()).keyboardShortcut(.cancelAction)
                Button(action) { answer(true) }.buttonStyle(PlainButton(isOn: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640)
        .background(palette.panel)
    }

    private var replaces: Bool { ask.state == .foreign || ask.state == .edited }
    private var title: String {
        ask.turnsOn ? "Add the guide for \(ask.agent.title)?" : "Remove the guide you changed?"
    }
    private var detail: String {
        guard ask.turnsOn else { return "Removing the guide also deletes your changes." }
        return replaces
            ? "This replaces the file that's there now, and the old one won't be kept."
            : "This adds one file that new sessions can read. Bullpen updates it automatically unless you edit it, and turning the switch off removes it again."
    }
    private var action: String {
        ask.turnsOn
            ? (replaces ? "Replace guide" : ask.state == .outdated ? "Update guide" : "Add guide")
            : "Remove guide"
    }
}
