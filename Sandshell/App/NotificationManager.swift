import AppKit
import UserNotifications

/// Sends a macOS notification when a session finishes working and navigates back
/// to that session when the notification is tapped.
@MainActor
final class NotificationManager: NSObject {
    static let shared = NotificationManager()

    /// Called (on the main actor) when the user taps a work-complete notification.
    /// `AppDelegate` sets this to find the right window and select the session.
    var onSessionTap: ((UUID) -> Void)?

    func requestPermission() {
        guard !AutomatedRun.isActive else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([Self.networkCategory])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: Network requests

    private static let networkCategoryID = "network-request"
    private static let networkAllow = "network-allow"
    private static let networkEverywhere = "network-allow-everywhere"
    private static let networkDismiss = "network-dismiss"
    private static let networkBlock = "network-block-everywhere"

    /// A network request's answers, on its notification.
    private static let networkCategory = UNNotificationCategory(
        identifier: networkCategoryID,
        actions: [UNNotificationAction(identifier: networkAllow, title: "Allow", options: []),
                  UNNotificationAction(identifier: networkEverywhere, title: "Allow Everywhere", options: []),
                  UNNotificationAction(identifier: networkDismiss, title: "Don’t Allow", options: []),
                  UNNotificationAction(identifier: networkBlock, title: "Block Everywhere", options: [.destructive])],
        intentIdentifiers: [], options: [])

    /// Called when a network request's notification is clicked (not one of its
    /// buttons): `AppDelegate` shows the Network Requests window.
    var onNetworkRequestTap: ((String) -> Void)?

    /// A sandbox is waiting to reach a host (`NetworkRequests`).
    func sendNetworkRequest(_ request: NetworkRequest) {
        guard !AutomatedRun.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = NetworkRequests.question(request)
        content.body = NetworkRequests.explanation
        content.sound = .default
        content.categoryIdentifier = Self.networkCategoryID
        content.threadIdentifier = "network-\(request.sandbox)"
        content.userInfo = ["networkRequest": request.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: Self.networkID(request.id), content: content, trigger: nil))
    }

