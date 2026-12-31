import BullpenProtocol
import Foundation
import Testing

@Suite("The number of this version")
struct VersionNumberTests {
    @Test(
        "The app, the command, the service and the plug-in for agents say the same one, and the changelog has it"
    )
    func same() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        func text(_ file: String) throws -> String {
            try String(contentsOf: root.appending(path: file), encoding: .utf8)
        }
        let app = try text("App/Bullpen.xcodeproj/project.pbxproj").matches(
            of: /MARKETING_VERSION = ([^;]+);/
        )
        .map { String($0.1) }
        #expect(!app.isEmpty && app.allSatisfy { $0 == Bullpen.version }, "\(app)")
        #expect(try text(".claude-plugin/plugin.json").contains("\"version\": \"\(Bullpen.version)\""))
        #expect(try text("CHANGELOG.md").contains("\n## [\(Bullpen.version)] - "))
        #expect(ReleaseVersion(Bullpen.version) != nil)
    }
}
