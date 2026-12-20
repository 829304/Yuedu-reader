import Foundation
import os

/// Thread-safe wrapper over `DiagnosticLog` for breadcrumbs, persistent context
/// keys and non-fatals — so an exported diagnostic report (or a MetricKit
/// diagnostic, see `MetricKitDiagnosticReporter`) says *what the app was doing*,
/// not just an anonymous stack. Safe to call from any actor/queue.
enum CrashContext {
    private static let log = Logger(subsystem: "com.yuedu.app", category: "CrashContext")

    /// A random id for this install, kept across launches, so the reports of one
    /// install can be told apart from another's. Not derived from anything about
    /// the person or the device.
    static var installID: String {
        let key = "yd_diagnostics_install_id"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: key)
        return created
    }

    /// A timestamped breadcrumb that shows up in the diagnostic log.
    static func breadcrumb(_ message: String) {
        log.debug("🍞 \(message, privacy: .public)")
        DiagnosticLog.shared.record(severity: .info, category: .general, message: "🍞 \(message)")
    }

    /// A key/value describing current state (open book, reader mode, syncing…).
    /// Recorded in the diagnostic log only.
    static func setKey(_ key: String, _ value: String) {
        recordKey(key, value)
    }

    static func setKey(_ key: String, _ value: Int) {
        recordKey(key, String(value))
    }

    static func setKey(_ key: String, _ value: Bool) {
        recordKey(key, value ? "true" : "false")
    }

    private static func recordKey(_ key: String, _ value: String) {
        log.debug("🔑 \(key, privacy: .public)=\(value, privacy: .public)")
        DiagnosticLog.shared.record(severity: .info, category: .general, message: "🔑 \(key)=\(value)")
    }

    /// Record a non-fatal error without crashing the app. `extra` becomes
    /// additional info on the report.
    static func recordNonFatal(
        domain: String,
        code: Int = 0,
        message: String,
        extra: [String: String] = [:]
    ) {
        log.error("⚠️ non-fatal [\(domain, privacy: .public)] \(message, privacy: .public)")
        DiagnosticLog.shared.record(
            severity: .error,
            category: .general,
            message: "⚠️ non-fatal [\(domain)] \(message)",
            detail: extra.isEmpty ? nil : extra.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n")
        )
    }

    /// Records a MetricKit diagnostic as a log line, with its extra context.
    static func recordMetricKitDiagnostic(
        kind: String,
        reason: String,
        frames: [MetricKitCallStack.Frame],
        extra: [String: String]
    ) {
        log.error("⚠️ MetricKit \(kind, privacy: .public) recorded: \(reason, privacy: .public)")
        let detail = extra.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n")
        DiagnosticLog.shared.record(
            severity: .error,
            category: .general,
            message: "⚠️ MetricKit \(kind): \(reason)",
            detail: detail.isEmpty ? nil : detail
        )
    }

    /// Records an issue whose "stack" is the app's own activity names (innermost
    /// first), so the log can be read by what the app was doing — e.g. a
    /// main-thread stall during `library.shelf.save`.
    static func recordActivityIssue(name: String, reason: String, activities: [String]) {
        log.error("⚠️ \(name, privacy: .public): \(reason, privacy: .public)")
        let stack = activities.isEmpty ? ["(no instrumented span)"] : Array(activities.reversed())
        DiagnosticLog.shared.record(
            severity: .error,
            category: .general,
            message: "⚠️ \(name): \(reason)",
            detail: stack.joined(separator: "\n")
        )
    }
}