    /// Answered, or gone from sbx's list.
    func withdrawNetworkRequest(id: String) {
        guard !AutomatedRun.isActive else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.networkID(id)])
    }

    private static func networkID(_ id: String) -> String { "network-\(id)" }

    /// A network request's notification answered or clicked.
    private func handleNetworkResponse(id: String, action: String) {
        let answer: NetworkAnswer? = switch action {
        case Self.networkAllow: .allow
        case Self.networkEverywhere: .allowEverywhere
        case Self.networkDismiss: .dismiss
        case Self.networkBlock: .blockEverywhere
        default: nil
        }
        guard let answer else {
            NSApp.activate()
            onNetworkRequestTap?(id)
            return
        }
        let requests = NetworkRequests.shared
        Task {
            // Gone meanwhile (answered elsewhere): nothing to do.
            if requests.request(id: id) == nil { await requests.refresh() }
            guard let request = requests.request(id: id) else { return }
            requests.answerAndTell(request, answer)
        }
    }

    /// Fire a work-complete notification for `sessionID`.
    /// Skipped if the session is currently selected and the app is in the foreground
    /// (the user can already see the result).
    func sendWorkComplete(sessionID: UUID,
                          agentName: String,
                          sessionName: String,
                          lastPrompt: String?,
                          workSeconds: TimeInterval,
                          workdir: String) {
        guard !AutomatedRun.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(agentName) finished — \(sessionName)"
        if let p = lastPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            content.subtitle = p.count > 80 ? String(p.prefix(77)) + "…" : p
        }
        var bodyParts: [String] = []
        if workSeconds >= 1 { bodyParts.append(formatWorkTime(workSeconds)) }
        bodyParts.append(workdir.tildeAbbreviated)
        content.body = bodyParts.joined(separator: " · ")
        content.sound = .default
        content.userInfo = ["sessionID": sessionID.uuidString]

        let request = UNNotificationRequest(
            identifier: "work-done-\(sessionID.uuidString)",
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// The agent is waiting on the person (a question, a permission).
    func sendNeedsInput(sessionID: UUID, agentName: String, sessionName: String, text: String) {
        guard !AutomatedRun.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(agentName) needs you — \(sessionName)"
        content.body = text.count > 160 ? String(text.prefix(157)) + "…" : text
        content.sound = .default
        content.threadIdentifier = sessionID.uuidString
        content.userInfo = ["sessionID": sessionID.uuidString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: Self.needsInputID(sessionID), content: content, trigger: nil))
    }

    /// An agent asked to tell the person something (`sandshell-notify`).
    func sendAgentNote(sessionID: UUID?, agentName: String, sessionName: String?, title: String?, message: String) {
        guard !AutomatedRun.isActive else { return }
        let content = UNMutableNotificationContent()
        let title = title.flatMap { $0.isEmpty ? nil : $0 }
        content.title = title ?? [agentName, sessionName].compactMap { $0 }.joined(separator: " — ")
        if title != nil, let sessionName { content.subtitle = "\(agentName) — \(sessionName)" }
        content.body = message.count > 300 ? String(message.prefix(297)) + "…" : message
        content.sound = .default
        if let sessionID {
            content.threadIdentifier = sessionID.uuidString
            content.userInfo = ["sessionID": sessionID.uuidString]
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "note-\(UUID().uuidString)", content: content, trigger: nil))
    }

    /// The agent stopped waiting (answered, cancelled, or its chat closed):
    /// take its "needs you" out of Notification Center.
    func withdrawNeedsInput(sessionID: UUID) {
        guard !AutomatedRun.isActive else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.needsInputID(sessionID)])
    }

    private static func needsInputID(_ sessionID: UUID) -> String { "needs-input-\(sessionID.uuidString)" }

    /// Posted (object: session UUID) when a background-task notification is
    /// tapped: the pane showing that session opens its task list.
    static let showBackgroundTasks = Notification.Name("SandshellShowBackgroundTasks")

    /// A session's background task (subagent, background command, Monitor) finished.
    func sendBackgroundTaskDone(sessionID: UUID, sessionName: String, task: BackgroundTask) {
        guard !AutomatedRun.isActive else { return }
        let content = UNMutableNotificationContent()
        let what: String
        switch task.kind {
        case .agent: what = "Subagent"
        case .shell: what = "Background command"
        case .monitor: what = "Monitor"
        case .workflow: what = "Workflow"
        }
        switch task.state {
        case .failed: content.title = "\(what) failed — \(task.title)"
        case .stopped: content.title = "\(what) stopped — \(task.title)"
        default: content.title = "\(what) finished — \(task.title)"
        }
        content.subtitle = sessionName
        var body: [String] = []
        if let summary = task.summary, !summary.isEmpty { body.append(summary) }
        let seconds = task.duration()
        if seconds >= 1 { body.append(formatWorkTime(seconds)) }
        content.body = body.joined(separator: " · ")
        content.sound = .default
        content.threadIdentifier = sessionID.uuidString
        content.userInfo = ["sessionID": sessionID.uuidString, "backgroundTask": task.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "bg-\(sessionID.uuidString)-\(task.id)", content: content, trigger: nil))
    }

}

extension NotificationManager: @preconcurrency UNUserNotificationCenterDelegate {
    /// Show the notification as a banner even while Sandshell is active, so that
    /// background sessions (not currently selected) surface their completion.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                 willPresent notification: UNNotification,
                                 withCompletionHandler handler: @escaping (UNNotificationPresentationOptions) -> Void) {
        handler([.banner, .sound])
    }

    /// Bring the app to the front and select the session that finished.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                 didReceive response: UNNotificationResponse,
                                 withCompletionHandler handler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let id = info["networkRequest"] as? String {
            handleNetworkResponse(id: id, action: response.actionIdentifier)
        } else if let raw = info["sessionID"] as? String, let id = UUID(uuidString: raw) {
            NSApp.activate()
            onSessionTap?(id)
            if info["backgroundTask"] != nil {
                NotificationCenter.default.post(name: Self.showBackgroundTasks, object: id)
            }
        }
        handler()
    }
}
