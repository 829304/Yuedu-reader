import Combine
import SwiftUI
import UIKit

/// 完整備份（WebDAV）: full-device snapshots under `/yuedu/full/v2/`.
///
/// Phase 1 keeps the page deliberately small: configure the same WebDAV server as
/// 「WebDAV 同步」, run a manual full backup, and stage a restore from any device's
/// current snapshot. A staged restore is applied on the next cold launch by
/// `FullBackupRestoreBootstrap` before the stores read their files.
struct FullBackupView: View {
    @StateObject private var manager = WebDAVManager.shared
    @StateObject private var controller = FullBackupController()
    @StateObject private var autoSync = FullBackupAutoSync.shared
    @State private var restoreCandidate: FullBackupSnapshotSummary?
    @State private var transferTask: Task<Void, Never>?
    @State private var passphraseInput = ""
    @State private var hasBackupPassphrase = false
    @AppStorage(FullBackupPreferences.includePersonalFilesKey) private var includePersonalFiles = true
    @AppStorage(FullBackupPreferences.includeDownloadsKey) private var includeDownloads = true
    @AppStorage(FullBackupPreferences.wifiOnlyKey) private var wifiOnly = true
    @AppStorage(FullBackupPreferences.autoBackupEnabledKey) private var autoBackupEnabled = false
    @AppStorage(FullBackupPreferences.scheduleKey) private var scheduleRaw = FullBackupSchedule.daily.rawValue
    @AppStorage(FullBackupPreferences.chargingOnlyKey) private var chargingOnly = false

