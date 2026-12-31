import BullpenProtocol
import Foundation
import Security

/// Bullpen as it is downloaded: one app that has the command and the service in it, so that all three are always the same
/// version.
public struct InstalledRelease: Hashable, Sendable {
    public struct Failure: Error, Hashable, Sendable, CustomStringConvertible {
        public var description: String
    }

    public let app: URL
    private static let folder = "Contents/Helpers"
    var service: URL { app.appending(path: "\(Self.folder)/bullpend") }
    public var command: URL { app.appending(path: "\(Self.folder)/bullpen") }

    /// - Parameter program: A program of Bullpen. `nil` if it isn't in an app, as in a copy that was built from source.
    public init?(with program: String) {
        let parts = URL(filePath: program).resolvingSymlinksInPath().pathComponents
        guard parts.count > 4,
            Array(parts.suffix(3).prefix(2)) == Self.folder.split(separator: "/").map(String.init),
            parts[parts.count - 4].hasSuffix(".app")
        else { return nil }
        app = URL(
            filePath: "/" + parts.dropFirst().dropLast(3).joined(separator: "/"), directoryHint: .isDirectory)
    }

    init(app: URL) { self.app = app }

    /// Where a new version stands before it takes the place of this one, and where this one goes. Uninstalling knows
    /// these names.
    var new: URL { app.deletingLastPathComponent().appending(path: ".\(InstalledApp.identifier).new") }
    var old: URL { app.deletingLastPathComponent().appending(path: ".\(InstalledApp.identifier).old") }

    public var version: ReleaseVersion? {
        (info?["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init)
    }
    /// Of the one that stands beside it.
    var newVersion: ReleaseVersion? { InstalledRelease(app: new).version }
    private var info: [String: Any]? { list("Contents/Info.plist") }
    private func list(_ name: String) -> [String: Any]? {
        (try? Data(contentsOf: app.appending(path: name))).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
    }
    /// Somebody may have moved it since the service was installed from it.
    public var isThere: Bool { FileManager.default.fileExists(atPath: Self.path(app)) }

    // MARK: Whose it is

    /// What makes another version genuine.
    struct Trust: @unchecked Sendable {
        /// Who has to have signed it.
        var signer: SecRequirement
        /// Whether Apple has to have checked it.
        var isNotarized = true
    }

    /// The next version has to be signed by whoever signed this one. `nil` if nobody has, as in a copy that was built from
    /// source.
    var trust: Trust? {
        if let signer = Rehearsal.signer.flatMap(Self.requirement) {
            return Trust(signer: signer, isNotarized: false)
        }
        guard let code = Self.code(at: app),
            Self.requirement("anchor apple generic").map({ Self.check(code, $0) }) == 0
        else { return nil }
        var requirement: SecRequirement?
        SecCodeCopyDesignatedRequirement(code, [], &requirement)
        return requirement.map { Trust(signer: $0) }
    }
    /// Whether an update may replace it.
    public var isSigned: Bool { trust != nil }

    /// macOS runs a downloaded app from a hidden place until somebody has moved it.
    var isInTemporaryPlace: Bool { app.path(percentEncoded: false).contains("/AppTranslocation/") }

    /// Why this account can't replace it.
    public var obstacle: String? {
        let folder = app.deletingLastPathComponent().path(percentEncoded: false)
        guard !isInTemporaryPlace else {
            return
                "macOS is running Bullpen from a temporary location, because it hasn't been moved since the download. Move it to the Applications folder in your home folder and open it from there. Bullpen then shows how to connect it again."
        }
        guard access(folder, W_OK) == 0, access(app.path(percentEncoded: false), W_OK) == 0 else {
            return
                "Bullpen is in a folder this account can't change. Move it to the Applications folder in your home folder, or ask whoever manages this Mac."
        }
        return nil
    }

    /// Whether another app is a genuine newer version of this one.
    ///
    /// - Parameter version: The one it says it is.
    func check(_ other: InstalledRelease, is version: ReleaseVersion, trusting trust: Trust?) throws {
        guard let trust else {
            throw Failure(description: "This copy was built from source, so it isn't replaced")
        }
        // A link would lead to whatever stands at its end, now or later.
        guard
            (try? FileManager.default.attributesOfItem(atPath: Self.path(other.app)))?[.type]
                as? FileAttributeType == .typeDirectory,
            let code = Self.code(at: other.app)
        else {
            throw Failure(description: "The download has no app in it, so nothing was installed")
        }
        guard Self.check(code, nil) == errSecSuccess else {
            throw Failure(
                description: "The download isn't signed, or was changed afterwards, so nothing was installed")
        }
        guard Self.check(code, trust.signer) == errSecSuccess else {
            throw Failure(
                description: "The download isn't from Bullpen's developer, so nothing was installed")
        }
        if trust.isNotarized {
            guard let notarized = Self.requirement("notarized"), Self.check(code, notarized) == errSecSuccess
            else {
                throw Failure(description: "Apple hasn't checked the download, so nothing was installed")
            }
        }
        guard other.hasSealedPrograms else {
            throw Failure(
                description: "The programs in the download don't belong together, so nothing was installed")
        }
        // Only now, because until here everything in it could have been made up.
        guard other.info?["CFBundleIdentifier"] as? String == InstalledApp.identifier,
            other.version == version
        else {
            throw Failure(description: "The download isn't version \(version), so nothing was installed")
        }
        if let mine = self.version, version <= mine {
            throw Failure(
                description: "Version \(version) isn't newer than \(mine), so nothing was installed")
        }
        if let least = other.info?["LSMinimumSystemVersion"] as? String, !Self.isEnough(for: least) {
            throw Failure(
                description: "Version \(version) needs macOS \(least) or newer, so nothing was installed")
        }
        for program in [other.service, other.command]
        where !FileManager.default.isExecutableFile(atPath: program.path(percentEncoded: false)) {
            throw Failure(description: "The download isn't complete, so nothing was installed")
        }
    }

    /// The signature of an app only says who has to have signed the programs in it, and an older one is by the same
    /// developer. The seal also names each one exactly.
    private var hasSealedPrograms: Bool {
        let sealed = (list("Contents/_CodeSignature/CodeResources")?["files2"] as? [String: Any] ?? [:])
            .compactMapValues { ($0 as? [String: Any])?["cdhash"] as? Data }
        guard sealed["Helpers/bullpen"] != nil, sealed["Helpers/bullpend"] != nil else { return false }
        return sealed.allSatisfy { name, hash in
            var facts: CFDictionary?
            guard let code = Self.code(at: app.appending(path: "Contents/\(name)")),
                SecCodeCopySigningInformation(code, [], &facts) == errSecSuccess
            else { return false }
            return (facts as? [String: Any])?[kSecCodeInfoUnique as String] as? Data == hash
        }
    }

    static func isEnough(
        for least: String, _ now: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    )
        -> Bool
    {
        let wanted = least.split(separator: ".").map { Int($0) ?? 0 }
        let own = [now.majorVersion, now.minorVersion, now.patchVersion]
        return !own.lexicographicallyPrecedes((wanted + [0, 0, 0]).prefix(3))
    }

    static func requirement(_ text: String) -> SecRequirement? {
        var requirement: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
            ? requirement : nil
    }
    private static func code(at app: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        return SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess ? code : nil
    }
    /// Reads every file of it.
    private static func check(_ code: SecStaticCode, _ requirement: SecRequirement?) -> OSStatus {
        let all = kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: all), requirement)
    }

