import Testing

@testable import BullpenMac

@Suite("GPU use by process")
struct GPUUseTests {
    private static let second: Int64 = 1_000_000_000

    /// Queues are in seconds of GPU time.
    private func reading(at seconds: Int, _ clients: (id: UInt64, pid: Int32, queues: [Double])...) -> GPUUse
    {
        GPUUse(
            uptime: .seconds(seconds),
            clients: clients.map { client in
                GPUUse.Client(
                    id: client.id, pid: client.pid,
                    queues: client.queues.map { Int64($0 * Double(Self.second)) })
            })
    }

    @Test("Adds up the queues and connections of a process, and compares two readings")
    func percentages() {
        let earlier = reading(at: 100, (1, 10, [500, 20]), (2, 10, [1]), (3, 20, [7]))
        // The fourth connection is new, so all its time is from this stretch.
        let later = reading(at: 110, (1, 10, [504, 21]), (2, 10, [2]), (3, 20, [7]), (4, 30, [2.5]))
        #expect(later.percentages(since: earlier) == [10: 60, 20: 0, 30: 25])
    }

    @Test("A process that closed a queue or connection is unknown, not lower")
    func closed() {
        let earlier = reading(
            at: 0, (1, 10, [5, 3]), (2, 20, [5, 3]), (3, 30, [5]), (4, 30, [5]), (5, 40, [1]))
        let later = reading(at: 10, (1, 10, [8]), (2, 20, [4, 9]), (4, 30, [9]), (5, 40, [2]))
        #expect(later.percentages(since: earlier) == [40: 10])
    }

    @Test("A reused process number starts from nothing")
    func reusedNumber() {
        let earlier = reading(at: 0, (1, 10, [0]))
        let later = reading(at: 10, (2, 10, [1]))
        #expect(later.percentages(since: earlier) == [10: 10])
    }

    @Test("Two readings of the same moment say nothing")
    func noTime() {
        let reading = reading(at: 5, (1, 10, [1]))
        #expect(reading.percentages(since: reading).isEmpty)
    }

    @Test("Heavy means busy the whole time, for long enough")
    func heavy() {
        let readings = [
            // Before the last minute, so it doesn't count against anyone.
            reading(at: 0, (1, 10, [0]), (2, 20, [0]), (3, 30, [0])),
            reading(at: 30, (1, 10, [1]), (2, 20, [30]), (3, 30, [0])),
            reading(at: 60, (1, 10, [21]), (2, 20, [60]), (3, 30, [30])),
            reading(at: 90, (1, 10, [41]), (2, 20, [61]), (3, 30, [59])),
        ]
        #expect(GPUUse.heavy(in: readings) == [10, 30])
        #expect(GPUUse.heavy(in: readings, percent: 80) == [30])
        #expect(GPUUse.heavy(in: readings, for: .seconds(90)) == [])
        #expect(GPUUse.heavy(in: readings, for: .seconds(91)) == [])
        #expect(GPUUse.heavy(in: []) == [])
    }

    @Test("Reads the owner of a connection")
    func creator() {
        #expect(GPUUse.pid(fromCreator: "pid 613, Some Program, 2") == 613)
        #expect(GPUUse.pid(fromCreator: "Some Program") == nil)
        #expect(GPUUse.pid(fromCreator: nil) == nil)
    }

    @Test("What this Mac says is possible")
    func now() {
        // A virtual Mac may not have the driver.
        guard let reading = GPUUse.now() else { return }
        #expect(!reading.clients.isEmpty)
        #expect(reading.clients.allSatisfy { $0.pid > 0 && $0.queues.allSatisfy { $0 >= 0 } })
        #expect(Set(reading.clients.map(\.id)).count == reading.clients.count)
    }
}
