import SwiftUI

/// Cold-launch splash overlay. iOS's real LaunchScreen can't be swapped at
/// runtime, so this paints the user's chosen image over the app root for a
/// moment on the first appearance, then fades out. Presents only when the
/// feature is enabled, Pro is active, and a matching image exists.
struct LaunchImageSplashOverlay: View {
    @Bindable private var settings = GlobalSettings.shared
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var visible = true
    /// The launch has nothing left to show over the app: there is no image, or it has
    /// started fading. What opens by itself at launch (自動接續閱讀) waits for this.
    var onFinished: () -> Void = {}

    /// Latches after the first appearance so returning from the background or a
    /// theme change never replays the splash.
    private static var hasPlayed = false

    private let holdDuration: UInt64 = 1_300_000_000  // 1.3s before fading
    private let minimalHoldDuration: UInt64 = 400_000_000  // 0.4s for non-Pro orphaned image

    var body: some View {
        ZStack {
            if visible, let image = currentImage {
                splash(image)
                    .transition(.opacity)
            }
        }
        .animation(DSAnimation.splashFade, value: visible)
        .task {
            guard !Self.hasPlayed else {
                visible = false
                onFinished()
                return
            }
            Self.hasPlayed = true

            let hasImage = currentImage != nil
            // No image means no splash, however the dismissal timing below turns out.
            if !hasImage { onFinished() }

            guard hasImage else {
                visible = false
                return
            }

            if subscriptionStore.hasAccess(.launchScreen) {
                try? await Task.sleep(nanoseconds: holdDuration)
            } else {
                // Non-Pro with an orphaned image: quick dismiss so the user
                // isn't shown stale branding they can no longer configure.
                try? await Task.sleep(nanoseconds: minimalHoldDuration)
            }
            visible = false
            onFinished()
        }
    }

    private func splash(_ image: UIImage) -> some View {
        GeometryReader { proxy in
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .background(colorScheme == .dark ? Color.black : Color.white)
        }
        .ignoresSafeArea()
    }

    private var currentImage: UIImage? {
        guard settings.launchImageEnabled,
              let url = settings.launchImageURL(for: colorScheme),
              let image = UIImage(contentsOfFile: url.path) else {
            return nil
        }
        return image
    }
}

#Preview {
    LaunchImageSplashOverlay()
        .environmentObject(SubscriptionStore.shared)
}