    var body: some View {
        Form {
            serverSection
            selectionSection
            securitySection
            autoBackupSection
            backupSection
            restoreSection
        }
        .softScrollEdges()
        .navigationTitle(localized("完整備份（WebDAV）"))
        .toolbarTitleDisplayMode(.inline)
        .themedAppSurface(for: .settings)
        .task {
            guard hasServer else { return }
            await controller.loadSnapshots(connection: connection, showErrors: false)
        }
        .confirmationDialog(
            localized("要從這份備份恢復嗎？"),
            isPresented: Binding(
                get: { restoreCandidate != nil },
                set: { if !$0 { restoreCandidate = nil } }
            ),
            presenting: restoreCandidate
        ) { snapshot in
            Button(localized("恢復"), role: .destructive) {
                let selected = snapshot
                restoreCandidate = nil
                startRestore(selected)
            }
            Button(localized("取消"), role: .cancel) {}
        } message: { _ in
            Text(localized("目前的資料會被這份備份的內容取代；下載完成後需重新開啟 App 才會生效。"))
        }
        .alert(
            controller.notice?.title ?? "",
            isPresented: Binding(
                get: { controller.notice != nil },
                set: { if !$0 { controller.notice = nil } }
            ),
            presenting: controller.notice
        ) { _ in
            Button(localized("好"), role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
        .onAppear {
            hasBackupPassphrase = FullBackupSecretStore.loadPassphrase() != nil
        }
        .onChange(of: autoBackupEnabled) { _, enabled in
            if enabled {
                disableLegacyWebDAVAutoSync()
            }
            autoSync.preferencesChanged()
        }
        .onChange(of: scheduleRaw) { _, _ in autoSync.preferencesChanged() }
        .onChange(of: chargingOnly) { _, _ in autoSync.preferencesChanged() }
        .onChange(of: includeDownloads) { _, _ in autoSync.preferencesChanged() }
        .onChange(of: manager.serverUrl) { _, _ in autoSync.preferencesChanged() }
    }

    // MARK: - Sections

    private var serverSection: some View {
        Section {
            HStack {
                Text(localized("網址"))
                    .foregroundColor(DSColor.textSecondary)
                TextField("https://example.com/dav", text: $manager.serverUrl)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }
            HStack {
                Text(localized("帳號"))
                    .foregroundColor(DSColor.textSecondary)
                TextField(localized("使用者名稱"), text: $manager.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            HStack {
                Text(localized("密碼"))
                    .foregroundColor(DSColor.textSecondary)
                SecureField(localized("密碼"), text: $manager.password)
            }
        } header: {
            Text(localized("伺服器設定"))
                .foregroundStyle(DSColor.textSecondary)
        }
        .interfaceSectionSurface()
        .disabled(controller.isWorking)
    }

    private var selectionSection: some View {
        Section {
            Toggle(localized("書籍與個人文件"), isOn: $includePersonalFiles)
                .tint(DSColor.accent)
            Toggle(localized("離線下載內容"), isOn: $includeDownloads)
                .tint(DSColor.accent)
            Toggle(localized("僅在 Wi-Fi 下備份與恢復"), isOn: $wifiOnly)
                .tint(DSColor.accent)
        } header: {
            Text(localized("備份內容"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            Text(localized("關閉的分類不會包含在下次備份中；字型、圖示、主題與核心設定一律備份。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
        .disabled(controller.isWorking)
    }

    private var securitySection: some View {
        Section {
            if hasBackupPassphrase {
                Label(localized("已設定備份密碼"), systemImage: "lock.fill")
                    .foregroundColor(DSColor.textPrimary)
            }
            HStack {
                SecureField(localized("備份密碼"), text: $passphraseInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(localized(hasBackupPassphrase ? "更新備份密碼" : "儲存備份密碼")) {
                    saveBackupPassphrase()
                }
                .disabled(passphraseInput.isEmpty)
            }
            if hasBackupPassphrase {
                Button(role: .destructive) {
                    clearBackupPassphrase()
                } label: {
                    Text(localized("清除備份密碼"))
                }
            }
        } header: {
            Text(localized("備份密碼（可選）"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            Text(localized("設定備份密碼後，書源登入狀態、Cookie、AI 與 TTS 金鑰及遠端書庫憑證會以 AES-GCM 加密後包含在備份中；還原時需輸入相同密碼。未設定時不備份這些資料。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
        .disabled(controller.isWorking)
    }

    private var autoBackupSection: some View {
        Section {
            Toggle(localized("自動備份"), isOn: $autoBackupEnabled)
                .tint(DSColor.accent)
            if autoBackupEnabled {
                Picker(localized("頻率"), selection: $scheduleRaw) {
                    ForEach(FullBackupSchedule.allCases) { schedule in
                        Text(localized(schedule.titleKey)).tag(schedule.rawValue)
                    }
                }
                Toggle(localized("僅在充電時自動備份"), isOn: $chargingOnly)
                    .tint(DSColor.accent)
            }
            if autoSync.isRunning {
                HStack(spacing: DSSpacing.md) {
                    ProgressView()
                    Text(localized("正在自動備份…"))
                        .foregroundColor(DSColor.textSecondary)
                }
                .accessibilityElement(children: .combine)
            } else if !autoSync.statusMessage.isEmpty {
                Text(autoSync.statusMessage)
                    .font(DSFont.footnote)
                    .foregroundColor(DSColor.textSecondary)
            }
        } header: {
            Text(localized("自動備份"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                Text(localized("開啟後會在有變更時延遲備份、進入背景時備份，並依所選頻率安排背景更新；iOS 可能依省電與網路狀況延後背景執行。"))
                    .dsSectionFooter()
                Text(localized("啟用自動備份時會停用舊版 WebDAV 自動同步，避免兩套系統同時寫入。"))
                    .dsSectionFooter()
            }
        }
        .interfaceSectionSurface()
        .disabled(controller.isWorking)
    }

    private var backupSection: some View {
        Section {
            if let lastBackupDate = latestBackupDate {
                HStack {
                    Text(localized("上次備份"))
                        .foregroundColor(DSColor.textSecondary)
                    Spacer()
                    Text(lastBackupDate.formatted(date: .abbreviated, time: .shortened))
                        .foregroundColor(DSColor.textPrimary)
                }
            } else {
                HStack {
                    Text(localized("上次備份"))
                        .foregroundColor(DSColor.textSecondary)
                    Spacer()
                    Text(localized("尚未備份"))
                        .foregroundColor(DSColor.textSecondary)
                }
            }

            if controller.isWorking {
                VStack(alignment: .leading, spacing: DSSpacing.sm) {
                    if let value = controller.progressValue {
                        ProgressView(value: value)
                    } else {
                        ProgressView()
                    }
                    if !controller.statusMessage.isEmpty {
                        Text(controller.statusMessage)
                            .font(DSFont.footnote)
                            .foregroundColor(DSColor.textSecondary)
                    }
                    Button(localized("取消")) {
                        transferTask?.cancel()
                    }
                    .foregroundColor(DSColor.accent)
                }
                .accessibilityElement(children: .contain)
            } else {
                Button {
                    startBackup()
                } label: {
                    Label(localized("立即備份"), systemImage: "icloud.and.arrow.up")
                        .foregroundColor(DSColor.accent)
                }
                .disabled(!hasServer)
                if !controller.statusMessage.isEmpty {
                    Text(controller.statusMessage)
                        .font(DSFont.footnote)
                        .foregroundColor(DSColor.textSecondary)
                }
            }
        } header: {
            Text(localized("完整備份"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            Text(localized("完整備份會把這台裝置的書架、閱讀進度、書源與規則、RSS、統計、AI 資料、設定、外觀與書檔上傳到 WebDAV；可再生快取與登入憑證暫不包含。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
    }

    private var restoreSection: some View {
        Section {
            Button {
                Task { await controller.loadSnapshots(connection: connection, showErrors: true) }
            } label: {
                Label(localized("重新整理"), systemImage: "arrow.clockwise")
                    .foregroundColor(DSColor.accent)
            }
            .disabled(!hasServer || controller.isLoadingSnapshots)

            if controller.isLoadingSnapshots {
                HStack(spacing: DSSpacing.md) {
                    ProgressView()
                    Text(localized("正在讀取備份清單…"))
                        .foregroundColor(DSColor.textSecondary)
                }
                .accessibilityElement(children: .combine)
            } else if controller.snapshots.isEmpty {
                Text(localized("沒有可用的備份"))
                    .foregroundColor(DSColor.textSecondary)
            } else {
                ForEach(controller.snapshots) { snapshot in
                    restoreRow(snapshot)
                }
            }
        } header: {
            Text(localized("從備份恢復"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            Text(localized("若備份包含加密憑證，恢復前需先在上方設定該備份的密碼。舊版 WebDAV 同步備份與本地 ZIP 備份仍可在原頁面恢復，之後再執行一次完整備份即可升級至 v2。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
        .disabled(controller.isWorking)
    }

    private func restoreRow(_ snapshot: FullBackupSnapshotSummary) -> some View {
        Button {
            restoreCandidate = snapshot
        } label: {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                HStack {
                    Text(snapshot.deviceName)
                        .foregroundColor(DSColor.textPrimary)
                    Spacer()
                    Image(systemName: "arrow.down.circle")
                        .foregroundColor(DSColor.accent)
                        .accessibilityHidden(true)
                }
                Text(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(DSFont.caption)
                    .foregroundColor(DSColor.textSecondary)
                Text(String(format: localized("版本 %1$@（Build %2$@）"), snapshot.appVersion, snapshot.appBuild))
                    .font(DSFont.caption)
                    .foregroundColor(DSColor.textSecondary)
                Text(String(format: localized("共 %d 個檔案 · %@"), snapshot.fileCount, byteCount(snapshot.totalBytes)))
                    .font(DSFont.caption)
                    .foregroundColor(DSColor.textSecondary)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private var hasServer: Bool {
        !manager.serverUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var latestBackupDate: Date? {
        switch (controller.lastBackupDate, autoSync.lastBackupDate) {
        case let (manual?, automatic?): return max(manual, automatic)
        case let (manual?, nil): return manual
        case let (nil, automatic?): return automatic
        default: return nil
        }
    }

    private var connection: FullBackupConnection {
        FullBackupConnection(
            serverUrl: manager.serverUrl,
            username: manager.username,
            password: manager.password
        )
    }

    private func saveBackupPassphrase() {
        guard FullBackupSecretStore.savePassphrase(passphraseInput) else {
            controller.presentFailure(FullBackupError.secretsFailed)
            return
        }
        hasBackupPassphrase = true
        passphraseInput = ""
        autoSync.noteDataChanged()
    }

    private func clearBackupPassphrase() {
        _ = FullBackupSecretStore.clearPassphrase()
        hasBackupPassphrase = false
        passphraseInput = ""
        autoSync.noteDataChanged()
    }

    private func disableLegacyWebDAVAutoSync() {
        let settings = GlobalSettings.shared
        if settings.webDAVAutoSync {
            settings.webDAVAutoSync = false
        }
        manager.pendingConflict = nil
        UserDefaults.standard.removeObject(forKey: "webdav_auto_unsent_changes")
        UserDefaults.standard.removeObject(forKey: "webdav_auto_paused_conflict")
    }

    private func startBackup() {
        let connection = connection
        let wifiRequired = wifiOnly
        let selection = FullBackupSelection(
            includePersonalFiles: includePersonalFiles,
            includeDownloads: includeDownloads
        )
        let device = FullBackupDeviceInfo(
            deviceId: BackupPayload.deviceId,
            deviceName: UIDevice.current.name,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        )
        transferTask = Task { @MainActor in
            guard canTransfer(wifiRequired: wifiRequired) else { return }
            let defaultsData: Data
            do {
                defaultsData = try FullBackupCatalog.captureDefaultsData()
            } catch {
                controller.presentFailure(error)
                return
            }
            await controller.backup(
                connection: connection,
                device: device,
                defaultsData: defaultsData,
                selection: selection
            )
        }
    }

    private func startRestore(_ snapshot: FullBackupSnapshotSummary) {
        let connection = connection
        let wifiRequired = wifiOnly
        transferTask = Task { @MainActor in
            guard canTransfer(wifiRequired: wifiRequired) else { return }
            await controller.stageRestore(
                connection: connection,
                snapshot: snapshot,
                wifiRequired: wifiRequired
            )
        }
    }

    @MainActor
    private func canTransfer(wifiRequired: Bool) -> Bool {
        if wifiRequired && !NetworkPathMonitor.shared.allowsBackgroundWork {
            controller.presentFailure(FullBackupError.wifiRequired)
            return false
        }
        return true
    }

    private func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct FullBackupNotice: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
final class FullBackupController: ObservableObject {
    @Published private(set) var isWorking = false
    @Published private(set) var statusMessage = ""
    @Published private(set) var progressValue: Double?
    @Published private(set) var snapshots: [FullBackupSnapshotSummary] = []
    @Published private(set) var isLoadingSnapshots = false
    @Published private(set) var lastBackupDate: Date?
    @Published var notice: FullBackupNotice?

    private let engine: FullBackupEngine
    private static let lastBackupKey = "full_backup_last_date"

    init(engine: FullBackupEngine = FullBackupEngine()) {
        self.engine = engine
        lastBackupDate = UserDefaults.standard.object(forKey: Self.lastBackupKey) as? Date
    }

    func loadSnapshots(connection: FullBackupConnection, showErrors: Bool) async {
        guard !connection.serverUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            snapshots = []
            return
        }
        isLoadingSnapshots = true
        defer { isLoadingSnapshots = false }
        do {
            snapshots = try await engine.snapshots(connection: connection)
        } catch {
            if showErrors {
                presentFailure(error)
            }
            AppLogger.sync("full backup: snapshot list failed: \(error.localizedDescription)", level: .warning)
        }
    }

    func backup(
        connection: FullBackupConnection,
        device: FullBackupDeviceInfo,
        defaultsData: Data,
        selection: FullBackupSelection = .all
    ) async {
        guard FullBackupOperationGate.begin() else {
            presentFailure(FullBackupError.operationInProgress)
            return
        }
        isWorking = true
        statusMessage = localized("正在準備備份…")
        progressValue = nil
        defer {
            isWorking = false
            progressValue = nil
            FullBackupOperationGate.end()
        }
        do {
            let summary = try await engine.backup(
                connection: connection,
                device: device,
                defaultsData: defaultsData,
                secretsPassphrase: FullBackupSecretStore.loadPassphrase(),
                selection: selection
            ) { [weak self] progress in
                Task { @MainActor [weak self] in self?.apply(progress) }
            }
            lastBackupDate = summary.createdAt
            FullBackupAutoSync.shared.recordBackup(at: summary.createdAt)
            statusMessage = localized("備份成功")
            await loadSnapshots(connection: connection, showErrors: false)
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                statusMessage = localized("已取消")
                return
            }
            statusMessage = error.localizedDescription
            presentFailure(error)
        }
    }

    func stageRestore(
        connection: FullBackupConnection,
        snapshot: FullBackupSnapshotSummary,
        wifiRequired: Bool
    ) async {
        if wifiRequired && !NetworkPathMonitor.shared.allowsBackgroundWork {
            presentFailure(FullBackupError.wifiRequired)
            return
        }
        guard FullBackupOperationGate.begin() else {
            presentFailure(FullBackupError.operationInProgress)
            return
        }
        isWorking = true
        statusMessage = localized("正在下載備份…")
        progressValue = nil
        defer {
            isWorking = false
            progressValue = nil
            FullBackupOperationGate.end()
        }
        do {
            try await engine.stageRestore(
                connection: connection,
                summary: snapshot,
                secretsPassphrase: FullBackupSecretStore.loadPassphrase()
            ) { [weak self] progress in
                Task { @MainActor [weak self] in self?.apply(progress) }
            }
            statusMessage = localized("備份已下載")
            notice = FullBackupNotice(
                title: localized("備份已下載"),
                message: localized("請關閉並重新開啟 App 完成恢復。")
            )
        } catch {
            if Task.isCancelled || Self.isCancellation(error) {
                statusMessage = localized("已取消")
                return
            }
            statusMessage = error.localizedDescription
            presentFailure(error)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    func presentFailure(_ error: Error) {
        notice = FullBackupNotice(
            title: localized("操作失敗"),
            message: error.localizedDescription
        )
    }

    private func apply(_ progress: FullBackupProgress) {
        switch progress.phase {
        case .uploading(let completed, let total, let name):
            guard total > 0 else { return }
            progressValue = Double(completed) / Double(total)
            let displayName = name.isEmpty ? localized("完成") : name
            statusMessage = String(
                format: localized("正在備份 %1$d/%2$d：%3$@"),
                min(completed + 1, total), total, displayName
            )
        case .downloading(let completedBytes, let totalBytes):
            let fraction = totalBytes > 0 ? Double(completedBytes) / Double(totalBytes) : 0
            progressValue = fraction
            statusMessage = String(
                format: localized("正在下載備份 %d%%"),
                Int((fraction * 100).rounded())
            )
        }
    }
}

#Preview {
    NavigationStack {
        FullBackupView()
    }
}
