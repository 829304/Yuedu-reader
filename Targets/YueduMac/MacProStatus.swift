import Foundation
import Observation

/// Free edition: every feature is unlocked, so there is no Pro entitlement to check.
/// Kept as the environment value the Mac reader views and checks read.
@MainActor
@Observable
final class MacProStatus {
    /// Upstream reader checks toggle this; the free edition always stays unlocked.
    var debugIsProActive = true

    var isProActive: Bool { true }

    init() {}

    func check() async {}
}
