import BullpenCore
import BullpenProtocol
import Foundation

/// The frames of one job the way somebody looks through them.
struct FrameList: Equatable {
    enum Filter: String, CaseIterable {
        case all, marked, flagged, slow, rerendered
        var title: String {
            switch self {
            case .all: "All"
            case .marked: "Marked"
            case .flagged: "Flagged"
            case .slow: "Slow"
            case .rerendered: "Re-rendered"
            }
        }
        func takes(_ frame: FramesAsk.Frame) -> Bool {
            let flags = frame.flags ?? []
            return switch self {
            case .all: true
            case .marked: frame.isMarked == true
            case .flagged: flags.contains { $0.kind != .slow }
            case .slow: flags.contains { $0.kind == .slow }
            case .rerendered: frame.tries > 1
            }
        }
    }
    enum Order: String, CaseIterable {
        case number, slowest, change
        var title: String {
            switch self {
            case .number: "By frame number"
            case .slowest: "Slowest first"
            case .change: "Largest change first"
            }
        }
    }

    private(set) var job: JobID?
    private(set) var version: String?
    /// All of them, by number.
    private(set) var all: [FramesAsk.Frame] = []
    /// Finished, and nobody has looked at them yet.
    private(set) var left = 0
    /// What the filter lets through, in the chosen order.
    private(set) var shown: [FramesAsk.Frame] = []
    var filter = Filter.all { didSet { if filter != oldValue { arrange() } } }
    var order = Order.number { didSet { if order != oldValue { arrange() } } }
    /// The number of the frame that somebody looks at.
    private(set) var picked: Int?

    var current: FramesAsk.Frame? { all.first { $0.frame == picked } }
    var marked: FrameSet { FrameSet(all.filter { $0.isMarked == true }.map(\.frame)) }
    func count(_ filter: Filter) -> Int { all.count { filter.takes($0) } }

    mutating func take(_ answer: FramesAsk.Answer, of job: JobID) {
        if self.job != job { self = FrameList(filter: .all, order: order) }
        self.job = job
        left = answer.framesLeft
        guard let frames = answer.frames else { return }
        (version, all) = (answer.version, frames)
        arrange()
    }

    init() {}
    private init(filter: Filter, order: Order) { (self.filter, self.order) = (filter, order) }

    private mutating func arrange() {
        let fitting = all.filter(filter.takes)
        shown =
            switch order {
            case .number: fitting
            case .slowest: fitting.sorted { ($0.seconds ?? 0, $1.frame) > ($1.seconds ?? 0, $0.frame) }
            case .change: fitting.sorted { ($0.change ?? 0, $1.frame) > ($1.change ?? 0, $0.frame) }
            }
        // Whoever looks at a frame goes on looking at it, as long as it is there.
        if picked == nil || !all.contains(where: { $0.frame == picked }) {
            picked = shown.last?.frame ?? all.last?.frame
        }
    }

    mutating func pick(_ frame: Int) { if all.contains(where: { $0.frame == frame }) { picked = frame } }

    /// Goes to the next one that is shown, also from a frame that the filter leaves out.
    mutating func move(by step: Int) {
        guard !shown.isEmpty else { return }
        guard let place = shown.firstIndex(where: { $0.frame == picked }) else {
            picked = (step > 0 ? shown.first : shown.last)?.frame
            return
        }
        picked = shown[min(shown.count - 1, max(0, place + step))].frame
    }

    /// Before the service has answered, so that a click shows at once.
    mutating func mark(_ frame: Int, _ isMarked: Bool) {
        guard let place = all.firstIndex(where: { $0.frame == frame }) else { return }
        all[place].isMarked = isMarked ? true : nil
        let keeps = picked
        arrange()
        picked = keeps
    }

    /// Hours, minutes, seconds and the frame within the second.
    static func timecode(_ frame: Int, fps: Double?) -> String? {
        guard let fps, fps > 0, frame >= 0 else { return nil }
        let each = Int(fps.rounded())
        guard each > 0 else { return nil }
        let (seconds, rest) = (frame / each, frame % each)
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        return [seconds / 3600, seconds / 60 % 60, seconds % 60, rest].map(two).joined(separator: ":")
    }
}
