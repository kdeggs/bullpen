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

    @Test("Nothing is installed when the program isn't there")
    func missingProgram() async {
        await #expect(throws: ServiceAgent.Failure.self) {
            try await agent("/tmp/one").install(program: "/no/bullpend")
        }
        #expect(!agent("/tmp/one").isInstalled)
    }
}
