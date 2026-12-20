import SwiftUI

/// Independent brand metadata for the About screen and in-app legal documents.
///
/// Centralises fork-specific URLs and visibility switches so upstream merges into
/// `ProfileView.swift` stay minimal.
enum AboutBrandConfig {
    /// Corresponding source repository for this MPL-2.0 distribution.
    static let sourceCodeURL = URL(string: "https://github.com/829304/Yuedu-reader")

    /// Upstream personal contact channels (email, QQ group, Telegram) are hidden in this
    /// independent build.
    static let showsUpstreamContactChannels = false

    /// Presents Privacy Policy and User Agreement as native in-app pages rather than
    /// opening external links to `yuedureader.com`.
    static let usesInAppLegalDocuments = true
}

enum AboutLegalDocument: String, Identifiable, Hashable {
    case privacy
    case terms

    var id: String { rawValue }

    var title: String {
        switch self {
        case .privacy:
            localized("隱私權政策")
        case .terms:
            localized("使用者協議")
        }
    }

    var sections: [SectionItem] {
        switch self {
        case .privacy:
            [
                SectionItem(
                    heading: localized("本機資料儲存"),
                    body: localized("書籍、閱讀進度、書籤、來源配置與外觀設定預設僅儲存在你的裝置上，不會自動上傳至開發者伺服器。")
                ),
                SectionItem(
                    heading: localized("同步與備份"),
                    body: localized("啟用 iCloud 同步時，資料會透過你個人的 Apple ID 與 CloudKit 私有資料庫在裝置間同步；啟用 WebDAV 或本機備份時，資料只會寫入你自行設定的伺服器或檔案位置。本應用不營運獨立的帳號或雲端書庫伺服器。")
                ),
                SectionItem(
                    heading: localized("第三方服務與來源配置"),
                    body: localized("當你主動匯入書源、規則模組、RSS 訂閱、OPDS 書庫或設定 AI 與語音服務時，網路請求會直接送往你指定的目標位址；探索頁的公開目錄與閘道僅用於讀取公開榜單與書目資料。")
                ),
                SectionItem(
                    heading: localized("系統權限"),
                    body: localized("區域網路、相簿寫入與語音辨識等系統權限僅會在你實際使用區域網路傳書、儲存圖片或語音功能時請求。")
                ),
            ]
        case .terms:
            [
                SectionItem(
                    heading: localized("使用規則"),
                    body: localized("本應用為免費、無廣告的本機閱讀工具，所有核心閱讀、書架管理、主題自訂與備份功能均免費開放，不含應用內購買或訂閱限制。")
                ),
                SectionItem(
                    heading: localized("第三方內容與免責聲明"),
                    body: localized("本應用不提供、託管或分發任何受版權保護的書籍內容。你自行匯入的書源、規則模組、RSS 與線上服務均由第三方提供，請遵守所在地法律法規並尊重內容版權。")
                ),
                SectionItem(
                    heading: localized("開放原始碼"),
                    body: localized("本應用依 Mozilla Public License 2.0（MPL-2.0）授權釋出原始碼。你可以透過下方連結檢視對應版本的原始碼與授權條款。")
                ),
            ]
        }
    }

    struct SectionItem: Identifiable {
        let id: String
        let heading: String
        let body: String

        init(heading: String, body: String) {
            self.id = heading
            self.heading = heading
            self.body = body
        }
    }
}

struct AboutLegalDocumentView: View {
    @Environment(\.openURL) private var openURL
    let document: AboutLegalDocument

    var body: some View {
        List {
            ForEach(document.sections) { section in
                Section {
                    VStack(alignment: .leading, spacing: DSSpacing.sm) {
                        Text(section.heading)
                            .font(DSFont.headline)
                            .foregroundStyle(DSColor.textPrimary)
                            .accessibilityAddTraits(.isHeader)

                        Text(section.body)
                            .font(DSFont.subheadline)
                            .foregroundStyle(DSColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, DSSpacing.xs)
                }
                .interfaceSectionSurface()
            }

            if document == .terms, let sourceURL = AboutBrandConfig.sourceCodeURL {
                Section {
                    Button {
                        openURL(sourceURL)
                    } label: {
                        HStack(spacing: DSSpacing.md) {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                                .foregroundStyle(DSColor.accent)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                                Text(localized("原始碼與開源授權"))
                                    .foregroundStyle(DSColor.textPrimary)
                                Text(sourceURL.absoluteString)
                                    .font(DSFont.caption)
                                    .foregroundStyle(DSColor.textSecondary)
                            }

                            Spacer(minLength: DSSpacing.sm)

                            Image(systemName: "arrow.up.right")
                                .font(DSFont.caption)
                                .foregroundStyle(DSColor.textSecondary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                }
                .interfaceSectionSurface()
            }
        }
        .softScrollEdges()
        .navigationTitle(document.title)
        .toolbarTitleDisplayMode(.inline)
        .themedAppSurface(for: .settings)
    }
}

#Preview("隱私權政策") {
    NavigationStack {
        AboutLegalDocumentView(document: .privacy)
    }
}

#Preview("使用者協議") {
    NavigationStack {
        AboutLegalDocumentView(document: .terms)
    }
}
