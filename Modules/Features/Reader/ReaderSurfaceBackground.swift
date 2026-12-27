import SwiftUI

/// The surface a page is read on: the reading theme's colour, under the saved background's
/// picture when it wears one. The reader draws it behind its pages and its 載入中…, and so does
/// a book still being readied before there is a reader (`ReaderPreparingView`).
struct ReaderSurfaceBackground: View {
    let theme: ReaderTheme
    /// `GlobalSettings.readerBackgroundImageURL(wearing:)`.
    let imageURL: URL?

    @State private var loadedURL: URL?
    @State private var loadedImage: PlatformImage?

    var body: some View {
        // Keep decorative pixels out of layout measurement. A tall image used
        // as a ZStack child reports its aspect-sized height and pushes reader
        // chrome beyond both viewport edges; an overlay inherits the color's
        // already-constrained reader surface instead.
        theme.backgroundColor
            .overlay {
                if let imageURL, loadedURL == imageURL, let loadedImage {
                    Image(platformImage: loadedImage)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .ignoresSafeArea()
            .accessibilityHidden(true)
            .task(id: imageURL) {
                loadedURL = nil
                loadedImage = nil
                guard let imageURL else { return }
                guard let image = await Self.loadImage(at: imageURL), !Task.isCancelled else { return }
                loadedURL = imageURL
                loadedImage = image
            }
    }

    /// Reads and decodes off the main actor; the theme colour stays underneath until it lands.
    nonisolated static func loadImage(at url: URL) async -> PlatformImage? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            AppLogger.cache(
                "reader.background.readFailed",
                error: error,
                context: ["file": url.lastPathComponent],
                level: .notice
            )
            return nil
        }
        return await OnlineImageLoader.decodedImageOffMain(from: data)
    }
}

#Preview("Reading surface · 黑色") {
    ReaderSurfaceBackground(theme: .night, imageURL: nil)
}
