import Foundation
import Testing

@testable import BullpenFrames

@Suite("Render times in files")
struct RenderTimeTests {
    private func read(_ bytes: [UInt8]) throws -> Double? {
        let file = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(bytes).write(to: file)
        return RenderTime.read(file)
    }
    private func chunk(_ kind: String, _ data: [UInt8]) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: data.count >> (24 - 8 * $0)) } + Array(kind.utf8) + data
            + [0, 0, 0, 0]
    }
    private let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    @Test(
        "Minutes and hours", arguments: [("01:12.34", 72.34), ("1:00:05.50", 3605.5), (" 00:00.61 ", 0.61)])
    func times(_ text: String, _ seconds: Double) { #expect(RenderTime.seconds(text) == seconds) }

    @Test("What isn't a time is left out", arguments: ["", "fast", "1:x", "00:00.00", "1:2:3:4", "-1:05"])
    func others(_ text: String) { #expect(RenderTime.seconds(text) == nil) }

    @Test("It is found among other texts of a PNG and an EXR, and not made up")
    func files() throws {
        let text = { (name: String, value: String) in
            chunk("tEXt", Array(name.utf8) + [0] + Array(value.utf8))
        }
        let head = signature + chunk("IHDR", [UInt8](repeating: 0, count: 13))
        #expect(
            try read(head + text("Date", "2026") + text("RenderTime", "00:41.20") + chunk("IDAT", [1]))
                == 41.2)
        #expect(try read(head + chunk("IDAT", [1]) + text("RenderTime", "00:41.20")) == nil)
        #expect(try read(head + text("Date", "2026")) == nil && read([1, 2]) == nil && read([]) == nil)
        #expect(try read(signature + [0xFF, 0xFF, 0xFF, 0xFF] + Array("tEXt".utf8)) == nil)
        func entry(_ name: String, _ value: String) -> [UInt8] {
            let length = value.utf8.count
            return Array(name.utf8) + [0] + Array("string".utf8) + [0]
                + (0..<4).map { UInt8(truncatingIfNeeded: length >> (8 * $0)) } + Array(value.utf8)
        }
        let start: [UInt8] = [0x76, 0x2F, 0x31, 0x01, 2, 0, 0, 0]
        #expect(try read(start + entry("Camera", "A") + entry("RenderTime", "02:05.00") + [0]) == 125)
        #expect(try read(start + entry("Camera", "A") + [0]) == nil)
    }
}
