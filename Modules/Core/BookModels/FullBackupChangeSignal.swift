import Foundation

extension Notification.Name {
    /// Posted by stores after they persist user data. Auto backup coalesces these into a
    /// debounced incremental backup. Kept in a cross-platform folder because the shelf
    /// store is compiled for the Mac target as well.
    static let fullBackupDataChanged = Notification.Name("YueduFullBackupDataChanged")
}

enum FullBackupChangeSignal {
    static func noteChange() {
        NotificationCenter.default.post(name: .fullBackupDataChanged, object: nil)
    }
}
