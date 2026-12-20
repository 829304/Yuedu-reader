import Combine
import Foundation
import SwiftUI

/// Free edition feature gate.
///
/// Every feature is unlocked from launch. The store keeps the `PremiumFeature`
/// vocabulary the reader and settings screens gate on, so those screens need no
/// branch of their own for the free edition, and publishes a constant `true`.
@MainActor
final class SubscriptionStore: ObservableObject {
    /// Free edition switch: every feature is unlocked from launch.
    static let isFreeEdition = true

    static let shared = SubscriptionStore()

    /// `true` always, in the free edition.
    @Published private(set) var isProActive: Bool = true
    /// `true` from launch: there is nothing to resolve.
    @Published private(set) var hasResolvedEntitlements: Bool = true

    init() {}

    /// The single feature gate. Every feature is unlocked.
    func hasAccess(_ feature: PremiumFeature) -> Bool {
        isProActive
    }
}
