import AppKit
import Foundation
import UserNotifications

/// What the app does around its windows: at launch, when it comes to the front and when it leaves
/// it. The same steps, in the same order, as the iOS app's (`yuedu_appApp`), without what only a
/// phone has.
@MainActor
final class MacAppLaunch {
    private let library: BookStore
    private var started = false
    /// Its own refresh owns the first chapter check (`refreshChapters`).
    private var launchOwnsChapterRefresh = false

    init(library: BookStore) { self.library = library }

    /// Before any store exists: the stores read what these leave behind.
    static func prepare() {
        StorageMigration.runIfNeeded()
        DiagnosticLog.shared.beginSession()
        DeviceIdentity.captureAtLaunch()
        MetricKitDiagnosticReporter.shared.start()
        MainThreadMonitor.shared.start()
        BookSourceStore.shared.whenLoaded { library in
            ExploreMode.initializeIfNeeded(
                hasImportedSources: !library.isEmpty || BookSourceStore.shared.contentsWereLost)
        }
        _ = ExploreTabModel.shared
        #if DEBUG
        if let country = UserDefaults.standard.string(forKey: "debug-storefront-country") {
            PublicLibraryAvailability.shared.receive(countryCode: country)
        } else {
            PublicLibraryAvailability.shared.start()
        }
        #else
        PublicLibraryAvailability.shared.start()
        #endif
        UserFontStorageManager.shared.removeSupersededCopies(keeping: GlobalSettings.shared.userFonts)
        UserFontStorageManager.shared.registerAllOnLaunch()
        GlobalSettings.shared.validateGlobalFontSelection()
        GlobalSettings.shared.loadInitialReaderStyleAssetRevision()
    }

    /// Once the app has finished launching.
    func start() {
        guard !started else { return }
        started = true
        CrashContext.breadcrumb("app launch (build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
        CoreTextFontRegistrationService.cleanupStaleTemporaryFonts()
        RSSNotificationManager.shared.start()
        SharedImportQueueDrainer.shared.bind(bookStore: library)
        LocalBackupManager.shared.bind(bookStore: library)
        DiagnosticScale.publish(bookStore: library, reason: "launch")
        let library = library
        Task(priority: .utility) { await library.restoreMissingCovers() }
        CacheAutoCleaner.shared.bind(CacheManagementService(coverOwner: library, retentionOwner: library))
        CacheAutoCleaner.shared.requestCheck(reason: "launch")
        Task {
            await AppDependencies.live.offlineDownloadManager.reconcileInterruptedDownloads(store: library)
        }
        SourceBrowserPresenter.install()
        WebViewCookieMirror.shared.start()
        BookSourceStore.shared.whenLoaded { sources in
            let voices = GlobalSettings.shared.importedTTSSources
            Task(priority: .utility) {
                await SourceWebLoginCookies.repairOnce(bookSources: sources, ttsSources: voices)
            }
        }
        NetworkPathMonitor.shared.start()
        WebDAVIndexCoordinator.shared.setActive(NSApp.isActive)
        Task { await WebDAVIndexCoordinator.shared.attach(store: library.remoteRecords) }
        library.metadataFill.setActive(NSApp.isActive)
        BookSourceStore.shared.whenLoaded { _ in
            Task { await library.returnTextDeclaredComicsToTextReader() }
        }
        launchOwnsChapterRefresh = true
        refreshChapters()
    }

    /// The app came to the front, at launch too.
    func becameActive() {
        MainThreadMonitor.shared.notePhase("active")
        WebDAVIndexCoordinator.shared.setActive(true)
        library.metadataFill.setActive(true)
        DiagnosticLog.shared.noteBecameActive()
        let library = library
        Task { await PublicLibraryAvailability.shared.refresh() }
        Task {
            await AppDependencies.live.offlineDownloadManager.reconcileInterruptedDownloads(store: library)
        }
        let launchRefreshes = launchOwnsChapterRefresh
        launchOwnsChapterRefresh = false
        if !launchRefreshes { refreshChapters() }
    }

    /// Another app came to the front. The app goes on running, unlike an iPhone's in the
    /// background, but this is the time to have everything on disk and with the cloud: the reader
    /// may close the lid, or go on on another device.
    func resignedActive() {
        guard started else { return }
        MainThreadMonitor.shared.notePhase("inactive")
        library.flushPendingMetadataSave()
        BookSourceStore.shared.flushPendingWrites()
        DiagnosticLog.shared.noteEnteredBackground()
        DiagnosticScale.publish(bookStore: library, reason: "background")
        RSSNotificationManager.shared.updateBadge(unreadCount: RSSStore.shared.totalUnreadCount())
    }

    /// The automatic chapter check after launch and on returning to the foreground.
    private func refreshChapters() {
        let library = library
        Task(priority: .utility) { await ChapterUpdater.refreshAll(bookStore: library, auto: true) }
    }
}
