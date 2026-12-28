import Foundation

@testable import BullpenFrames

/// A temporary folder that goes away with the test.
final class TestFolder: Sendable {
    let url: URL

    init() throws {
        // Without the symbolic link from /var, so that paths compare as they are.
        let base = realpath(FileManager.default.temporaryDirectory.path, nil)!
        defer { free(base) }
        url = URL(filePath: String(cString: base)).appending(
            path: "bullpen-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ data: Data, _ path: String) throws -> URL {
        let file = url.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    /// Every file in the folder and its contents, by path.
    func contents() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
            var isFolder: ObjCBool = false
            let file = url.appending(path: path)
            FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder)
            if !isFolder.boolValue { result[path] = try Data(contentsOf: file) }
        }
        return result
    }
}

/// Random numbers that are the same in every run.
struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// Builds binary files number by number.
struct Bytes {
    var data = Data()
    var bigEndian = false

    mutating func add<Number: FixedWidthInteger>(_ value: Number) {
        withUnsafeBytes(of: bigEndian ? value.bigEndian : value.littleEndian) { data.append(contentsOf: $0) }
    }
    mutating func add(_ text: String) { data.append(contentsOf: Array(text.utf8) + [0]) }
    mutating func add(_ more: some Sequence<UInt8>) { data.append(contentsOf: more) }

    mutating func set<Number: FixedWidthInteger>(_ value: Number, at offset: Int) {
        withUnsafeBytes(of: bigEndian ? value.bigEndian : value.littleEndian) {
            data.replaceSubrange(offset..<offset + $0.count, with: $0)
        }
    }
}

/// Bits written from the highest to the lowest.
struct BitWriter {
    var bytes: [UInt8] = []
    var count = 0

    mutating func add(_ value: Int, _ width: Int) {
        for bit in stride(from: width - 1, through: 0, by: -1) {
            if count % 8 == 0 { bytes.append(0) }
            if value >> bit & 1 == 1 { bytes[count / 8] |= 0x80 >> UInt8(count % 8) }
            count += 1
        }
    }
}
