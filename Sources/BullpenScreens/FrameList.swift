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
            case .rerendered: frame.tries > 1 || frame.isAgain == true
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
    var filter = Filter.all {
        didSet {
            guard filter != oldValue else { return }
            arrange()
            // Whoever asks for the slow ones wants to see one, and not what was on screen before.
            if !shown.contains(where: { $0.frame == picked }), let first = shown.first { pick(first.frame) }
        }
    }
    /// Several at once, to mark them together. Empty while there is only the one on screen.
    private(set) var selected = FrameSet()
    /// Where the selection ends that the Shift key makes. It begins at the frame on screen.
    private(set) var end: Int?
    var order = Order.number { didSet { if order != oldValue { arrange() } } }
    /// The number of the frame that somebody looks at.
    private(set) var picked: Int?
    /// Where it stands among the shown ones, or stood before it left them.
    private var place = 0

    var current: FramesAsk.Frame? { all.first { $0.frame == picked } }
    var marked: FrameSet { FrameSet(all.filter { $0.isMarked == true }.map(\.frame)) }
    func count(_ filter: Filter) -> Int { all.count { filter.takes($0) } }

    mutating func take(_ answer: FramesAsk.Answer, of job: JobID) {
        if self.job != job { self = FrameList(order: order) }
        self.job = job
        left = answer.framesLeft
        guard let frames = answer.frames else { return }
        (version, all) = (answer.version, frames)
        arrange()
    }

    init() {}
    /// For another job.
    init(order: Order) { self.order = order }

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
            picked = (order == .number ? shown.last : shown.first)?.frame ?? all.last?.frame
        }
        // A command is only for what somebody can see.
        if !selected.isEmpty { select(selected.intersection(FrameSet(shown.map(\.frame)))) }
        findPlace()
    }
    private mutating func select(_ some: FrameSet) {
        selected = some.count > 1 ? some : FrameSet()
        if selected.isEmpty { end = nil }
    }
    private mutating func findPlace() {
        if let now = shown.firstIndex(where: { $0.frame == picked }) { place = now }
    }

    mutating func pick(_ frame: Int) {
        guard all.contains(where: { $0.frame == frame }) else { return }
        (picked, selected, end) = (frame, FrameSet(), nil)
        findPlace()
    }
    /// With the Command key: adds one to the others, or takes it away.
    mutating func toggle(_ frame: Int) {
        guard let picked, all.contains(where: { $0.frame == frame }) else { return pick(frame) }
        let now = selected.isEmpty ? FrameSet([picked]) : selected
        let new = now.contains(frame) ? now.subtracting(FrameSet([frame])) : now.union(FrameSet([frame]))
        end = nil
        // The one on screen is always one of them.
        if !new.contains(picked), let near = new.frames.min(by: { abs($0 - picked) < abs($1 - picked) }) {
            self.picked = near
            findPlace()
        }
        select(new)
    }
    /// With the Shift key: everything that is shown from the one on screen to this one.
    mutating func extend(to frame: Int) {
        end = frame
        select(between(frame))
    }
    /// The same with the arrow keys, one frame further or back.
    mutating func extend(by step: Int) {
        guard let from = shown.firstIndex(where: { $0.frame == end ?? picked }) else { return }
        extend(to: shown[min(shown.count - 1, max(0, from + step))].frame)
    }
    func between(_ frame: Int) -> FrameSet {
        guard let start = shown.firstIndex(where: { $0.frame == picked }),
            let end = shown.firstIndex(where: { $0.frame == frame })
        else { return FrameSet([frame]) }
        return FrameSet(shown[min(start, end)...max(start, end)].map(\.frame))
    }

    /// Goes to the next one that is shown, also from a frame that the filter leaves out.
    mutating func move(by step: Int) {
        guard !shown.isEmpty, let picked else { return }
        var next = place + step
        if !shown.contains(where: { $0.frame == picked }) {
            // The one after it has taken its place.
            let after = order == .number ? shown.firstIndex { $0.frame > picked } ?? shown.count : place
            next = step > 0 ? after : after - 1
        }
        (selected, end) = (FrameSet(), nil)
        place = min(shown.count - 1, max(0, next))
        self.picked = shown[place].frame
    }

    /// Before the service has answered, so that a click shows at once.
    mutating func mark(_ frame: Int, _ isMarked: Bool) { mark(FrameSet([frame]), isMarked) }
    mutating func mark(_ some: FrameSet, _ isMarked: Bool) {
        let chosen = Set(some.frames)
        var new = all
        for place in new.indices where chosen.contains(new[place].frame) {
            new[place].isMarked = isMarked ? true : nil
        }
        all = new
        let keeps = picked
        arrange()
        picked = keeps
    }

    /// The number that the sequence of a job begins with: of the range it renders, or else of its finished frames.
    func start(of job: JobReport) -> Int? { job.details?.frames?.first ?? all.first?.frame }

    /// Hours, minutes, seconds and the frame within the second, where the frame is in a video of the whole sequence.
    /// Such a video begins at zero with the first number, and has a place for every number after it, because a frame
    /// that isn't there is repeated.
    static func timecode(_ frame: Int, from start: Int?, fps: Double?) -> String? {
        guard let start, let fps, fps > 0, frame >= start else { return nil }
        let each = Int(fps.rounded())
        guard each > 0 else { return nil }
        let (seconds, rest) = ((frame - start) / each, (frame - start) % each)
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        return [seconds / 3600, seconds / 60 % 60, seconds % 60, rest].map(two).joined(separator: ":")
    }
}
