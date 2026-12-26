import Foundation
import Observation

/// Free edition: every feature is unlocked, so there is no Pro entitlement to check.
/// Kept as the environment value the Mac reader views and checks read.
@MainActor
@Observable
final class MacProStatus {
    var debugIsProActive = true

    var isProActive: Bool { debugIsProActive }

    init() {}

    func check() async {}
}
