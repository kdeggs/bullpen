import Foundation

/// How long a frame took, as Blender writes it into the file: a text named `RenderTime`, such as "01:12.34".
public enum RenderTime {
    public static func read(_ url: URL) -> Double? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        // It stands before the pixels in both formats.
        guard let start = try? file.read(upToCount: 1 << 16) else { return nil }
        let bytes = [UInt8](start)
        return (png(bytes) ?? exr(bytes)).flatMap(seconds)
    }

    /// Hours are left out if there are none.
    static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":").map { Double($0) }
        guard 1...3 ~= parts.count, parts.allSatisfy({ $0.map { $0 >= 0 } ?? false }) else { return nil }
        let seconds = parts.reduce(0) { $0 * 60 + $1! }
        return seconds > 0 ? seconds : nil
    }

    private static func png(_ bytes: [UInt8]) -> String? {
        guard bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return nil }
        var place = 8
        while place + 8 <= bytes.count {
            let length = bytes[place..<place + 4].reduce(0) { $0 << 8 | Int($1) }
            let (kind, data) = (bytes[place + 4..<place + 8], place + 8)
            guard kind.elementsEqual("tEXt".utf8) || !kind.elementsEqual("IDAT".utf8), length < 1 << 31 else {
                return nil
            }
            if kind.elementsEqual("tEXt".utf8), data + length <= bytes.count {
                let parts = bytes[data..<data + length].split(separator: 0, maxSplits: 1)
                if parts.count == 2, parts[0].elementsEqual("RenderTime".utf8) {
                    return String(decoding: parts[1], as: UTF8.self)
                }
            }
            place = data + length + 4
        }
        return nil
    }

    private static func exr(_ bytes: [UInt8]) -> String? {
        guard bytes.starts(with: [0x76, 0x2F, 0x31, 0x01]) else { return nil }
        var place = 8
        func word() -> [UInt8]? {
            guard place < bytes.count, let end = bytes[place...].firstIndex(of: 0) else { return nil }
            defer { place = end + 1 }
            return Array(bytes[place..<end])
        }
        // Each entry is a name, a type, a length and that many bytes. An empty name ends them.
        while let name = word(), !name.isEmpty, word() != nil, place + 4 <= bytes.count {
            let length = (0..<4).reduce(0) { $0 | Int(bytes[place + $1]) << (8 * $1) }
            place += 4
            guard length >= 0, place + length <= bytes.count else { return nil }
            if name.elementsEqual("RenderTime".utf8) {
                return String(decoding: bytes[place..<place + length], as: UTF8.self)
            }
            place += length
        }
        return nil
    }
}
