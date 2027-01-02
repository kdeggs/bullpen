import Testing

@testable import BullpenProtocol

@Suite("Message versions")
struct ProtocolVersionTests {
    @Test("Only a new major version breaks a client")
    func compatibility() {
        let current = ProtocolVersion(major: 1, minor: 2)
        #expect(current.canTalk(to: ProtocolVersion(major: 1, minor: 9)))
        #expect(!current.canTalk(to: ProtocolVersion(major: 2, minor: 2)))
        #expect(current.includes(current) && current.includes(ProtocolVersion(major: 1, minor: 1)))
        #expect(!current.includes(ProtocolVersion(major: 1, minor: 3)))
        #expect(!current.includes(ProtocolVersion(major: 2, minor: 0)))
    }
}
