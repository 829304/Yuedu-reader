import BackgroundTasks
import Combine
import Foundation
import UIKit

/// Nonisolated notification bridge: NotificationCenter can call its block from any
/// thread, so the block only hops to the main actor before touching auto sync.
private enum FullBackupNotificationObserver {
    static func observe(_ handler: @escaping @MainActor @Sendable () -> Void) -> [NSObjectProtocol] {
        let center = NotificationCenter.default
        let block: @Sendable (Notification) -> Void = { _ in
            Task { @MainActor in handler() }
        }
        return [
            center.addObserver(
                forName: .fullBackupDataChanged, object: nil, queue: nil, using: block
            ),
            center.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: nil, using: block
            ),
        ]
    }
}

/// Prevents a manual backup/restore and an automatic backup from writing the same
/// snapshot at once. Both sides run on the main actor, so a simple flag suffices.
@MainActor
enum FullBackupOperationGate {
    private(set) static var isBusy = false

    static func begin() -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        return true
    }

    static func end() {
        isBusy = false
    }
}

/// Automatic full-device backups.
///
/// Triggers:
/// - a change signal (debounced 30 s) while the app is in the foreground;
/// - entering the background: an immediate incremental pass inside a background-time lease;
/// - a foreground 60 s check that runs when the chosen schedule is due or a previous
///   attempt is pending;
/// - `BGAppRefreshTask` / `BGProcessingTask` requests for work while the app is suspended.
///
/// The pending flag and the last successful backup date persist in UserDefaults (both are
/// device-local and excluded from snapshots), so an interrupted or skipped run is retried
/// on the next eligible trigger.
@MainActor
final class FullBackupAutoSync: ObservableObject {
    static let shared = FullBackupAutoSync()
    static let refreshTaskIdentifier = "com.829304.yuedureader.fullBackup.refresh"
    static let processingTaskIdentifier = "com.829304.yuedureader.fullBackup.processing"

    private static let lastBackupKey = "full_backup_last_date"
    private static let debounceInterval: TimeInterval = 30
    private static let periodicInterval: TimeInterval = 60

    @Published private(set) var isRunning = false
    @Published private(set) var lastBackupDate: Date?
    @Published private(set) var statusMessage = ""

    private let engine: FullBackupEngine
    private let manager: WebDAVManager
    private let defaults: UserDefaults
    private var observers: [NSObjectProtocol] = []
    private var debounceTimer: Timer?
    private var periodicTimer: Timer?
    private var activeWork: Task<Void, Never>?
    private var pending: Bool
    private var wasAutoEnabled: Bool
    private var refreshTaskRegistered = false
    private var processingTaskRegistered = false
    private var lastOwnDefaultsWrite: Date?

    private init(
        engine: FullBackupEngine = FullBackupEngine(),
        manager: WebDAVManager = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.engine = engine
        self.manager = manager
        self.defaults = defaults
        lastBackupDate = defaults.object(forKey: Self.lastBackupKey) as? Date
        pending = defaults.bool(forKey: FullBackupPreferences.pendingKey)
        wasAutoEnabled = FullBackupPreferences.autoBackupEnabled(from: defaults)
        startObserving()
    }

    // MARK: - Background task registration

