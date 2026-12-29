import Foundation
import Testing

@testable import BullpenSetup

@Suite("Removing the programs")
struct InstalledProgramsTests {
    private let prefix = FileManager.default.temporaryDirectory.appending(
        path: "bullpen-\(UUID().uuidString)"
    )
    .resolvingSymlinksInPath()

    private func write(_ names: [String]) throws {
        for name in names {
            let file = prefix.appending(path: name)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
    }
    private var left: [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: prefix.path).sorted()) ?? []
    }

    @Test("Only Bullpen's programs go, also from an install that was interrupted")
    func remove() throws {
        defer { try? FileManager.default.removeItem(at: prefix) }
        let service = "libexec/bullpen/bullpend"
        try write([
            "bin/bullpen", "bin/other", service, "libexec/bullpen/macmon", "libexec/bullpen/macmon.new",
        ])
        try #require(InstalledPrograms(service: prefix.appending(path: service).path)).remove()
        #expect(left == ["bin", "bin/other"])

        try write([service, "libexec/other/tool"])
        try #require(InstalledPrograms(service: prefix.appending(path: service).path)).remove()
        #expect(left == ["bin", "bin/other", "libexec", "libexec/other", "libexec/other/tool"])
    }

    @Test(
        "A build folder isn't an install", arguments: ["/src/.build/debug/bullpend", "/opt/bullpen/bullpend"])
    func build(_ path: String) { #expect(InstalledPrograms(service: path) == nil) }
}
