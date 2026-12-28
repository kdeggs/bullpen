import Testing

@testable import BullpenCore

@Suite("Placement as text")
struct PlacementTextTests {
    @Test(
        "Every placement has one fixed word",
        arguments: [
            (Placement.automatic, "automatic"), (.first, "first"), (.background, "background"),
            (.byHand(.next), "next"), (.byHand(.after(JobID(12))), "after:12"), (.byHand(.hold), "hold"),
        ])
    func words(placement: Placement, text: String) {
        #expect(placement.description == text)
        #expect(Placement(text) == placement)
    }

    @Test(
        "Anything else is refused",
        arguments: ["", "First", "after:", "after:0", "after:-1", "after:x", "last"])
    func refuses(text: String) {
        #expect(Placement(text) == nil)
    }
}