    /// Called from `application(_:didFinishLaunchingWithOptions:)` before launch completes.
    func registerBackgroundTasks() {
        if !refreshTaskRegistered {
            refreshTaskRegistered = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.refreshTaskIdentifier, using: .main
            ) { [weak self] task in
                MainActor.assumeIsolated { self?.handleBackgroundTask(task, processing: false) }
            }
            if !refreshTaskRegistered {
                AppLogger.sync("full backup: BG refresh registration failed", level: .error)
            }
        }
        if !processingTaskRegistered {
            processingTaskRegistered = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.processingTaskIdentifier, using: .main
            ) { [weak self] task in
                MainActor.assumeIsolated { self?.handleBackgroundTask(task, processing: true) }
            }
            if !processingTaskRegistered {
                AppLogger.sync("full backup: BG processing registration failed", level: .error)
            }
        }
    }

    // MARK: - Lifecycle

    func sceneBecameActive() {
        syncLastBackupDate()
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else {
            stopPeriodicTimer()
            return
        }
        startPeriodicTimerIfNeeded()
        if pending || isDue() {
            startAutoWork(reason: "foreground")
        }
    }

    func sceneEnteredBackground() {
        stopPeriodicTimer()
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else { return }
        setPending(true)
        submitBackgroundTasks()
        guard !isRunning, activeWork == nil else { return }
        let lease = FullBackupBackgroundLease()
        lease.onExpire = { [weak self] in
            self?.activeWork?.cancel()
        }
        lease.begin()
        let work = startAutoWork(reason: "background") { _ in
            lease.end()
        }
        if work == nil { lease.end() }
    }

    /// The settings UI calls this when any auto-backup preference changes.
    func preferencesChanged() {
        syncLastBackupDate()
        let enabled = FullBackupPreferences.autoBackupEnabled(from: defaults)
        if enabled && !wasAutoEnabled {
            setPending(true)
        }
        wasAutoEnabled = enabled
        if !enabled {
            stopPeriodicTimer()
            invalidateDebounce()
            activeWork?.cancel()
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskIdentifier)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTaskIdentifier)
            return
        }
        guard hasServer else {
            stopPeriodicTimer()
            return
        }
        if UIApplication.shared.applicationState == .active {
            startPeriodicTimerIfNeeded()
            scheduleDebounce()
        }
        submitBackgroundTasks()
    }

    /// A store persisted data. Coalesced into a debounced backup.
    func noteDataChanged() {
        if let lastOwnDefaultsWrite,
           Date().timeIntervalSince(lastOwnDefaultsWrite) < 2 {
            return
        }
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else { return }
        setPending(true)
        if UIApplication.shared.applicationState == .active {
            scheduleDebounce()
        }
    }

    /// Records a successful backup (manual or automatic) and clears the pending flag
    /// when called by the automatic path.
    func recordBackup(at date: Date) {
        if let current = lastBackupDate ?? defaults.object(forKey: Self.lastBackupKey) as? Date,
           current >= date {
            if lastBackupDate != current { lastBackupDate = current }
            return
        }
        writeOwnDefaults { defaults.set(date, forKey: Self.lastBackupKey) }
        lastBackupDate = date
    }

    // MARK: - Observation and timers

    private func startObserving() {
        guard observers.isEmpty else { return }
        observers = FullBackupNotificationObserver.observe { [weak self] in
            self?.noteDataChanged()
        }
    }

    private func scheduleDebounce() {
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else { return }
        invalidateDebounce()
        let timer = Timer(timeInterval: Self.debounceInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.debounceTimer = nil
                if self.pending || self.isDue() {
                    self.startAutoWork(reason: "change")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        debounceTimer = timer
    }

    private func invalidateDebounce() {
        debounceTimer?.invalidate()
        debounceTimer = nil
    }

    private func startPeriodicTimerIfNeeded() {
        guard periodicTimer == nil else { return }
        let timer = Timer(timeInterval: Self.periodicInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.periodicTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    private func stopPeriodicTimer() {
        periodicTimer?.invalidate()
        periodicTimer = nil
    }

    private func periodicTick() {
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else {
            stopPeriodicTimer()
            return
        }
        syncLastBackupDate()
        if pending || isDue() {
            startAutoWork(reason: "timer")
        }
    }

    // MARK: - Work

    private var hasServer: Bool {
        !manager.serverUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isDue() -> Bool {
        if pending { return true }
        guard let lastBackupDate else { return true }
        let interval = FullBackupPreferences.schedule(from: defaults).interval
        return Date().timeIntervalSince(lastBackupDate) >= interval
    }

    /// Starts a run unless one is active. The returned task completes with whether the
    /// run succeeded (a legitimate skip counts as success).
    @discardableResult
    private func startAutoWork(
        reason: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) -> Task<Void, Never>? {
        guard !isRunning, activeWork == nil,
              FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer,
              FullBackupOperationGate.begin() else {
            return nil
        }
        isRunning = true
        let work = Task { @MainActor [weak self] in
            guard let self else {
                FullBackupOperationGate.end()
                completion?(false)
                return
            }
            let success = await self.performWork(reason: reason)
            self.activeWork = nil
            self.isRunning = false
            FullBackupOperationGate.end()
            completion?(success)
        }
        activeWork = work
        return work
    }

    private func handleBackgroundTask(_ task: BGTask, processing: Bool) {
        submitBackgroundTasks()
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else {
            task.setTaskCompleted(success: true)
            return
        }
        guard !isRunning, activeWork == nil, FullBackupOperationGate.begin() else {
            setPending(true)
            task.setTaskCompleted(success: true)
            return
        }
        isRunning = true
        let reason = processing ? "bg-processing" : "bg-refresh"
        let work = Task { @MainActor [weak self] in
            guard let self else {
                FullBackupOperationGate.end()
                task.setTaskCompleted(success: false)
                return
            }
            let success = await self.performWork(reason: reason)
            self.activeWork = nil
            self.isRunning = false
            FullBackupOperationGate.end()
            task.setTaskCompleted(success: success)
        }
        activeWork = work
        task.expirationHandler = {
            work.cancel()
        }
    }

    private func performWork(reason: String) async -> Bool {
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else {
            return true
        }
        let selection = FullBackupPreferences.selection(from: defaults)
        if FullBackupPreferences.wifiOnly(from: defaults),
           !NetworkPathMonitor.shared.allowsBackgroundWork {
            statusMessage = localized("自動備份等待 Wi-Fi")
            AppLogger.sync("full backup auto: waiting for Wi-Fi (\(reason))", level: .notice)
            return true
        }
        if FullBackupPreferences.chargingOnly(from: defaults), !isChargingOrUnknown {
            statusMessage = localized("自動備份等待充電")
            AppLogger.sync("full backup auto: waiting for power (\(reason))", level: .notice)
            return true
        }
        let defaultsData: Data
        do {
            defaultsData = try FullBackupCatalog.captureDefaultsData(defaults: defaults)
        } catch {
            AppLogger.error("Full backup auto: settings export failed", error: error)
            statusMessage = String(format: localized("自動備份失敗：%@"), error.localizedDescription)
            setPending(true)
            return false
        }
        let connection = FullBackupConnection(
            serverUrl: manager.serverUrl,
            username: manager.username,
            password: manager.password
        )
        let device = FullBackupDeviceInfo(
            deviceId: BackupPayload.deviceId,
            deviceName: UIDevice.current.name,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        )
        statusMessage = localized("正在自動備份…")
        AppLogger.sync("full backup auto: start (\(reason))", level: .notice)
        do {
            let summary = try await engine.backup(
                connection: connection,
                device: device,
                defaultsData: defaultsData,
                secretsPassphrase: FullBackupSecretStore.loadPassphrase(),
                selection: selection
            )
            recordBackup(at: summary.createdAt)
            setPending(false)
            statusMessage = localized("備份成功")
            AppLogger.sync("full backup auto: complete (\(reason))", level: .notice)
            return true
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                statusMessage = localized("已取消")
                AppLogger.sync("full backup auto: cancelled (\(reason))", level: .notice)
                setPending(true)
                return false
            }
            statusMessage = String(format: localized("自動備份失敗：%@"), error.localizedDescription)
            AppLogger.error("Full backup auto: failed", error: error, context: ["reason": reason])
            setPending(true)
            return false
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private var isChargingOrUnknown: Bool {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let state = device.batteryState
        return state == .unknown || state == .charging || state == .full
    }

    // MARK: - Background task requests

    private func submitBackgroundTasks() {
        guard refreshTaskRegistered || processingTaskRegistered else { return }
        guard FullBackupPreferences.autoBackupEnabled(from: defaults), hasServer else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskIdentifier)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTaskIdentifier)
            return
        }
        let schedule = FullBackupPreferences.schedule(from: defaults)
        let earliest = pending
            ? Date()
            : Date(timeIntervalSinceNow: schedule.interval)

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskIdentifier)
        if refreshTaskRegistered {
            let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
            request.earliestBeginDate = earliest
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                AppLogger.sync("full backup: BG refresh submit failed: \(error.localizedDescription)",
                               level: .warning)
            }
        }

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTaskIdentifier)
        let selection = FullBackupPreferences.selection(from: defaults)
        if processingTaskRegistered, selection.includeDownloads {
            let request = BGProcessingTaskRequest(identifier: Self.processingTaskIdentifier)
            request.earliestBeginDate = earliest
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = FullBackupPreferences.chargingOnly(from: defaults)
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                AppLogger.sync("full backup: BG processing submit failed: \(error.localizedDescription)",
                               level: .warning)
            }
        }
    }

    // MARK: - Local state

    private func syncLastBackupDate() {
        let stored = defaults.object(forKey: Self.lastBackupKey) as? Date
        if lastBackupDate != stored { lastBackupDate = stored }
    }

    private func setPending(_ value: Bool) {
        guard pending != value else { return }
        pending = value
        writeOwnDefaults { defaults.set(value, forKey: FullBackupPreferences.pendingKey) }
    }

    private func writeOwnDefaults(_ body: () -> Void) {
        lastOwnDefaultsWrite = Date()
        body()
        lastOwnDefaultsWrite = Date()
    }
}

/// Background time for the incremental pass on the way to the background, ended when the
/// pass finishes or iOS takes the time back and cancels the run.
@MainActor
private final class FullBackupBackgroundLease {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    var onExpire: (@MainActor () -> Void)?

    func begin() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Full Backup") { [weak self] in
            MainActor.assumeIsolated {
                self?.onExpire?()
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
