import UserNotifications

/// Opens the end-to-end encrypted alert (push protocol v3, docs/push-v3.md; Shared/PushAlertKey.swift)
/// before the notification shows. Anything that fails a check (unknown machine, bad tag, expired,
/// too far ahead, replayed) keeps the relay's generic text, with no buttons and no routing.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var best: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        if content.interruptionLevel == .timeSensitive { content.interruptionLevel = .active }
        let info = request.content.userInfo
        // Nothing from the relay is trusted for routing: host and address come from the opened alert.
        content.userInfo = [:]
        content.categoryIdentifier = ""
        content.title = "Bergr"
        content.body = "New activity on a machine"
        best = content
        if let opened = PushAlertKey.decide(
            m: info["m"] as? String, e: info["e"] as? String, root: PushAlertKey.root(),
            machines: PushAlertKey.machines(), seen: PushAlertKey.seen(), now: .now),
           PushAlertKey.claimSeen(opened.alert.i) {
            let alert = opened.alert, address = alert.addr
            content.title = alert.t
            content.body = alert.b
            content.userInfo = ["host": opened.host, "address": address]
            // One stack per machine: "3 more from <machine>".
            if let group = PushGrouping.result(userInfo: content.userInfo, machines: AgentsSnapshot.load().machines) {
                content.threadIdentifier = group.thread
                content.summaryArgument = group.summaryArgument
            }
            let category = AnswerCategory.pushCategory(question: alert.q, address: address, answerID: alert.a)
            content.categoryIdentifier = category
            if let q = alert.q, AnswerCategory.isAnswerCategory(category) {
                content.body = [alert.b, AnswerCategory.summary(q)].filter { !$0.isEmpty }.joined(separator: "\n")
                content.userInfo.merge(AnswerCategory.userInfo(q, answerID: alert.a)) { _, new in new }
                if let id = alert.a {
                    RemoteAnswer.recordLatest(machine: opened.host, address: address, answerID: id)
                }
            }
        }
        handler = nil  // delivered: iOS running out of time afterwards mustn't deliver it again
        // The conversation's older finished alerts give way to this one instead of stacking up.
        let shown = content.userInfo, id = request.identifier
        Task {
            await ConversationAlerts.removeSuperseded(by: shown, keeping: id)
            contentHandler(content)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let handler, let best { handler(best) }
        handler = nil
    }
}
