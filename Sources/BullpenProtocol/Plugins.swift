import Foundation

/// A plug-in as clients see it: which programs it takes, so that their jobs render frame by frame.
public struct PluginReport: Codable, Hashable, Sendable {
    public var name: String
    public var version: String
    /// Command names in lowercase, without folders.
    public var programs: [String]
    /// Whether its jobs count as GPU jobs, unless they say something else.
    public var gpu: Bool
    /// Where its files are.
    public var folder: String

    public init(name: String, version: String, programs: [String], gpu: Bool, folder: String) {
        self.name = name
        self.version = version
        self.programs = programs
        self.gpu = gpu
        self.folder = folder
    }

    /// Whether both say the same about themselves, wherever their files are.
    public func isSame(as other: PluginReport) -> Bool {
        var other = other
        other.folder = folder
        return self == other
    }

    /// Whether the program in this command is one of its own.
    public func takes(_ command: [String]) -> Bool {
        guard let name = command.first?.split(separator: "/").last?.lowercased() else { return false }
        return programs.contains(name)
    }

    /// The end of a sentence that begins with its name.
    public var does: String {
        "renders \(programs.formatted(.list(type: .and).locale(Self.english))) frame by frame"
    }
    private static let english = Locale(identifier: "en_US")
}

/// The plug-ins, by name. With `add` or `remove`, that is done first.
///
/// A plug-in is a program that runs under the owner's account, so only the owner adds or removes one.
public struct PluginsAsk: Ask {
    public static let name = "plugins"
    /// The whole path of a folder with a `plugin.json`. The service copies it.
    public var add: String?
    /// Whether it may take the place of a plug-in with the same name.
    public var replaces: Bool?
    /// What somebody was shown and has agreed to. If the folder holds something else by now, nothing is added.
    public var expects: PluginReport?
    /// Only says what `add` would add. Nothing changes.
    public var onlyLooks: Bool?
    /// The name of a plug-in.
    public var remove: String?
    /// Needed for a change.
    public var sender: Sender?

    public init(
        add: String? = nil, replaces: Bool? = nil, expects: PluginReport? = nil, onlyLooks: Bool? = nil,
        remove: String? = nil, sender: Sender? = nil
    ) {
        self.expects = expects
        self.add = add
        self.replaces = replaces
        self.onlyLooks = onlyLooks
        self.remove = remove
        self.sender = sender
    }

    public struct Answer: Codable, Hashable, Sendable {
        public var plugins: [PluginReport]
        /// The one that `add` or `remove` named.
        public var plugin: PluginReport?
        /// The one that `add` has replaced, or would replace.
        public var replaced: PluginReport?
        public init(
            plugins: [PluginReport], plugin: PluginReport? = nil, replaced: PluginReport? = nil
        ) {
            self.plugins = plugins
            self.plugin = plugin
            self.replaced = replaced
        }
    }
}
