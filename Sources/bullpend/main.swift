import BullpenMac
import BullpenProtocol
import BullpenService
import BullpenSetup
import Darwin
import Foundation

// The background service. launchd starts it, and it owns the queue.

if CommandLine.arguments.contains("--version") {
    print("bullpend \(Bullpen.version)")
    exit(0)
}

// `bullpen uninstall` asks for this, after the service has ended.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--remove-data" {
    do {
        let ask = try Wire.decoder.decode(RemovalAsk.self, from: Data(CommandLine.arguments[2].utf8))
        let report = try await Removal.run(BullpenHome(), ask)
        print(String(decoding: try Wire.encode(report), as: UTF8.self))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        exit(1)
    }
}

func say(_ text: String) {
    FileHandle.standardError.write(Data("\(Date().formatted(.iso8601)) \(text)\n".utf8))
}

// Every client and every render needs a few open files.
var files = rlimit()
if getrlimit(RLIMIT_NOFILE, &files) == 0 {
    files.rlim_cur = min(files.rlim_max, 8192)
    setrlimit(RLIMIT_NOFILE, &files)
}

let home = BullpenHome()
let versions = Versions(home: home)
do {
    let isOnTrial = try versions.settle(
        running: Bundle.main.executableURL?.resolvingSymlinksInPath().path(percentEncoded: false))
    let store = try Store(folder: home.folder)
    let workshop = try Workshop(
        home: home, store: store, environment: ProcessInfo.processInfo.environment)
    let settings = try Settings(from: store, totalMemory: Int64(ProcessInfo.processInfo.physicalMemory))
    let engine = try Engine(store: store, settings: settings) { try workshop.stage($0) }
    let listener = try Listener(home.socket)
    let macmon = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
        .appending(path: "macmon").path(percentEncoded: false)
    let station = MacStation(
        macmon: macmon.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil })
    // Whoever installed this version may still go back to the one before. Until it is sure that this one stays, nothing
    // starts, so that no frame gets lost with a queue that is put back.
    if isOnTrial {
        await engine.setOnTrial(true)
        Task {
            // An install takes a minute at most. If this version still runs after that, it works, and the install was
            // interrupted.
            let end = ContinuousClock.now + .seconds(90)
            while versions.isOnTrial {
                try? await Task.sleep(for: .milliseconds(500))
                if ContinuousClock.now > end { try? versions.confirm() }
            }
            await engine.setOnTrial(false)
        }
    }
    say("Bullpen \(Bullpen.version) is ready")

    // Renders that go on by themselves are found again by the next service.
    let signals = [SIGTERM, SIGINT].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler {
            say("Bullpen stops")
            listener.close()
            exit(0)
        }
        source.resume()
        return source
    }

    Task {
        while true {
            if await engine.isBusy { await engine.decide() }
            try? await Task.sleep(for: .seconds(3))
        }
    }
    let copies = Copies(store: store)
    Task(priority: .utility) {
        while true {
            // A version on trial may still be undone, and then nobody would know what it copied.
            let isMore = isOnTrial && versions.isOnTrial ? false : await copies.copyDue()
            if !isMore { try? await Task.sleep(for: .seconds(3)) }
        }
    }
    let updates = Updates(home: home, environment: ProcessInfo.processInfo.environment)
    Task(priority: .utility) {
        while true {
            // A version on trial may still go, and then the one before finishes this.
            if !(isOnTrial && versions.isOnTrial) {
                await updates.settle()
                try? await store.endUpdateRequests(running: updates.running) { await updates.offers($0) }
                if await engine.settings.looksForUpdates { await updates.lookIfDue() }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }
    Task(priority: .utility) {
        // A version on trial may still go, and the guide has to fit the one that stays.
        while isOnTrial && versions.isOnTrial { try? await Task.sleep(for: .seconds(1)) }
        for agent in AgentGuide(home: home, user: AgentGuide.userFolder).updateOutdated() {
            say("Updated the guide for \(agent.title)")
        }
    }
    let afterwards = Afterwards(store: store, workshop: workshop, engine: engine)
    Task(priority: .utility) {
        while true {
            if !(isOnTrial && versions.isOnTrial) { await afterwards.runDue() }
            try? await Task.sleep(for: .seconds(2))
        }
    }
    let looks = Looks(store: store)
    await engine.setHelpers(copies: copies, looks: looks)
    Task(priority: .utility) {
        while true {
            let isMore = isOnTrial && versions.isOnTrial ? false : await looks.lookAtDue()
            if !isMore {
                await engine.sendBackFlagged()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
    Task(priority: .utility) {
        while true {
            try? await Task.sleep(for: .seconds(3600))
            if !(isOnTrial && versions.isOnTrial) {
                await engine.clearReplaced()
                await engine.tidyImages()
            }
        }
    }
    Task {
        // Often enough for a chart. Each look takes half a second of a small program.
        while true {
            if await engine.isRendering { await engine.note(gpuWatts: await station.look()) }
            try? await Task.sleep(for: .seconds(10))
        }
    }
    for await connection in listener.connections {
        let caller = connection.peer.flatMap { ProcessTable.identity(of: $0.process) }
        let desk = Desk(
            engine: engine, store: store, workshop: workshop, station: station, updates: updates,
            caller: caller)
        Task { await Desk.serve(connection, at: desk) }
    }
    withExtendedLifetime(signals) {}
} catch {
    say("Bullpen can't start: \(error)")
    exit(1)
}
