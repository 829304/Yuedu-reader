import SwiftUI

/// Inline lock chip for a row that needs Pro. Only shown when the feature is
/// locked, so it never appears in the free edition.
struct ProLockBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
            Text("Pro")
        }
        .font(DSFont.caption2.weight(.semibold))
        .padding(.horizontal, DSSpacing.sm)
        .padding(.vertical, 2)
        .background(DSColor.accentLight)
        .foregroundStyle(DSColor.accent)
        .clipShape(Capsule())
        // One element: on the stack alone, the label reaches the lock and the word alike, and a
        // row combining them read 需要 Pro twice (`OnboardingVoiceOverTests`).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(localized("需要 Pro"))
    }
}
