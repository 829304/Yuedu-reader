@testable import YueduCoreText
import Foundation
import Testing
import UIKit
@testable import yuedu_app

@Suite("Reader surface background", .serialized)
struct ReaderSurfaceBackgroundTests {
    @Test("loads an image off the main actor and reports a missing file as nil")
    func loadsSavedBackgroundOrNil() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderSurfaceBackgroundTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 8), format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
        }
        let file = directory.appendingPathComponent("background.png")
        try data.write(to: file)

        let image = await ReaderSurfaceBackground.loadImage(at: file)
        #expect(image != nil)
        #expect(image?.size.width == 12)
        #expect(await ReaderSurfaceBackground.loadImage(at: directory.appendingPathComponent("missing.png")) == nil)
    }
}
