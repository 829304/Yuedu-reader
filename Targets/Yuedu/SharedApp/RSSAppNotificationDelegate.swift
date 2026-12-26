import UIKit
import UserNotifications

/// The app's `UIApplicationDelegate` (through `@UIApplicationDelegateAdaptor` in `yuedu_appApp`):
/// launch-time setup, orientation, remote notifications and notification responses. The class
/// keeps its first name, which the runtime lookup in `SpringBoardSceneExtensionLookupTests` uses.
final class RSSAppNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        MetricKitDiagnosticReporter.shared.start()
        // Reports a stall the previous run died in, to the diagnostic log.
        MainThreadMonitor.shared.start()
        CrashContext.breadcrumb("app launch (build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
        UNUserNotificationCenter.current().delegate = self
        RSSNotificationManager.shared.start()
        RSSBackgroundRefresh.shared.register()
        RSSBackgroundRefresh.shared.schedule()
        FullBackupAutoSync.shared.registerBackgroundTasks()
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        // The idiom of the window asking; without one, the iPhone mask, which iPad's contains.
        ReaderOrientationController.shared.supportedMask(for: window?.traitCollection.userInterfaceIdiom ?? .phone)
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.list, .banner, .badge, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = RSSNotificationManager.articleAction(from: response)
        await MainActor.run {
            RSSNotificationManager.shared.handleNotificationAction(
                articleID: action.articleID,
                actionIdentifier: action.actionIdentifier
            )
        }
    }
}
