import Foundation
import Testing

@testable import BullpenMac

@Suite("GPU resets")
struct GPUResetsTests {
    private func report(_ seconds: Double, type: String = "284") -> String {
        """
        {"bug_type":"\(type)","timestamp":"2001-01-01 00:00:00.00 +0000"}
        {
          "process_name" : "Example",
          "timestamp" : \(seconds)
        }
        """
    }

    private func withFolder(_ files: [String: String], _ body: (URL) throws -> Void) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, text) in files { try Data(text.utf8).write(to: folder.appending(path: name)) }
        try body(folder)
    }

    @Test("Reports from the same second are one reset, across both folders")
    func sameSecond() throws {
        try withFolder(["gpuEvent-B-1.ips": report(2000), "gpuEvent-A-1.000.ips": report(1000)]) { first in
            try withFolder(["gpuEvent-C-1.ips": report(1000.9)]) { second in
                #expect(
                    GPUResets.find(in: [first, second])
                        == [Date(timeIntervalSince1970: 1000), Date(timeIntervalSince1970: 2000)])
            }
        }
    }

    @Test("New resets are found as macOS writes their reports")
    func watch() throws {
        try withFolder(["gpuEvent-A-1.ips": report(1000), "gpuEvent-A-2.ips": ""]) { folder in
            // A file in the place of a folder can't be read, and doesn't hide the other one.
            let watch = GPUResetWatch(in: [folder.appending(path: "gpuEvent-A-1.ips"), folder])
            #expect(watch.resets().map(\.timeIntervalSince1970) == [1000])
            #expect(watch.isBlind && !GPUResetWatch(in: [folder, folder.appending(path: "none")]).isBlind)
            try Data(report(2000).utf8).write(to: folder.appending(path: "gpuEvent-A-2.ips"))
            #expect(watch.resets().map(\.timeIntervalSince1970) == [1000, 2000])
            try FileManager.default.removeItem(at: folder.appending(path: "gpuEvent-A-1.ips"))
            #expect(watch.resets().map(\.timeIntervalSince1970) == [2000])
        }
    }

    @Test("Other reports and unfinished ones are skipped")
    func otherReports() throws {
        let files = [
            "Example-1.ips": report(1), "gpuEvent-A-1.txt": report(2),
            "gpuEvent-A-3.ips": report(3, type: "309"), "gpuEvent-A-4.ips": #"{"bug_type":"284"}"#,
            "gpuEvent-A-5.ips": String(report(5).dropLast(10)), "gpuEvent-A-6.ips": "",
        ]
        try withFolder(files) { #expect(GPUResets.find(in: [$0]) == []) }
    }

    @Test("A missing folder has no reports, and one that can't be read is unknown")
    func folders() throws {
        try withFolder(["gpuEvent-A-1.ips": report(1000)]) { folder in
            let missing = folder.appending(path: "missing")
            #expect(GPUResets.find(in: [missing, folder])?.count == 1)
            // A file in the place of a folder fails the way a locked folder does.
            #expect(GPUResets.find(in: [folder.appending(path: "gpuEvent-A-1.ips"), folder]) == nil)
        }
    }

    @Test("A report that can't be opened makes the answer unknown")
    func lockedReport() throws {
        try withFolder([:]) { folder in
            try FileManager.default.createDirectory(
                at: folder.appending(path: "gpuEvent-A-1.ips"), withIntermediateDirectories: false)
            #expect(GPUResets.find(in: [folder]) == nil)
        }
    }

    @Test("Resets on this Mac are in the past and in order")
    func now() {
        guard let resets = GPUResets.find() else { return }
        #expect(resets == resets.sorted())
        #expect(resets.allSatisfy { $0 < Date() })
    }
}