    // MARK: Changing places

    /// Lets the version in `new` and this one change places, in one step. Doing it again undoes it.
    func swap() throws {
        guard renamex_np(Self.path(new), Self.path(app), UInt32(RENAME_SWAP)) == 0 else {
            throw Failure(description: "The app can't be replaced: \(String(cString: strerror(errno)))")
        }
        Self.flush(app.deletingLastPathComponent(), F_FULLFSYNC)
    }
    /// Until its files are really on the drive, a power cut could leave an empty app in place of a good one.
    func flush() {
        let all = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)
        while let file = all?.nextObject() as? URL { Self.flush(file, F_BARRIERFSYNC) }
        Self.flush(app, F_FULLFSYNC)
    }
    private static func flush(_ url: URL, _ how: Int32) {
        let file = open(path(url), O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard file >= 0 else { return }
        if fcntl(file, how) != 0 { fsync(file) }
        close(file)
    }
    /// Deletes what an update left beside the app.
    func tidy() {
        // A new name first, because half an app in the usual place would look like one that is ready.
        try? FileManager.default.removeItem(at: old)
        if rename(Self.path(new), Self.path(old)) == 0 { try? FileManager.default.removeItem(at: old) }
    }
    /// Deletes the app itself, and the link to its command. It must not run any more.
    public func remove(user: URL = .homeDirectory) throws {
        let link = CommandLink(to: self, user: user)
        do { try link.turnOff() } catch { throw Failure(description: "\(error)") }
        tidy()
        guard info?["CFBundleIdentifier"] as? String == InstalledApp.identifier else { return }
        guard rename(Self.path(app), Self.path(old)) == 0 else {
            throw Failure(description: "The app can't be deleted: \(String(cString: strerror(errno)))")
        }
        try FileManager.default.removeItem(at: old)
    }

    private static func path(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
