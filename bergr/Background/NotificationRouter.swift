import Foundation
import Observation
import UserNotifications

/// Where a tapped notification wants to go. RootView reads `pending` and clears it.
@MainActor @Observable
final class NotificationRouter {
    static let shared = NotificationRouter()
    var pending: (host: UUID, address: String)?

    /// What the app is showing now, so banners are skipped for the terminal on screen.
    /// Opening a conversation clears its alerts from Notification Center: they've been seen.
    @ObservationIgnored var focused: (host: UUID, address: String)? {
        didSet { if let focused { Self.clearDelivered(host: focused.host, address: focused.address) } }
    }

    /// Removes this machine's delivered alerts for terminals that no longer exist.
    static func clearGone(host: UUID, live: Set<String>) {
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let ids = await center.deliveredNotifications().filter {
                let info = $0.request.content.userInfo
                guard let target = NotificationDelegate.target(info) ?? PushRegistration.shared.target(info),
                      target.host == host, target.address != AnswerCategory.healthAddress else { return false }
                return !live.contains(target.address)
            }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    static func clearDelivered(host: UUID, address: String) {
        guard !debugFlag("bergr.demo") else { return }
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let ids = await center.deliveredNotifications().filter {
                let info = $0.request.content.userInfo
                guard let target = NotificationDelegate.target(info) ?? PushRegistration.shared.target(info) else { return false }
                return target.host == host && target.address == address
            }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }
}

/// Receives taps on notifications and decides whether to show banners in the foreground.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static func target(_ info: [AnyHashable: Any]) -> (host: UUID, address: String)? {
        guard let host = (info["host"] as? String).flatMap(UUID.init(uuidString:)),
              let address = info["address"] as? String else { return nil }
        return (host, address)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard !debugFlag("bergr.demo") else { return }
        let info = response.notification.request.content.userInfo
        // "Remind me in 1 h": re-post the same alert locally; nothing else to do.
        if response.actionIdentifier == AnswerCategory.snoozeAction {
            try? await center.add(AnswerCategory.snoozeRequest(from: response.notification.request.content))
            return
        }
        // An answer button: awaited here, so a background action (answered through the relay)
        // finishes before iOS suspends the app again.
        let answer: (AnswerNotificationRequest, (AnswerNotificationRequest) async -> Void)? = await MainActor.run {
            guard let target = Self.target(info) ?? PushRegistration.shared.target(info),
                  target.address != AnswerCategory.healthAddress,
                  let request = AnswerCategory.request(
                    actionIdentifier: response.actionIdentifier, info: info, target: target),
                  let handler = AnswerNotificationBridge.handler else { return nil }
            return (request, handler)
        }
        if let (request, handler) = answer {
            await handler(request)
            return
        }
        await MainActor.run {
            // Local alerts carry Bergr's host id; pushes name the machine by hostname.
            guard let target = Self.target(info) ?? PushRegistration.shared.target(info) else { return }
            // A machine health alert has no terminal or chat: it just opens the app.
            if target.address == AnswerCategory.healthAddress { return }
            // An answer button: the app answers (iOS), or opens the chat when it can't or the
            // question isn't the same any more.
            if let request = AnswerCategory.replyRequest(
                actionIdentifier: response.actionIdentifier,
                text: (response as? UNTextInputNotificationResponse)?.userText, target: target,
                question: AnswerCategory.question(in: info)?.title),
               let handler = AnswerNotificationBridge.replyHandler {
                handler(request)
                return
            }
            NotificationRouter.shared.pending = target
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        if debugFlag("bergr.demo"), notification.request.identifier != "bergr.demo.sample" { return [] }
        let target = Self.target(notification.request.content.userInfo)
        let onScreen = await MainActor.run {
            guard let target, let focused = NotificationRouter.shared.focused else { return false }
            return focused.host == target.host && focused.address == target.address
        }
        return onScreen ? [] : [.banner, .list, .sound]
    }
}
