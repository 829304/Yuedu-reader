import SwiftUI
import UIKit

/// 新文章通知 opt-in shown in the RSS add/edit sheets. The footer explains the system
/// prompt before it appears; a denied or unavailable permission points to Settings and
/// leaves the toggle off.
struct RSSNotificationToggleSection: View {
    @Binding var isEnabled: Bool
    @State private var showPermissionAlert = false

    var body: some View {
        Section {
            Toggle(localized("新文章通知"), isOn: $isEnabled)
                .tint(DSColor.accent)
        } footer: {
            Text(localized("有新文章時發送通知；首次開啟會請求系統通知權限。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
        .onChange(of: isEnabled) { _, enabled in
            guard enabled else { return }
            Task { @MainActor in
                if !(await RSSNotificationManager.shared.requestAuthorization()) {
                    isEnabled = false
                    showPermissionAlert = true
                }
            }
        }
        .alert(localized("通知權限未開啟"), isPresented: $showPermissionAlert) {
            Button(localized("前往設定")) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button(localized("好"), role: .cancel) {}
        } message: {
            Text(localized("可在系統設定的「閱讀」>「通知」中允許通知，再回來開啟新文章提醒。"))
        }
    }
}

#Preview("新文章通知") {
    @Previewable @State var enabled = false
    Form {
        RSSNotificationToggleSection(isEnabled: $enabled)
    }
}
