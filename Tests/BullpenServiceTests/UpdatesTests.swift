import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService
@testable import BullpenSetup

@Suite("New versions, as the service sees them")
struct UpdatesTests {
    private let root = URL(filePath: "/tmp/bullpen-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var home: BullpenHome { BullpenHome(environment: ["BULLPEN_HOME": root.path]) }
    private let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    private let asked = Shared(0)
    private let answer = Shared<Result<String, URLError>>(.success("1.1.0"))
    private let started = Shared([String]())

    private func updates(origin: String? = nil, running: String = "1.0.0") -> Updates {
        var feed = ReleaseFeed()
        feed.load = { [asked, answer] request in
            asked.withLock { $0 += 1 }
            let version = try answer.withLock { $0 }.get()
            let body = """
                {"tag_name": "v\(version)", "html_url": "https://github.com/kdeggs/bullpen/x", "body": "- New", "assets": [
                {"name": "Bullpen-\(version).zip", "size": 5,
                "browser_download_url": "https://github.com/kdeggs/bullpen/x.zip"}]}
                """
            return (
                Data(body.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        return Updates(
            home: home, origin: origin, feed: feed, running: running,
            clock: { [time] in time.withLock { $0 } },
            start: { [started] _, version in started.withLock { $0.append(version) } })
    }
    private func clean() { try? FileManager.default.removeItem(at: root) }

    @Test(
        "GitHub is asked once a day at most, also after a restart, and sooner only if it never heard the question"
    )
    func daily() async {
        defer { clean() }
        let first = updates()
        #expect(await first.report(looksDaily: false).lookedAt == nil)
        await first.lookIfDue()
        await first.lookIfDue()
        let report = await first.report(looksDaily: true)
        #expect(
            asked.withLock { $0 } == 1 && report.newest?.version == "1.1.0"
                && report.newest?.changes == ["New"])
        time.withLock { $0 += 86_000 }
        await updates().lookIfDue()
        #expect(asked.withLock { $0 } == 1)
        time.withLock { $0 += 500 }
        answer.withLock { $0 = .failure(URLError(.notConnectedToInternet)) }
        await updates().lookIfDue()
        #expect(asked.withLock { $0 } == 2)
        #expect(await first.report(looksDaily: true).problem?.hasPrefix("The update check failed") == true)
        #expect(await first.report(looksDaily: true).newest?.version == "1.1.0", "what was known stays known")
        time.withLock { $0 += 3000 }
        await updates().lookIfDue()
        #expect(asked.withLock { $0 } == 2)
        time.withLock { $0 += 700 }
        await updates().lookIfDue()
        #expect(asked.withLock { $0 } == 3)
        // The clock was years ahead for a while.
        time.withLock { $0 -= 400_000_000 }
        await updates().lookIfDue()
        #expect(asked.withLock { $0 } == 4)
    }

    @Test("GitHub isn't asked again and again if the answer can't be kept")
    func fullDrive() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // In place of the folder.
        try Data().write(to: home.updates)
        let updates = updates()
        for _ in 0..<3 { await updates.lookIfDue() }
        #expect(asked.withLock { $0 } == 1)
    }

    @Test("An app that was moved isn't taken for one that was built from source")
    func moved() async throws {
        defer { clean() }
        let app = InstalledRelease(app: root.appending(path: "Bullpen.app", directoryHint: .isDirectory))
        let updates = updates(origin: app.service.path(percentEncoded: false))
        await updates.look()
        let report = await updates.report(looksDaily: false)
        #expect(!report.isBuiltFromSource && report.movedFrom?.hasSuffix("/Bullpen.app/") == true)
        #expect(
            await #expect(throws: Problem.self) { try await updates.install("1.1.0") }?.message.contains(
                "any more") == true)
    }

