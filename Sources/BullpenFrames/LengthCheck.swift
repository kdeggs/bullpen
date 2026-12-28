/// Formats whose files say how long they are, so a file that was cut short shows. Nothing else in them is checked.
enum LengthCheck {
    /// The length the file should have, or `nil` if it doesn't say.
    static func length(_ file: FileBytes) throws(Damage) -> Int? {
        guard file.size >= 24 else { return try isKnown(file) ? file.size + 1 : nil }
        let start = try file.bytes(at: 0, count: 24)
        func number(at offset: Int, bigEndian: Bool) -> Int {
            let bytes = start[offset..<offset + 4]
            return (bigEndian ? Array(bytes) : bytes.reversed()).reduce(0) { $0 << 8 | Int($1) }
        }
        func text(at offset: Int) -> String { String(decoding: start[offset..<offset + 4], as: UTF8.self) }

        let length: Int
        switch (text(at: 0), Array(start[0..<4])) {
        case ("RIFF", _) where text(at: 8) == "WEBP": length = number(at: 4, bigEndian: false) + 8
        case ("SDPX", _): length = number(at: 16, bigEndian: true)
        case ("XPDS", _): length = number(at: 16, bigEndian: false)
        case (_, [0x80, 0x2A, 0x5F, 0xD7]): length = number(at: 20, bigEndian: true)
        case (_, [0xD7, 0x5F, 0x2A, 0x80]): length = number(at: 20, bigEndian: false)
        case (_, let bytes) where bytes.starts(with: Array("BM".utf8)):
            length = number(at: 2, bigEndian: false)
        default: return nil
        }
        // Programs that don't know the length write one of these.
        return length == 0 || length == 0xFFFF_FFFF ? nil : length
    }

    /// Whether a file too short to say its length begins like one that would.
    private static func isKnown(_ file: FileBytes) throws(Damage) -> Bool {
        guard file.size >= 4 else { return false }
        let start = try file.bytes(at: 0, count: 4)
        return ["RIFF", "SDPX", "XPDS"].contains(String(decoding: start, as: UTF8.self))
            || start == [0x80, 0x2A, 0x5F, 0xD7] || start == [0xD7, 0x5F, 0x2A, 0x80]
    }
}
