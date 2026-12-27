import Combine
import Foundation

/// Free edition: every feature is unlocked on the Mac too. The store keeps the API the
/// shared screens and Mac shell read, without purchases, accounts or iCloud entitlements.
@MainActor
final class SubscriptionStore: ObservableObject {
    static let shared = SubscriptionStore()

    /// The plans the upstream app sells on iPhone and iPad; unused in the free edition.
    enum ProProduct: String, CaseIterable {
        case lifetime = "com.829304.yuedureader.pro.lifetime"
        case monthly = "com.829304.yuedureader.pro.monthly"
    }

    let status = MacProStatus()

    @Published private(set) var isProActive = true
    @Published private(set) var accountIsProActive = false
    @Published private(set) var accountProductIDs: [String]?
    @Published private(set) var hasResolvedEntitlements = true
    @Published var lastErrorMessage: String?

    private init() {}

    func hasAccess(_ feature: PremiumFeature) -> Bool { true }

    var ownedPlan: ProProduct? { nil }

    func refreshAllEntitlements() async {}
    func reloadProductsIfStorefrontChanged() async {}
}
