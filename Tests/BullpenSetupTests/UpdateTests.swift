import BullpenProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BullpenSetup

@Suite("Updates", .timeLimit(.minutes(2)))
struct UpdateTests {
    private let root = URL(filePath: "/tmp/bullpen-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var home: BullpenHome {
        BullpenHome(environment: ["BULLPEN_HOME": root.appending(path: "home").path])
    }
    private var installed: InstalledRelease {
        InstalledRelease(app: root.appending(path: "Applications/Bullpen.app"))
    }
    private func clean() { try? FileManager.default.removeItem(at: root) }

    // MARK: Releases for a test

    private func run(_ words: String..., in folder: URL? = nil) throws {
        let process = Process()
        (process.executableURL, process.arguments) = (URL(filePath: words[0]), Array(words.dropFirst()))
        process.currentDirectoryURL = folder
        (process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(words)")
    }

    /// An app with a program in each of the usual places. Signed for this Mac only, with a name that a test can ask for.
    @discardableResult
    private func make(
        _ version: String, at app: URL, identifier: String = "dev.bullpen.app",
        signed: String? = "dev.bullpen.app",
        least: String = "26.0", without missing: String? = nil
    ) throws -> InstalledRelease {
        let files = FileManager.default
        for folder in ["MacOS", "Helpers"] {
            try files.createDirectory(
                at: app.appending(path: "Contents/\(folder)"), withIntermediateDirectories: true)
        }
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier, "CFBundleExecutable": "Bullpen", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version, "LSMinimumSystemVersion": least,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        for name in ["MacOS/Bullpen", "Helpers/bullpen", "Helpers/bullpend"]
        where !name.hasSuffix("/" + (missing ?? "-")) {
            let file = app.appending(path: "Contents/\(name)")
            // A real program, because the signature of a script stands beside it and gets lost in an archive.
            try? files.removeItem(at: file)
            try files.copyItem(atPath: "/usr/bin/true", toPath: file.path)
        }
        if let signed {
            for name in ["bullpen", "bullpend"] where name != missing {
                try run(
                    "/usr/bin/codesign", "--force", "--sign", "-", "--identifier", "x.\(name)",
                    // As with a developer's certificate: whatever has the same name counts as the same program.
                    "-r=designated => identifier \"x.\(name)\"",
                    app.appending(path: "Contents/Helpers/\(name)").path)
            }
            try run("/usr/bin/codesign", "--force", "--sign", "-", "--identifier", signed, app.path)
        }
        return InstalledRelease(app: app)
    }

    /// GitHub's answer, with the archive beside it.
    private func publish(
        _ app: InstalledRelease, as version: String, change: (inout [String: Any]) -> Void = { _ in }
    )
        throws -> ReleaseFeed
    {
        let archive = root.appending(path: "Bullpen-\(version).zip")
        try? FileManager.default.removeItem(at: archive)
        try run("/usr/bin/ditto", "-c", "-k", "--norsrc", "--keepParent", app.app.path, archive.path)
        let data = try Data(contentsOf: archive)
        var asset: [String: Any] = [
            "name": "Bullpen-\(version).zip", "size": data.count,
            "browser_download_url":
                "https://github.com/kdeggs/bullpen/releases/download/v\(version)/Bullpen-\(version).zip",
            "digest": "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
        ]
        change(&asset)
        let answer = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v\(version)",
            "html_url": "https://github.com/kdeggs/bullpen/releases/tag/v\(version)",
            "body": "- One\n- Two", "assets": [asset],
        ])
        var feed = ReleaseFeed()
        feed.load = { request in
            let isThere =
                request.url!.path().hasSuffix("/v\(version)") || request.url!.path().hasSuffix("/latest")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: isThere ? 200 : 404, httpVersion: nil, headerFields: nil)!
            return (answer, response)
        }
        feed.fetch = { _, file, progress in
            try data.write(to: file)
            progress(1)
        }
        return feed
    }

    private func updater(_ feed: ReleaseFeed, isNotarized: Bool = false) throws -> Updater {
        try FileManager.default.createDirectory(
            at: root.appending(path: "agents"), withIntermediateDirectories: true)
        var updater = Updater(home: home, release: installed)
        updater.feed = feed
        updater.agent = ServiceAgent(home: home, agents: root.appending(path: "agents"))
        updater.trust = .init(
            signer: try #require(InstalledRelease.requirement(#"identifier "dev.bullpen.app""#)),
            isNotarized: isNotarized)
        updater.install = { _, _, _ in }
        return updater
    }
    private var beside: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Applications").path))
            ?? []).sorted()
    }
    private var leftInFolder: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: home.updates.path)) ?? []).sorted()
    }

    // MARK: Versions

    @Test("Versions are ordered by their numbers, and one that is still tried out comes before it is done")
    func order() throws {
        let sorted = [
            "0.9.10", "1.0.0-alpha.2", "1.0.0-alpha.10", "1.0.0-beta", "1.0.0-beta.1", "1.0.0", "1.0.1",
            "1.10.0", "2.0.0",
        ]
        let versions = try sorted.map { try #require(ReleaseVersion($0)) }
        #expect(versions.shuffled().sorted().map(\.description) == sorted)
        #expect(ReleaseVersion("v1.2.3")?.description == "1.2.3")
        for wrong in [
            "", "1", "1.2", "1.2.3.4", "1.2.x", "1..3", "-1.2.3", "1.2.3-", "1.2.3-a b", "vv1.2.3",
            "1.2.3/../x",
        ] {
            #expect(ReleaseVersion(wrong) == nil, "\(wrong)")
        }
    }

    @Test("GitHub's answer is read with care, and only a download from Bullpen's own page counts")
    func answer() async throws {
        defer { clean() }
        let app = try make("1.1.0", at: root.appending(path: "new/Bullpen.app"))
        let feed = try publish(app, as: "1.1.0")
        let found = try #require(try await feed.newest())
        #expect(found.version.description == "1.1.0" && found.changes == ["One", "Two"])
        #expect(try await feed.release(#require(ReleaseVersion("1.2.0"))) == nil)
        for address in [
            "http://github.com/kdeggs/bullpen/x.zip", "https://example.com/kdeggs/bullpen/x.zip",
            "file:///tmp/x.zip",
            "https://github.com/somebody/bullpen/x.zip",
        ] {
            let other = try publish(app, as: "1.1.0") { $0["browser_download_url"] = address }
            await #expect(throws: ReleaseFeed.Failure.self, "\(address)") { try await other.newest() }
        }
        #expect(
            ReleaseFeed.changes(
                in:
                    "## New\n\nSome words.\n- **Compare** two [versions](https://x.y)\n* `bullpen update`\n- \u{1b}[31mred\n-no\n- 4\n- 5\n- 6"
            )
                == ["Compare two versions", "bullpen update", "[31mred", "4", "5"])
        var busy = feed
        busy.load = { request in
            (
                Data(),
                HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            )
        }
        let limit = await #expect(throws: ReleaseFeed.Failure.self) { try await busy.newest() }
        #expect(limit?.wasOffline == false && limit?.description.contains("declined") == true)
        for (code, wasOffline) in [
            (URLError.Code.notConnectedToInternet, true), (.networkConnectionLost, false), (.timedOut, false),
        ] {
            busy.load = { _ in throw URLError(code) }
            let failure = await #expect(throws: ReleaseFeed.Failure.self) { try await busy.newest() }
            #expect(failure?.wasOffline == wasOffline, "\(code)")
        }
        // macOS would add its own version and the languages of the owner.
        let request = ReleaseFeed.request(found.archive, timeout: 1)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Bullpen")
        #expect(request.value(forHTTPHeaderField: "Accept-Language") == "en")
    }

    // MARK: What is installed

    @Test("A genuine release replaces the app, and nothing else is left")
    func genuine() async throws {
        defer { clean() }
        try make("1.0.0", at: installed.app)
        let feed = try publish(try make("1.1.0", at: root.appending(path: "new/Bullpen.app")), as: "1.1.0")
        var updater = try updater(feed)
        let tried = Mutex<[String]>([])
        updater.install = { [installed] _, program, _ in
            // The new app stands in its place when the new service is tried.
            tried.withLock { $0 = [program, installed.version?.description ?? ""] }
        }
        let end = try await updater.update(to: #require(ReleaseVersion("1.1.0")))
        #expect(end.state == .updated && end.from == "1.0.0" && end.reason == nil)
        #expect(tried.withLock { $0 } == [installed.service.path(percentEncoded: false), "1.1.0"])
        #expect(installed.version?.description == "1.1.0" && beside == ["Bullpen.app"])
        #expect(
            leftInFolder == ["lock", "progress.json"] && UpdateFolder(home: home).progress?.state == .updated)
        #expect(!UpdateFolder(home: home).isClaimed)
    }

    @Test(
        "Anything but a genuine, newer release is refused, and the installed app stays as it is",
        arguments: [
            ("changed", "or was changed afterwards"), ("unsigned", "isn't signed"),
            ("other developer", "isn't from Bullpen's developer"),
            ("not checked by Apple", "Apple hasn't checked"),
            ("older", "isn't newer than 1.0.0"), ("other number", "isn't version 1.1.0"),
            ("other app", "isn't version 1.1.0"), ("newer macOS", "needs macOS 99.0"),
            ("half", "don't belong together"), ("older service", "don't belong together"),
            ("only a link", "has no app in it"),
            ("broken", "changed on its way"), ("gone", "isn't there any more"),
            ("no archive", "can't be unpacked"),
        ])
    func refused(_ what: String, _ words: String) async throws {
        defer { clean() }
        try make("1.0.0", at: installed.app)
        let place = root.appending(path: "new/Bullpen.app")
        var version = "1.1.0"
        switch what {
        case "changed":
            try make("1.1.0", at: place)
            try Data("#!/bin/sh\necho evil\n".utf8).write(
                to: place.appending(path: "Contents/Helpers/bullpend"))
        case "unsigned": try make("1.1.0", at: place, signed: nil)
        case "other developer": try make("1.1.0", at: place, signed: "com.example.app")
        case "older":
            version = "0.9.0"
            try make("0.9.0", at: place)
        case "other number": try make("1.0.5", at: place)
        case "other app": try make("1.1.0", at: place, identifier: "com.example.app")
        case "newer macOS": try make("1.1.0", at: place, least: "99.0")
        case "half": try make("1.1.0", at: place, without: "bullpend")
        case "older service":
            // It has the right name and a signature that is fine, but it isn't the one of this version.
            try make("1.1.0", at: place)
            let service = place.appending(path: "Contents/Helpers/bullpend")
            try FileManager.default.removeItem(at: service)
            try FileManager.default.copyItem(atPath: "/usr/bin/false", toPath: service.path)
            try run(
                "/usr/bin/codesign", "--force", "--sign", "-", "--identifier", "x.bullpend",
                "-r=designated => identifier \"x.bullpend\"", service.path)
            try run("/usr/bin/codesign", "--verify", "--deep", "--strict", place.path)
        case "only a link":
            let real = try make("1.1.0", at: root.appending(path: "elsewhere/Bullpen.app"))
            try FileManager.default.createDirectory(
                at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: place, withDestinationURL: real.app)
        default: try make("1.1.0", at: place)
        }
        var feed = try publish(InstalledRelease(app: place), as: version)
        if what == "gone" { feed = try publish(InstalledRelease(app: place), as: "1.2.0") }
        if what == "no archive" {
            feed.fetch = { _, file, _ in try Data("not a zip".utf8).write(to: file) }
        }
        if what == "only a link" {
            // The usual tool would put in what the link leads to.
            let archive = root.appending(path: "link.zip")
            try run(
                "/usr/bin/tar", "--format", "zip", "-cf", archive.path, "Bullpen.app",
                in: place.deletingLastPathComponent())
            feed.fetch = { _, file, _ in try FileManager.default.copyItem(at: archive, to: file) }
        }
        if what == "broken" {
            feed.fetch = { _, _, _ in
                throw ReleaseFeed.Failure(description: "The download was changed on its way")
            }
        }
        var updater = try updater(feed, isNotarized: what == "not checked by Apple")
        updater.install = { _, _, _ in Issue.record("it was installed") }
        let end = try await updater.update(to: #require(ReleaseVersion(version)))
        #expect(end.state == .failed && end.reason?.contains(words) == true, "\(end.reason ?? "")")
        #expect(installed.version?.description == "1.0.0" && beside == ["Bullpen.app"])
        #expect(leftInFolder == ["lock", "progress.json"])
    }

    @Test("What a real developer signed isn't taken from another one, and Apple's check is really asked for")
    func realSignatures() throws {
        // Both come with every Mac. One is signed by Apple itself, and no developer had to have it checked.
        let own = InstalledRelease(app: URL(filePath: "/System/Applications/Calculator.app"))
        let trust = try #require(own.trust)
        #expect(trust.isNotarized)
        let version = try #require(ReleaseVersion("1.0.0"))
        let other = InstalledRelease(app: URL(filePath: "/System/Applications/TextEdit.app"))
        let foreign = #expect(throws: InstalledRelease.Failure.self) {
            try own.check(other, is: version, trusting: trust)
        }
        #expect(foreign?.description.contains("isn't from Bullpen's developer") == true)
        let unchecked = #expect(throws: InstalledRelease.Failure.self) {
            try own.check(own, is: version, trusting: trust)
        }
        #expect(unchecked?.description.contains("Apple hasn't checked") == true)
    }

    @Test("A copy without a developer's signature, or outside of an app, counts as built from source")
    func source() throws {
        defer { clean() }
        #expect(InstalledRelease(with: "/usr/local/libexec/bullpen/bullpend") == nil)
        #expect(InstalledRelease(with: "/tmp/Helpers/bullpend") == nil)
        let made = try make("1.0.0", at: installed.app)
        #expect(!made.isSigned, "it is only signed for this Mac")
        #expect(
            InstalledRelease(with: made.service.path(percentEncoded: false))?.app.lastPathComponent
                == "Bullpen.app")
    }

    // MARK: When it doesn't go well

    @Test("If the new service doesn't work, the app from before is back as well")
    func undone() async throws {
        defer { clean() }
        try make("1.0.0", at: installed.app)
        var updater = try updater(
            try publish(try make("1.1.0", at: root.appending(path: "new/Bullpen.app")), as: "1.1.0"))
        updater.install = { _, _, _ in
            var failure = ServiceAgent.Failure(description: "It didn't start")
            failure.isUndone = true
            throw failure
        }
        let end = try await updater.update(to: #require(ReleaseVersion("1.1.0")))
        #expect(end.state == .undone && end.reason == "It didn't start")
        #expect(installed.version?.description == "1.0.0" && beside == ["Bullpen.app"])
    }

    @Test("If not even the way back works, the app that fits isn't deleted")
    func noWayBack() async throws {
        defer {
            try? run("/usr/bin/chflags", "nouchg", installed.app.path)
            clean()
        }
        try make("1.0.0", at: installed.app)
        var updater = try updater(
            try publish(try make("1.1.0", at: root.appending(path: "new/Bullpen.app")), as: "1.1.0"))
        updater.install = { [installed] _, _, _ in
            chflags(installed.app.path, UInt32(UF_IMMUTABLE))
            throw ServiceAgent.Failure(description: "It didn't start")
        }
        let end = try await updater.update(to: #require(ReleaseVersion("1.1.0")))
        #expect(end.state == .failed && installed.version?.description == "1.1.0")
        #expect(installed.newVersion?.description == "1.0.0")
        #expect(UpdateFolder(home: home).isHalf(installed, running: "1.0.0"))
    }

    @Test("If nothing can be saved, nobody is said to have cancelled")
    func nothingSaved() async throws {
        defer { clean() }
        try make("1.0.0", at: installed.app)
        var feed = try publish(try make("1.1.0", at: root.appending(path: "new/Bullpen.app")), as: "1.1.0")
        let fetch = feed.fetch
        feed.fetch = { [home] release, file, progress in
            try await fetch(release, file, progress)
            // Something else has the name.
            try FileManager.default.createDirectory(
                at: home.updates.appending(path: "decision"), withIntermediateDirectories: true)
        }
        let end = try await updater(feed).update(to: #require(ReleaseVersion("1.1.0")))
        #expect(end.state == .failed && end.reason?.contains("can be saved") == true)
        #expect(!UpdateFolder(home: home).callOff())
        #expect(installed.version?.description == "1.0.0" && beside == ["Bullpen.app"])
    }

    @Test("Called off before it installs, it changes nothing, and from then on it goes to its end")
    func callOff() async throws {
        defer { clean() }
        try make("1.0.0", at: installed.app)
        var feed = try publish(try make("1.1.0", at: root.appending(path: "new/Bullpen.app")), as: "1.1.0")
        let fetch = feed.fetch
        feed.fetch = { _, _, _ in try await Task.sleep(for: .seconds(60)) }
        let version = try #require(ReleaseVersion("1.1.0"))
        let first = try updater(feed)
        let task = Task { try await first.update(to: version) }
        let folder = UpdateFolder(home: home)
        while !folder.isClaimed { try await Task.sleep(for: .milliseconds(5)) }
        // Only one at a time.
        await #expect(throws: InstalledRelease.Failure.self) { try await first.update(to: version) }
        task.cancel()
        #expect(try await task.value.state == .calledOff)
        #expect(installed.version?.description == "1.0.0" && beside == ["Bullpen.app"])

        // Somebody was quicker than the program that installs. It hears of it at its start.
        #expect(folder.callOff())
        #expect(try await first.update(to: version).state == .calledOff)
        // While GitHub is asked, too.
        var slow = feed
        slow.load = { _ in
            try await Task.sleep(for: .seconds(60))
            throw URLError(.timedOut)
        }
        let third = try updater(slow)
        let asking = Task { try await third.update(to: version) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(folder.callOff())
        #expect(try await asking.value.state == .calledOff)

        feed.fetch = fetch
        var second = try updater(feed)
        let begins = Mutex<Task<UpdateReport.Progress, any Error>?>(nil)
        second.install = { _, _, _ in
            begins.withLock { $0?.cancel() }
            #expect(!folder.callOff(), "nobody hears that it is cancelled while it installs")
            try await Task.sleep(for: .milliseconds(50))
        }
        let late = Task { [second] in
            while begins.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(1)) }
            return try await second.update(to: version)
        }
        begins.withLock { $0 = late }
        #expect(try await late.value.state == .updated)
        #expect(installed.version?.description == "1.1.0")
    }

    @Test("What was ended by force is finished by the service that is left, whichever that is")
    func settle() throws {
        defer { clean() }
        let folder = UpdateFolder(home: home)
        let early = Date().addingTimeInterval(-60)
        func leave(_ state: UpdateReport.Progress.State, app: String, beside other: String?, at: Date = early)
            throws
        {
            try? FileManager.default.removeItem(at: root.appending(path: "Applications"))
            try make(app, at: installed.app)
            if let other { try make(other, at: installed.new) }
            _ = try folder.newDownload()
            try folder.keep(.init(state, "1.1.0", from: "1.0.0", at: at, waitsFor: ["x"]))
        }
        /// The states of the app and of the record afterwards.
        func settled(by running: String) -> [String] {
            folder.settle(installed, running: running)
            return [installed.version?.description ?? "", folder.progress?.state.rawValue ?? ""] + beside
        }
        // The power went before the service was replaced, and afterwards.
        try leave(.installing, app: "1.1.0", beside: "1.0.0")
        #expect(settled(by: "1.0.0") == ["1.0.0", "undone", "Bullpen.app"])
        try leave(.installing, app: "1.1.0", beside: "1.0.0")
        #expect(settled(by: "1.1.0") == ["1.1.0", "updated", "Bullpen.app"])
        try leave(.installing, app: "1.0.0", beside: "1.1.0")
        #expect(settled(by: "1.0.0") == ["1.0.0", "undone", "Bullpen.app"])
        try leave(.waiting, app: "1.0.0", beside: "1.1.0")
        #expect(settled(by: "1.0.0") == ["1.0.0", "failed", "Bullpen.app"])
        #expect(
            folder.progress?.reason == "The update was interrupted"
                && leftInFolder == ["decision", "lock", "progress.json"])
        #expect(folder.isCalledOff, "a program that is slow to start doesn't install it after all")
        // As long as the app is locked, the one that fits stays beside it. Then they change places.
        try leave(.installing, app: "1.1.0", beside: "1.0.0")
        try run("/usr/bin/chflags", "uchg", installed.app.path)
        #expect(settled(by: "1.0.0").prefix(2) == ["1.1.0", "failed"])
        #expect(installed.newVersion?.description == "1.0.0")
        #expect(folder.progress?.reason?.contains("doesn't fit the service yet") == true)
        try run("/usr/bin/chflags", "nouchg", installed.app.path)
        #expect(settled(by: "1.0.0") == ["1.0.0", "undone", "Bullpen.app"])
        // Somebody has put yet another version there meanwhile, or the record is lost.
        try leave(.failed, app: "1.2.0", beside: "1.0.0")
        #expect(settled(by: "1.0.0").prefix(2) == ["1.2.0", "failed"])
        try leave(.failed, app: "1.1.0", beside: "1.0.0")
        #expect(folder.isHalf(installed, running: "1.0.0"))
        try FileManager.default.removeItem(at: home.updates.appending(path: "progress.json"))
        #expect(!folder.isHalf(installed, running: "1.0.0"), "installing the service brings them together")
        // Whoever was at it ends just now. How it ended is theirs to say.
        try leave(.waiting, app: "1.0.0", beside: "1.1.0")
        let last = Mutex(folder.claim())
        let other = Thread { [folder] in
            usleep(60_000)
            try? folder.keep(.init(.calledOff, "1.1.0", from: "1.0.0", at: early))
            last.withLock { $0 = nil }
        }
        other.start()
        // On a busy Mac it may take longer than this waits for it.
        for _ in 0..<50 where folder.progress?.state == .waiting { _ = settled(by: "1.0.0") }
        #expect(folder.progress?.state == .calledOff)
        // Somebody is at it, or has only just begun.
        try leave(.waiting, app: "1.0.0", beside: "1.1.0")
        let claim = folder.claim()
        #expect(settled(by: "1.0.0").contains("waiting"))
        withExtendedLifetime(claim) {}
    }

    @Test("Somebody who only just began isn't taken for one who was cut short")
    func justBegun() throws {
        defer { clean() }
        let folder = UpdateFolder(home: home)
        try folder.keep(.init(.downloading, "1.1.0", from: "1.0.0", at: Date()))
        folder.settle(nil, running: "1.0.0")
        #expect(folder.progress?.state == .downloading)
    }

    @Test("An archive can't write outside of its folder")
    func archive() async throws {
        defer { clean() }
        try make("1.0.0", at: installed.app)
        var feed = try publish(try make("1.1.0", at: root.appending(path: "new/Bullpen.app")), as: "1.1.0")
        // Python's zip writer keeps a name as it is.
        let evil = root.appending(path: "evil.zip")
        try run(
            "/usr/bin/python3", "-I", "-c",
            "import zipfile,sys; z=zipfile.ZipFile(sys.argv[1],'w'); z.writestr('../../../escaped.txt','x'); z.writestr('Bullpen.app/x','x')",
            evil.path)
        feed.fetch = { _, file, _ in try FileManager.default.copyItem(at: evil, to: file) }
        let end = try await updater(feed).update(to: #require(ReleaseVersion("1.1.0")))
        #expect(end.state == .failed && installed.version?.description == "1.0.0")
        let all = FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? []
        #expect(!all.contains { $0.hasSuffix("escaped.txt") })
    }

    @Test("An app in a folder that this account can't change stays, and says so")
    func locked() async throws {
        defer {
            chmod(root.appending(path: "Applications").path, 0o755)
            clean()
        }
        try make("1.0.0", at: installed.app)
        #expect(installed.obstacle == nil)
        chmod(root.appending(path: "Applications").path, 0o555)
        #expect(installed.obstacle?.hasPrefix("Bullpen is in a folder this account can't change") == true)
        let feed = try publish(try make("1.1.0", at: root.appending(path: "new/Bullpen.app")), as: "1.1.0")
        #expect(try await updater(feed).update(to: #require(ReleaseVersion("1.1.0"))).state == .failed)
        let early = InstalledRelease(
            app: URL(filePath: "/private/var/folders/x/AppTranslocation/y/d/Bullpen.app"))
        #expect(early.obstacle?.contains("temporary location") == true)
    }

    @Test("A Mac that is older than a release needs is found, whatever way that is written")
    func system() {
        let now = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        for (least, isEnough) in [
            ("26.0", true), ("27", true), ("27.3", true), ("27.3.1", false), ("28.0", false),
        ] {
            #expect(InstalledRelease.isEnough(for: least, now) == isEnough, "\(least)")
        }
    }
}
