import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenScreens

@Suite("The history") @MainActor
struct HistoryTests {
    private func past(_ count: Int) throws -> [JobReport] {
        try (1...count).map { number in
            try pretendJob(1000 - number, "Old \(number)", number % 3 == 0 ? .failed : .finished) {
                ($0.framesDone, $0.framesTotal) = (10, 10)
                $0.submittedBy = number % 2 == 0 ? "Codex" : "Claude Code"
                $0.endedAt = Date().addingTimeInterval(-Double(number) * 86400)
            }
        }
    }
    private func queue(_ count: Int = 5) async throws -> (Queue, PretendService) {
        let service = try busyQueue()
        try service.state.withLock { ($0.status.ended, $0.older) = ([], try past(count)) }
        let queue = Queue(service)
        queue.screen = .history
        await queue.look()
        return (queue, service)
    }
    @Test("Filters go to the service, and it is asked again only when something has changed")
    func filters() async throws {
        let (queue, service) = try await queue()
        #expect(queue.pastJobs.map(\.name) == ["Old 1", "Old 2", "Old 3", "Old 4", "Old 5"])
        #expect(queue.history?.submitters == ["Claude Code", "Codex"])
        await queue.look()
        #expect(queue.pastJobs.count == 5, "an answer without news changes nothing")
        // Also one that is on no other list.
        service.state.withLock { $0.older[4].state = .cancelled }
        await queue.look()
        #expect(queue.pastJobs.last?.state == .cancelled)
        queue.historyFilter.state = .failed
        await queue.look()
        #expect(queue.pastJobs.map(\.name) == ["Old 3"] && queue.historyFilter.isOn)
        queue.historyFilter = .init(submittedBy: "Codex", text: "old")
        await queue.look()
        #expect(queue.pastJobs.map(\.name) == ["Old 2", "Old 4"])
        // A job that has just ended belongs there too.
        queue.historyFilter = .init()
        await queue.look()
        let new = try pretendJob(2000, "New", .finished) { $0.endedAt = Date() }
        service.state.withLock { $0.status.ended = [new] }
        await queue.look()
        #expect(queue.pastJobs.first?.name == "New" && queue.history?.count == 6)
    }

    @Test("An answer to an earlier filter never stands under the new one")
    func lateAnswer() async throws {
        let (queue, service) = try await queue()
        service.state.withLock { $0.delays[HistoryAsk.name] = .milliseconds(200) }
        queue.historyFilter.state = .failed
        let looking = Task { await queue.look() }
        try await Task.sleep(for: .milliseconds(80))
        queue.historyFilter.state = nil
        await looking.value
        #expect(queue.pastJobs.count == 5)
    }

    @Test("A long history comes in parts, and says how much there is")
    func parts() async throws {
        let (queue, _) = try await queue(230)
        let first = try #require(queue.history)
        #expect(queue.pastJobs.count == 100 && HistoryScreen.count(first) == "The newest 100 of 230 jobs")
        for expected in [200, 230, 230] {
            queue.showMoreHistory()
            await queue.look()
            #expect(queue.pastJobs.count == expected)
        }
        #expect(HistoryScreen.count(try #require(queue.history)) == "230 jobs")
        let many = HistoryAsk.Answer(
            version: "1", jobs: Array(repeating: queue.pastJobs[0], count: 1000), count: 1200, submitters: [])
        #expect(HistoryScreen.count(many).hasSuffix("Use the filters to find older ones."))
    }

    @Test("Jobs stand under the day they ended, the newest day first")
    func days() throws {
        let calendar = Calendar.current
        let now = try #require(calendar.date(from: .init(year: 2027, month: 3, day: 2, hour: 12)))
        func job(_ number: Int, _ day: DateComponents) throws -> JobReport {
            try pretendJob(number, "\(number)", .finished) { $0.endedAt = calendar.date(from: day) }
        }
        let days = HistoryScreen.days(
            [
                try job(5, .init(year: 2027, month: 3, day: 2, hour: 1)),
                try job(4, .init(year: 2027, month: 3, day: 1, hour: 23)),
                try job(3, .init(year: 2027, month: 3, day: 1, hour: 1)),
                try job(2, .init(year: 2027, month: 2, day: 27)),
                try job(1, .init(year: 2026, month: 12, day: 24)),
            ], now: now)
        #expect(days.map(\.title) == ["Today", "Yesterday", "February 27", "December 24, 2026"])
        #expect(days.map { $0.jobs.count } == [1, 2, 1, 1])
        func frames(_ done: Int?, _ total: Int?) throws -> String {
            HistoryRow.amount(
                try pretendJob(1, "", .failed) { ($0.framesDone, $0.framesTotal) = (done, total) })
        }
        #expect(try frames(240, 240) == "240 frames" && frames(31, 240) == "31 of 240 frames")
        #expect(try frames(nil, nil).isEmpty, "a command in one piece")
    }

    @Test("Removing asks first, says that frames stay, and takes the job off the screen")
    func remove() async throws {
        let (queue, service) = try await queue()
        var questions: [Question] = []
        var isSure = false
        queue.confirms = {
            questions.append($0)
            return isSure
        }
        let job = queue.pastJobs[1]
        await queue.remove(job)
        #expect(questions.last?.title == "Remove Old 2 from the history?")
        #expect(questions.last?.detail.contains("Your rendered frames aren't deleted") == true)
        #expect(queue.history?.count == 5)
        isSure = true
        queue.pick(job.job)
        await queue.remove(job)
        #expect(!queue.pastJobs.contains { $0.job == job.job } && queue.picked == nil)
        // Of the four that are left, three ended at least three days ago.
        await queue.remove(olderThan: 3)
        #expect(questions.last?.title == "Remove 3 jobs from the history?" && queue.history?.count == 1)
        #expect(questions.last?.detail.contains("no matter which filters are on") == true)
        let asked = questions.count
        await queue.remove(olderThan: 30)
        #expect(questions.count == asked && queue.problem?.contains("more than 30 days ago") == true)
        queue.problem = nil
        await queue.remove(olderThan: nil)
        #expect(queue.history?.count == 0 && service.state.withLock { $0.changes.count } == 3)
    }
}