    @Test("An app that comes back is what it was, and one that was replaced by hand asks for its service")
    func back() async throws {
        defer { clean() }
        // Signed by a real developer, as far as macOS is concerned.
        let real = URL(filePath: "/System/Applications/Calculator.app")
        let place = root.appending(path: "Bullpen.app", directoryHint: .isDirectory)
        let app = InstalledRelease(app: place)
        let updates = updates(origin: app.service.path(percentEncoded: false))
        #expect(await updates.report(looksDaily: false).movedFrom != nil)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Somebody is still copying it there.
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        #expect(await updates.report(looksDaily: false).isBuiltFromSource)
        try FileManager.default.removeItem(atPath: root.appending(path: "Bullpen.app").path)
        time.withLock { $0 += 31 }
        // A copy of it would lose its signature.
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "Bullpen.app").path, withDestinationPath: real.path)
        let report = await updates.report(looksDaily: false)
        #expect(!report.isBuiltFromSource && report.movedFrom == nil && report.appVersion == nil)

        let contents = place.appending(path: "Contents")
        try FileManager.default.removeItem(atPath: root.appending(path: "Bullpen.app").path)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": "1.1.0"], format: .xml, options: 0
        ).write(to: contents.appending(path: "Info.plist"))
        await updates.look()
        #expect(await updates.report(looksDaily: false).appVersion == "1.1.0")
        let problem = await #expect(throws: Problem.self) { try await updates.install("1.1.0") }
        #expect(problem?.message.hasSuffix("bullpen service install") == true)
    }

    @Test("Only a newer version is news")
    func newer() async {
        defer { clean() }
        await updates().look()
        #expect(await updates(running: "1.1.0").report(looksDaily: true).newest == nil)
        #expect(await updates(running: "1.2.0").report(looksDaily: true).newest == nil)
        #expect(await updates(running: "1.1.0-beta.1").report(looksDaily: true).newest != nil)
    }

    @Test("A copy that was built from source is left as it is")
    func source() async {
        defer { clean() }
        let updates = updates(origin: "/usr/local/libexec/bullpen/bullpend")
        await updates.look()
        #expect(await updates.report(looksDaily: false).isBuiltFromSource)
        let problem = await #expect(throws: Problem.self) { try await updates.install("1.1.0") }
        #expect(problem?.message.contains("built from source") == true && started.withLock { $0 }.isEmpty)
    }

    @Test("Only the version that was shown is installed, once, and only what is under way can be cancelled")
    func install() async throws {
        defer { clean() }
        // Signed by a real developer, as far as macOS is concerned.
        let app = InstalledRelease(app: URL(filePath: "/System/Applications/Calculator.app"))
        let updates = updates(origin: app.service.path(percentEncoded: false))
        #expect(
            await #expect(throws: Problem.self) { try await updates.install("1.1.0") }?.message.contains(
                "is the newest") == true)
        await updates.look()
        #expect(
            await #expect(throws: Problem.self) { try await updates.install("1.0.9") }?.message.contains(
                "is 1.1.0, and not 1.0.9") == true)
        // Nobody can change the apps of macOS, and Bullpen says so before anything is downloaded.
        #expect(await updates.report(looksDaily: false).blocked?.contains("can't change") == true)
        #expect(
            await #expect(throws: Problem.self) { try await updates.install("1.1.0") }?.message.contains(
                "can't change") == true)
        #expect(started.withLock { $0 }.isEmpty)
        #expect(
            await #expect(throws: Problem.self) { try await updates.callOff() }?.message
                == "There is no update to cancel")
        try UpdateFolder(home: home).keep(
            .init(.installing, "1.1.0", from: "1.0.0", at: time.withLock { $0 }))
        #expect(
            await #expect(throws: Problem.self) { try await updates.callOff() }?.message.contains("too late")
                == true)
        #expect(
            await #expect(throws: Problem.self) { try await updates.install("1.1.0") }?.message.contains(
                "already") == true)
    }

    @Test("Somebody else than the owner only asks, and the question ends when that version is there")
    func requests() async throws {
        defer { clean() }
        let store = try Store(folder: root)
        let engine = try Engine(store: store, mac: PretendMac()) { _ in
            throw NeverHappened(what: "a job started")
        }
        let requests = Requests(engine: engine, store: store)
        let codex = Sender(name: "Codex", project: "/one")
        let first = try requests.ask(update: "1.1.0", by: codex, why: "The wipe")
        let again = try requests.ask(update: "1.1.0", by: codex, why: "This shot needs the wipe")
        #expect(first.code == .needsApproval && first.request == 1 && again.request == 1)
        let open = try #require(try await requests.list().open.first)
        #expect(open.kind == .update && open.version == "1.1.0" && open.job == .noJob)
        #expect(open.why == "This shot needs the wipe" && Reading.question(open) == "Install Bullpen 1.1.0?")
        try await store.endUpdateRequests(running: "1.0.9")
        #expect(try store.openRequests().count == 1)
        // An answer that can't be carried out leaves the question open.
        let owner = Sender(name: "You", isPerson: true)
        await #expect(throws: Problem.self) {
            try await requests.answer(.init(request: 1, allows: true, sender: owner)) { _ in
                throw Problem(.notPossibleNow, "Not now")
            }
        }
        #expect(try store.openRequests().count == 1)
        try await store.endUpdateRequests(running: "1.1.0")
        #expect(try await requests.list().answered.first?.state == .expired)
        let late = await #expect(throws: Problem.self) {
            try await requests.answer(.init(request: 1, allows: true, sender: owner)) { _ in }
        }
        #expect(
            late?.message == "Request 1 is over, because that version is installed, or isn't offered any more"
        )
        _ = try requests.ask(update: "1.1.5", by: codex, why: nil)
        try await store.endUpdateRequests(running: "1.1.0") { $0 == "1.2.0" }
        #expect(try store.openRequests().isEmpty, "allowing it couldn't work any more")
        _ = try requests.ask(update: "1.2.0", by: codex, why: nil)
        #expect(
            try await requests.answer(.init(request: 3, allows: false, sender: owner)) { _ in }.state
                == .declined)
    }
}
