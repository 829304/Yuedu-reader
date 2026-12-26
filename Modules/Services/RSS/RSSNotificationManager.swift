import UserNotifications
import os

final class RSSNotificationManager: Sendable {
    static let shared = RSSNotificationManager()

    private enum Constants {
        static let categoryIdentifier = "RSS_NEW_ARTICLE"
        static let markReadActionIdentifier = "RSS_MARK_READ"
        static let markStarredActionIdentifier = "RSS_MARK_STARRED"
        static let openActionIdentifier = "RSS_OPEN_ARTICLE"
        static let notificationIdentifierPrefix = "articleID:"
        static let maxTitleLength = 1000
        static let maxBodyLength = 300
    }

    private let isStarted = OSAllocatedUnfairLock(initialState: false)

    private init() {}

    // MARK: - Start

    @MainActor
    func start(store: RSSStore = .shared) {
        let alreadyStarted = isStarted.withLock { started in
            defer { started = true }
            return started
        }
        guard !alreadyStarted else { return }

        registerCategories()
        // RSS new-article alerts are local notifications; nothing here needs remote push
        // registration (and a re-signed sideloaded build has no aps-environment entitlement).
        // Authorization is requested when the reader turns on 新文章通知 for a source, never at launch.
        updateBadge(unreadCount: store.totalUnreadCount())
    }

    // MARK: - Authorization

    /// Whether the app may deliver RSS alerts right now. Does not prompt.
    func notificationsAuthorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.allowsDelivery(settings.authorizationStatus)
    }

    /// Requests notification permission the first time the reader opts into new-article alerts.
    /// Returns whether alerts can be delivered after the request; a denial is reported by the caller.
    @MainActor
    func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .badge, .sound])
            } catch {
                AppLogger.error("RSS notification authorization failed", error: error)
                return false
            }
        }
        let authorized = await notificationsAuthorized()
        if authorized {
            updateBadge(unreadCount: RSSStore.shared.totalUnreadCount())
        }
        return authorized
    }

    private static func allowsDelivery(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined, .denied:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Badge

    func updateBadge(unreadCount: Int) {
        UNUserNotificationCenter.current().setBadgeCount(unreadCount)
    }

    // MARK: - Notify New Articles

    /// Send local notifications for new unread articles whose source has notifications enabled.
    @MainActor
    func notifyNewArticles(_ articles: [RSSArticleRecord], source: RSSSource) {
        guard source.newArticleNotificationsEnabled, !articles.isEmpty else { return }

        let unreadCount = RSSStore.shared.totalUnreadCount()
        for article in articles {
            guard !article.isRead else { continue }

            let content = UNMutableNotificationContent()
            content.title = source.name
            content.subtitle = truncatedTitle(article.title)
            content.body = truncatedSummary(article.summary)
            content.threadIdentifier = source.id
            content.categoryIdentifier = Constants.categoryIdentifier
            content.sound = .default
            content.badge = NSNumber(value: unreadCount)
            content.userInfo = [
                "sourceID": source.id,
                "articleID": article.id,
                "articleLink": article.link
            ]

            let request = UNNotificationRequest(
                identifier: notificationIdentifier(for: article.id),
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }
    }

    // MARK: - Remove Notifications

    func removeDeliveredNotification(articleID: String) {
        removeDeliveredNotifications(articleIDs: [articleID])
    }

    func removeDeliveredNotifications(articleIDs: [String]) {
        let identifiers = articleIDs.map(notificationIdentifier(for:))
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// Listen for status changes and remove notifications for articles marked as read.
    func onArticlesMarkedRead(articleIDs: [String]) {
        removeDeliveredNotifications(articleIDs: articleIDs)
    }

    // MARK: - Handle Notification Action

    /// The parts of a `UNNotificationResponse` this needs, read where the response arrives:
    /// the response itself is not Sendable.
    nonisolated static func articleAction(from response: UNNotificationResponse) -> (articleID: String?, actionIdentifier: String) {
        (response.notification.request.content.userInfo["articleID"] as? String, response.actionIdentifier)
    }

    @MainActor
    func handleNotificationAction(articleID: String?, actionIdentifier: String) {
        guard let articleID else {
            return
        }
        switch actionIdentifier {
        case Constants.markReadActionIdentifier:
            RSSStore.shared.markRead(articleId: articleID, isRead: true)
        case Constants.markStarredActionIdentifier:
            RSSStore.shared.toggleFavorite(articleId: articleID)
        case Constants.openActionIdentifier, UNNotificationDefaultActionIdentifier:
            break // Handled by SceneDelegate deep link
        default:
            break
        }
    }

    // MARK: - Private

    private func registerCategories() {
        let openAction = UNNotificationAction(
            identifier: Constants.openActionIdentifier,
            title: localized("動作：開啟"),
            options: [.foreground]
        )
        let markReadAction = UNNotificationAction(
            identifier: Constants.markReadActionIdentifier,
            title: localized("標為已讀"),
            options: []
        )
        let markStarredAction = UNNotificationAction(
            identifier: Constants.markStarredActionIdentifier,
            title: localized("加星號"),
            options: []
        )
        let category = UNNotificationCategory(
            identifier: Constants.categoryIdentifier,
            actions: [openAction, markStarredAction, markReadAction],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    private func notificationIdentifier(for articleID: String) -> String {
        Constants.notificationIdentifierPrefix + articleID
    }

    // MARK: - Content Formatting

    private func truncatedTitle(_ title: String) -> String {
        stripped(title, maxUTF8Length: Constants.maxTitleLength)
    }

    private func truncatedSummary(_ summary: String) -> String {
        stripped(summary, maxUTF8Length: Constants.maxBodyLength)
    }

    private func stripped(_ text: String, maxUTF8Length: Int) -> String {
        let stripped = text
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return "" }

        var result = ""
        var byteCount = 0
        for char in stripped {
            let charBytes = String(char).utf8.count
            if byteCount + charBytes > maxUTF8Length { break }
            result.append(char)
            byteCount += charBytes
        }
        return result
    }
}
