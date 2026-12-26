import SwiftUI

/// Free edition: every feature is unlocked; notes and highlights need no purchase.
struct MacProSheet: View {
    let pro: MacProStatus
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: DSSpacing.lg) {
            Text(localized("閱讀"))
                .font(.headline)
            Button(localized("關閉")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(DSSpacing.xl)
        .frame(width: 280)
    }
}

#Preview {
    MacProSheet(pro: MacProStatus())
}
