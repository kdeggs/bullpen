import BullpenCore
import Testing

@Suite("Amounts as people read them")
struct WordsTests {
    @Test(
        "Times",
        arguments: [
            (0.4, "0.4 s", "under 1 s"), (0, "0 s", "0 s"), (3, "3 s", "3 s"), (40, "40 s", "40 s"),
            (72, "1:12", "1 min"), (59.7, "1:00", "1 min"),
            (3600, "1:00:00", "1 h"),
            (9900, "2:45:00", "2 h 45 min"), (7509, "2:05:09", "2 h 5 min"), (259_200, "72:00:00", "3 days"),
        ])
    func times(_ seconds: Double, _ clock: String, _ length: String) {
        #expect(Words.clock(seconds) == clock)
        #expect(Words.length(seconds) == length)
    }

    @Test(
        "No number from outside can stop the program",
        arguments: [
            Double.infinity, -.infinity, .nan, .greatestFiniteMagnitude, -5,
        ])
    func anyNumber(_ seconds: Double) {
        #expect(!Words.clock(seconds).isEmpty && !Words.length(seconds).isEmpty)
    }

    @Test("A range whose ends read the same is one amount")
    func ranges() {
        #expect(Words.range(9900, 10_800) == "2 h 45 min to 3 h")
        #expect(Words.range(40, 40.2) == "40 s")
    }

    @Test("Sizes, in the steps macOS uses for each")
    func sizes() {
        #expect(Words.memory(8 << 30) == "8 GB")
        #expect(Words.memory(19_864_223_744) == "18 GB" || Words.memory(19_864_223_744) == "19 GB")
        #expect(Words.disk(50_000_000_000) == "50 GB")
        #expect(Words.disk(1_240_000_000_000) == "1.2 TB")
        #expect(Words.disk(27_300_000) == "27 MB")
        #expect(Words.disk(999_999_999) == "1 GB")
        #expect(Words.disk(12) == "12 bytes")
        #expect(Words.count(1, "frame") == "1 frame" && Words.count(1200, "frame") == "1,200 frames")
    }
}
