import Testing

@testable import BullpenFrames

@Suite("Frame problems")
struct FrameProblemTests {
    @Test("Each problem reads as one plain sentence that names the file")
    func sentences() {
        func text(_ kind: FrameProblem.Kind) -> String {
            FrameProblem(file: "shot_0095.png", kind: kind).description
        }
        #expect(text(.missing) == "shot_0095.png is missing")
        #expect(text(.cutShort) == "shot_0095.png is incomplete")
        #expect(
            text(.unreadable(systemReason(5))) == "shot_0095.png can't be read: the drive isn't responding")
        let sizes = FrameProblem.Kind.wrongSize(
            found: PixelSize(width: 1920, height: 1080), expected: PixelSize(width: 3840, height: 2160))
        #expect(text(sizes) == "shot_0095.png is 1920 × 1080, expected 3840 × 2160")
    }
}
