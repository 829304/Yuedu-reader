import SwiftUI

/// 關於 Yuedu Reader: this fork's version, tour, source code and in-app legal pages.
struct AboutSupportView: View {
    @Environment(\.openURL) private var openURL
    @Environment(OnboardingState.self) private var onboarding: OnboardingState?
    @State private var showCopiedQQGroup = false
    /// Mirrors the upstream page's optional contact fields; this fork hides them
    /// through `AboutBrandConfig.showsUpstreamContactChannels`.
    private let feedbackEmail: String? = nil
    private let officialQQGroupID: String? = nil
    private let telegramGroupURL: URL? = nil
    private let privacyPolicyURL: URL? = nil
    private let userAgreementURL: URL? = nil
    private let sourceCodeURL = AboutBrandConfig.sourceCodeURL

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    private var feedbackMailURL: URL? {
        guard let feedbackEmail else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = feedbackEmail
        components.queryItems = [
            URLQueryItem(name: "subject", value: localized("yuedu app 反饋"))
        ]
        return components.url
    }

    var body: some View {
        GroupedList {
            Section {
                VStack(spacing: 12) {
                    Image("YueduLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 82, height: 82)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 4)

                    Text(localized("閱讀"))
                        .font(DSFont.title3.weight(.semibold))
                        .foregroundStyle(DSColor.textPrimary)

                    Text(AboutBrandConfig.showsUpstreamContactChannels
                        ? localized("聯絡方式、版本資訊與政策協議")
                        : localized("版本資訊與政策協議"))
                        .font(DSFont.footnote)
                        .foregroundColor(DSColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
            .interfaceSectionSurface()

            Section(header: Text(localized("版本資訊")).foregroundStyle(DSColor.textSecondary)) {
                HStack {
                    Label(localized("版本"), systemImage: "number")
                        .foregroundColor(DSColor.textPrimary)
                        .labelStyle(IconConsistentLabelStyle())
                    Spacer(minLength: 12)
                    Text(Self.appVersion)
                        .font(DSFont.caption)
                        .foregroundColor(DSColor.textSecondary)
                }

                if let onboarding {
                    actionRow(
                        icon: "hand.wave",
                        title: localized("新手導覽"),
                        detail: localized("再看一次 App 介紹和基本操作"),
                        trailingIcon: "chevron.right"
                    ) {
                        withAnimation(DSAnimation.standard) { onboarding.replay() }
                    }
                    .accessibilityIdentifier("about.onboarding")
                }
            }
            .interfaceSectionSurface()

            Section(header: Text(localized("開放原始碼")).foregroundStyle(DSColor.textSecondary)) {
                actionRow(
                    icon: "chevron.left.forwardslash.chevron.right",
                    title: localized("原始碼與開源授權"),
                    detail: localized("取得本版本對應原始碼與 MPL-2.0 授權"),
                    trailingIcon: "arrow.up.right"
                ) {
                    if let url = sourceCodeURL {
                        openURL(url)
                    }
                }
            }
            .interfaceSectionSurface()

            if AboutBrandConfig.showsUpstreamContactChannels,
               feedbackEmail != nil || officialQQGroupID != nil || telegramGroupURL != nil {
                Section(header: Text(localized("聯絡方式")).foregroundStyle(DSColor.textSecondary)) {
                    if let feedbackEmail, let feedbackMailURL {
                        actionRow(
                            icon: "envelope.fill",
                            title: localized("電子郵件"),
                            detail: feedbackEmail,
                            trailingIcon: "arrow.up.right"
                        ) {
                            openURL(feedbackMailURL)
                        }
                    }

                    if let officialQQGroupID {
                        actionRow(
                            icon: "number.circle.fill",
                            title: localized("官方 QQ 群"),
                            detail: officialQQGroupID,
                            trailingIcon: "doc.on.doc"
                        ) {
                            PlatformPasteboard.string = officialQQGroupID
                            showCopiedQQGroup = true
                        }
                    }

                    if let telegramGroupURL {
                        actionRow(
                            icon: "paperplane.fill",
                            title: localized("Telegram 群"),
                            detail: "t.me",
                            trailingIcon: "arrow.up.right"
                        ) {
                            openURL(telegramGroupURL)
                        }
                    }
                }
                .interfaceSectionSurface()
            }

            Section {
                if AboutBrandConfig.usesInAppLegalDocuments {
                    NavigationLink {
                        AboutLegalDocumentView(document: .privacy)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "hand.raised.fill")
                                .font(DSFont.fixed(size: 18, weight: .medium))
                                .frame(width: 28, height: 28)
                                .foregroundColor(DSColor.textPrimary)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(localized("隱私權政策"))
                                    .foregroundColor(DSColor.textPrimary)
                                Text(localized("本機資料、同步與第三方來源說明"))
                                    .font(DSFont.caption)
                                    .foregroundColor(DSColor.textSecondary)
                                    .lineLimit(2)
                            }

                            Spacer(minLength: 12)
                        }
                    }
                    .accessibilityIdentifier("about.privacy_policy")

                    NavigationLink {
                        AboutLegalDocumentView(document: .terms)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text.fill")
                                .font(DSFont.fixed(size: 18, weight: .medium))
                                .frame(width: 28, height: 28)
                                .foregroundColor(DSColor.textPrimary)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(localized("使用者協議"))
                                    .foregroundColor(DSColor.textPrimary)
                                Text(localized("使用規則、第三方內容與責任邊界"))
                                    .font(DSFont.caption)
                                    .foregroundColor(DSColor.textSecondary)
                                    .lineLimit(2)
                            }

                            Spacer(minLength: 12)
                        }
                    }
                    .accessibilityIdentifier("about.user_agreement")
                } else {
                    actionRow(
                        icon: "hand.raised.fill",
                        title: localized("隱私權政策"),
                        detail: localized("本機資料、同步與第三方來源說明"),
                        trailingIcon: "arrow.up.right"
                    ) {
                        if let url = privacyPolicyURL {
                            openURL(url)
                        }
                    }

                    actionRow(
                        icon: "doc.text.fill",
                        title: localized("使用者協議"),
                        detail: localized("使用規則、第三方內容與責任邊界"),
                        trailingIcon: "arrow.up.right"
                    ) {
                        if let url = userAgreementURL {
                            openURL(url)
                        }
                    }
                }
            } header: {
                Text(localized("政策與協議"))
                    .foregroundStyle(DSColor.textSecondary)
            } footer: {
                Text(localized("使用來源配置與第三方服務前，請先閱讀相關條款。"))
                    .dsSectionFooter()
            }
            .interfaceSectionSurface()
        }
        .softScrollEdges()
        .navigationTitle(localized("關於 Yuedu Reader"))
        .toolbarTitleDisplayMode(.inline)
        .themedAppSurface(for: .settings)
        .alert(localized("已複製"), isPresented: $showCopiedQQGroup) {
            Button(localized("好"), role: .cancel) {}
        } message: {
            Text(String(format: localized("已複製 QQ 群號：%@"), officialQQGroupID ?? ""))
        }
    }

    private func actionRow(
        icon: String,
        title: String,
        detail: String,
        trailingIcon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                // Decorative, as the trailing one: VoiceOver reads the row's title and detail,
                // not the symbols' names.
                Image(systemName: icon)
                    .font(DSFont.fixed(size: 18, weight: .medium))
                    .frame(width: 28, height: 28)
                    .foregroundColor(DSColor.textPrimary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .foregroundColor(DSColor.textPrimary)
                    Text(detail)
                        .font(DSFont.caption)
                        .foregroundColor(DSColor.textSecondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 12)

                Image(systemName: trailingIcon)
                    .font(DSFont.caption)
                    .foregroundColor(DSColor.textSecondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
    }
}


#Preview {
    NavigationStack { AboutSupportView() }
}
