import Foundation
import Testing

@testable import BullpenCore

@Suite("Frame lists")
struct FrameSetTests {
    @Test(
        "Reads what people type",
        arguments: [
            ("1-240", "1-240", 240), ("7", "7", 1), ("1, 60, 120", "1,60,120", 3), ("5-7,1-4", "1-7", 7),
            ("1-10x3", "1,4,7,10", 4), (" 1 - 10 x 3 , 12 ", "1,4,7,10,12", 5), ("-5--3", "-5--3", 3),
            ("-2-2", "-2-2", 5), ("3,3,2-4", "2-4", 3), ("1-19x2", "1-19x2", 10),
            ("1-17x2", "1,3,5,7,9,11,13,15,17", 9),
            ("5,1-30x3,40-41", "1,4-5,7,10,13,16,19,22,25,28,40-41", 13), ("-9-99x4", "-9-99x4", 28),
        ])
    func parses(text: String, plain: String, count: Int) throws {
        let set = try FrameSet(parsing: text)
        #expect(set.description == plain)
        #expect(set.count == count)
        #expect(try FrameSet(parsing: set.description) == set)
    }

    @Test(
        "Refuses what isn't a frame list",
        arguments: [
            ("", FrameSet.ParseError.empty), (" , ", .empty), ("1,,2", .notAFrame("")),
            ("a", .notAFrame("a")), ("1 60 120", .notAFrame("1 60 120")), ("1-2 4", .notAFrame("1-2 4")),
            ("9-1", .backwards("9-1")), ("1-9x0", .notAFrame("1-9x0")), ("1.5", .notAFrame("1.5")),
            ("99999999999999999999", .notAFrame("99999999999999999999")),
            ("-600000-600000", .tooManyFrames(limit: 1_000_000)),
        ])
    func refuses(text: String, error: FrameSet.ParseError) {
        #expect(throws: error) { try FrameSet(parsing: text) }
    }

    @Test("Agrees with an ordinary set on random input")
    func matchesPlainSet() {
        var random = SeededRandom(seed: 113)
        for _ in 0..<500 {
            let a = Set(
                (0..<Int.random(in: 0...30, using: &random)).map { _ in
                    Int.random(in: -20...40, using: &random)
                })
            let b = Set(
                (0..<Int.random(in: 0...30, using: &random)).map { _ in
                    Int.random(in: -20...40, using: &random)
                })
            let (x, y) = (FrameSet(a), FrameSet(b))
            #expect(Array(x.union(y).frames) == a.union(b).sorted())
            #expect(Array(x.subtracting(y).frames) == a.subtracting(b).sorted())
            #expect((-25...45).allSatisfy { x.contains($0) == a.contains($0) })
        }
    }

    @Test(
        "Long lists with gaps are written in short form where that is possible, and read quickly in any case")
    func long() throws {
        let clock = ContinuousClock()
        let even = try FrameSet(parsing: "1-1000000x2")
        #expect(even.count == 500_000 && even.description == "1-999999x2")
        // Every third one is missing, so no short form fits.
        let uneven = FrameSet((0..<600_000).filter { $0 % 3 != 0 })
        let text = uneven.description
        var read = FrameSet()
        let took = try clock.measure { read = try FrameSet(parsing: text) }
        #expect(read == uneven)
        #expect(took < .seconds(10), "\(took)")
        // The way people and scripts write them.
        let spaced = text.replacing(",", with: ", ")
        let slower = try clock.measure { read = try FrameSet(parsing: spaced) }
        #expect(read == uneven && slower < .seconds(10), "\(slower)")
    }

    @Test("Writing and reading gives the same set, whatever the gaps")
    func roundTrip() throws {
        var random = SeededRandom(seed: 7)
        for _ in 0..<300 {
            var frames = Set<Int>()
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                let (start, step) = (
                    Int.random(in: -40...40, using: &random), Int.random(in: 1...5, using: &random)
                )
                frames.formUnion(
                    stride(from: start, to: start + step * Int.random(in: 1...16, using: &random), by: step))
            }
            let set = FrameSet(frames)
            #expect(try FrameSet(parsing: set.description) == set, "\(set)")
        }
    }

    @Test("Travels as text in JSON")
    func codable() throws {
        let set = try FrameSet(parsing: "1-60,90")
        let data = try JSONEncoder().encode(["frames": set])
        #expect(String(decoding: data, as: UTF8.self) == #"{"frames":"1-60,90"}"#)
        #expect(try JSONDecoder().decode([String: FrameSet].self, from: data)["frames"] == set)
        #expect(try JSONDecoder().decode([FrameSet].self, from: Data(#"[""]"#.utf8)) == [FrameSet()])
    }
}

/// Repeatable random numbers, so a failing run can be run again.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
