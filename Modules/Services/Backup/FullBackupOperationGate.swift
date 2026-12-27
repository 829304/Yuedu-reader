import Foundation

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
