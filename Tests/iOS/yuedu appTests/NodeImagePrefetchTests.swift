@testable import YueduCoreText
import Foundation
import Testing
import UIKit
@testable import yuedu_app

@Suite("Node renderer image prefetch", .serialized)
@MainActor
struct NodeImagePrefetchTests {
    private static func makeImage() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    private final class ImageTracker {
        let limit: Int
        let image: UIImage
        private(set) var active = 0
        private(set) var maxActive = 0
        private(set) var started: [String] = []
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var targetWaiter: CheckedContinuation<Void, Never>?

        init(limit: Int, image: UIImage) {
            self.limit = limit
            self.image = image
        }

        func load(_ source: String) async -> UIImage? {
            active += 1
            maxActive = max(maxActive, active)
            started.append(source)
            if active >= limit, let waiter = targetWaiter {
                targetWaiter = nil
                waiter.resume()
            }
            if !released {
                await withCheckedContinuation { continuation in
                    waiters.append(continuation)
                }
            }
            active -= 1
            return image
        }

        func waitForActive(_ target: Int) async {
            if active >= target { return }
            await withCheckedContinuation { continuation in
                targetWaiter = continuation
            }
        }

        func release() {
            released = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private static func configuration(
        imageLoader: @escaping @MainActor @Sendable (String) async -> UIImage?
    ) -> NodeAttributedStringRenderer.Config {
        .init(
            from: EPUBTestFixtures.renderSettings(),
            textColor: .black,
            renderWidth: 320,
            imageLoader: imageLoader
        )
    }

    private static func imageNodes(_ sources: [String]) -> [RenderableNode] {
        sources.enumerated().map { index, source in
            .paragraph([
                .text("插圖 \(index)"),
                .image(src: source, alt: "", style: .none),
            ], style: .body)
        }
    }

    @Test("loads distinct illustrations concurrently, bounded to four", .timeLimit(.minutes(1)))
    func prefetchesImagesConcurrentlyWithinCap() async {
        let tracker = ImageTracker(limit: 4, image: Self.makeImage())
        let renderer = NodeAttributedStringRenderer(config: Self.configuration { source in
            await tracker.load(source)
        })
        let sources = (0..<8).map { "plate-\($0).png" }
        let renderTask = Task {
            let rendered = await renderer.render(Self.imageNodes(sources))
            return rendered.string.components(separatedBy: "\u{FFFC}").count - 1
        }

        await tracker.waitForActive(4)
        #expect(tracker.active == 4)
        #expect(tracker.maxActive <= 4)

        tracker.release()
        let attachmentCount = await renderTask.value
        #expect(tracker.maxActive == 4)
        #expect(Set(tracker.started) == Set(sources))
        #expect(attachmentCount == sources.count)
    }

    @Test("repeated references reuse one loaded image")
    func repeatedReferencesLoadOnce() async {
        let loads = Locked<Int>(0)
        let image = Self.makeImage()
        let renderer = NodeAttributedStringRenderer(config: Self.configuration { _ in
            loads.withLock { $0 += 1 }
            return image
        })
        let output = await renderer.render(Self.imageNodes(["same.png", "same.png", "same.png"]))

        #expect(loads.withLock { $0 } == 1)
        #expect(output.string.components(separatedBy: "\u{FFFC}").count - 1 == 3)
    }
}
