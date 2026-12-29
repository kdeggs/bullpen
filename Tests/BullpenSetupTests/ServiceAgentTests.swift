import BullpenProtocol
import Foundation
import Testing

@testable import BullpenSetup

@Suite("Installing the service")
struct ServiceAgentTests {
    private let folder = URL(filePath: "/tmp/bullpen-\(UUID().uuidString)")

    private func agent(_ home: String?) -> ServiceAgent {
        ServiceAgent(home: BullpenHome(environment: home.map { ["BULLPEN_HOME": $0] } ?? [:]), agents: folder)
    }

    @Test("Each Bullpen folder has a service of its own, and the usual name never changes")
    func labels() {
        #expect(agent(nil).label == "dev.bullpen.service")
        #expect(agent("/tmp/one").label != agent("/tmp/two").label)
        #expect(agent("/tmp/one/").label == agent("/tmp/one").label)
        #expect(agent("/tmp/one").label.hasPrefix("dev.bullpen.service."))
    }

    @Test("Renders run at full speed, outlive the service, and the service comes back after a crash")
    func properties() {
        let usual = agent(nil).properties(program: "/bin/bullpend")
        #expect(usual["ProcessType"] as? String == "Standard")
        #expect(usual["AbandonProcessGroup"] as? Bool == true)
        #expect((usual["KeepAlive"] as? [String: Bool]) == ["SuccessfulExit": false])
        #expect(usual["EnvironmentVariables"] == nil)
        let other = agent("/tmp/one").properties(program: "/bin/bullpend")
        #expect((other["EnvironmentVariables"] as? [String: String]) == ["BULLPEN_HOME": "/tmp/one"])
    }

    @Test("Other Bullpens in the same account are found with their programs")
    func others() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for home in [nil, "/tmp/one"] {
            let one = agent(home)
            try PropertyListSerialization.data(
                fromPropertyList: one.properties(program: "/bin/bullpend"), format: .xml, options: 0
            ).write(to: one.file)
        }
        try Data().write(to: folder.appending(path: "com.example.other.plist"))
        #expect(agent(nil).others.map(\.home) == ["/tmp/one"])
        #expect(agent(nil).others.map(\.program) == ["/bin/bullpend"])
        #expect(agent("/tmp/one").others.isEmpty, "only the usual one shares its programs")
    }

    @Test("If the service can't be removed, it isn't ended either")
    func notAllowed() async throws {
        defer {
            chmod(folder.path, 0o755)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let one = agent("/tmp/one")
        try Data().write(to: one.file)
        chmod(folder.path, 0o555)
        let refusal = ServiceAgent.Failure(
            description: "This program isn't allowed to change \(folder.path)")
        await #expect(throws: refusal) { try await one.remove() }
        await #expect(throws: refusal, "installing ends the old one first") {
            try await one.install(program: "/bin/sleep")
        }
        #expect(one.isInstalled)
    }

    @Test("Only one program at a time installs or removes")
    func claim() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(agent(nil).claim() != nil, "there is no folder yet")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = try #require(agent(nil).claim())
        #expect(agent(nil).claim() == nil)
        withExtendedLifetime(first) {}
    }

    @Test("A folder has one name, however it is spelled and whether it is there yet or not")
    func spelling() {
        let name = UUID().uuidString
        #expect(agent("/private/tmp/\(name)").label == agent("/tmp/\(name)").label)
    }

    @Test("Nothing is installed when the program isn't there")
    func missingProgram() async {
        await #expect(throws: ServiceAgent.Failure.self) {
            try await agent("/tmp/one").install(program: "/no/bullpend")
        }
        #expect(!agent("/tmp/one").isInstalled)
    }
}
