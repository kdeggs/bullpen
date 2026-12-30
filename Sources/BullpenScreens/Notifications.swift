import BullpenCore
import BullpenProtocol
import Foundation
@preconcurrency import UserNotifications

/// Tells the owner what happened, through macOS. It asks for permission the first time there is something to tell.
@MainActor
public final class Notifications: NSObject {
    /// Each kind can be turned off by itself.
    static func key(_ kind: News.Kind) -> String { "notify-\(kind.rawValue)" }
    /// - Parameter saved: What the settings have for it. Nothing until somebody turns it off.
    static func isOn(_ saved: Any?) -> Bool { saved as? Bool ?? true }

    private let queue: Queue
    private let center = UNUserNotificationCenter.current()
    /// Brings the window to the front.
    private let open: @MainActor () -> Void

    public init(_ queue: Queue, open: @escaping @MainActor () -> Void) {
        self.queue = queue
        self.open = open
        super.init()
        center.delegate = self
        center.setNotificationCategories(Self.categories)
        queue.onNews = { [weak self] news in self?.tell(news) }
    }

    private func tell(_ news: [News]) {
        let wanted = news.filter { Self.isOn(UserDefaults.standard.object(forKey: Self.key($0.kind))) }
        guard !wanted.isEmpty else { return }
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            // Buttons that name a version are only known now.
            let own = wanted.compactMap(\.request).filter { $0.kind == .update }.map(Self.category(for:))
            if !own.isEmpty { center.setNotificationCategories(Self.categories.union(own)) }
            for one in wanted { try? await center.add(Self.request(for: one)) }
        }
    }

    /// The buttons say what they do, so each kind of request has its own.
    static var categories: Set<UNNotificationCategory> {
        let actions = ControlAsk.Action.allCases.map { (ChangeRequest.Kind($0), Placement?.none) }
        let places: [Placement] = [.first, .background, .automatic, .byHand(.hold)]
        let all =
            actions + places.map { (.move, $0) } + [
                (.move, nil), (.rerender, nil), (.init(rawValue: "unknown"), nil),
            ]
        return Set(
            all.map { kind, placement in
                let request = ChangeRequest(
                    id: 0, state: .open, kind: kind, job: JobID(0), name: "", placement: placement,
                    requestedBy: "", at: Date())
                return category(for: request)
            })
    }
    private static func category(for request: ChangeRequest) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: category(of: request),
            actions: [
                .init(identifier: "allow", title: Wording.allows(request)),
                .init(identifier: "decline", title: Wording.declines(request)),
            ], intentIdentifiers: [])
    }
    /// Requests with the same buttons share one.
    static func category(of request: ChangeRequest) -> String {
        Wording.allows(request) + "/" + Wording.declines(request)
    }

    static func request(for news: News) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        (content.title, content.body) = (news.title, news.text)
        content.userInfo = ["job": news.job.number, "request": news.request?.id ?? 0]
        if let request = news.request { content.categoryIdentifier = category(of: request) }
        return UNNotificationRequest(identifier: news.id, content: content, trigger: nil)
    }
}

extension Notifications: UNUserNotificationCenterDelegate {
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        let (job, request) = (info["job"] as? Int ?? 0, info["request"] as? Int ?? 0)
        await act(response.actionIdentifier, job: JobID(job), request: request)
    }

    private func act(_ action: String, job: JobID, request: Int) async {
        switch action {
        case "allow", "decline": await queue.answer(request, allows: action == "allow")
        default:
            open()
            if let open = queue.requests.first(where: { $0.id == request }) {
                queue.pick(open)
            } else if job != .noJob {
                queue.open(job)
            }
        }
        // It may not have worked, and then somebody should see why.
        if queue.problem != nil { open() }
    }

    /// Also while the window is in front, because it may show something else.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions { [.banner, .sound] }
}
