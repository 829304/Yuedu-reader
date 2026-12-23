import Foundation
import Testing
import UIKit
@testable import YueduCoreText
@testable import yuedu_app

@Suite("Browser EPUB image prefetch", .serialized)
@MainActor
struct BrowserEPUBImagePrefetchTests {
    private static func png(red: CGFloat, green: CGFloat, blue: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: format).pngData { context in
            UIColor(red: red, green: green, blue: blue, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    @Test("prefetches every publication image and skips injected addition sources")
    func prefetchesPublicationImagesOnly() async throws {
        let names = (0..<6).map { "pic\($0).png" }
        let body = names.map { "<img src=\"Images/\($0)\">" }.joined()
            + "<img src=\"yd-added:card/0/1\">"
        let manifest = names.enumerated().map { index, name in
            "<item id=\"p\(index)\" href=\"Images/\(name)\" media-type=\"image/png\"/>"
        }.joined()
        var entries: [String: Data] = [
            "mimetype": Data("application/epub+zip".utf8),
            "META-INF/container.xml": Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """.utf8),
            "OEBPS/content.opf": Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package version="3.0" unique-identifier="bookid" xmlns="http://www.idpf.org/2007/opf">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="bookid">urn:uuid:prefetch-fixture</dc:identifier>
                <dc:title>Prefetch Fixture</dc:title>
                <dc:language>zh</dc:language>
              </metadata>
              <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="page1" href="page1.xhtml" media-type="application/xhtml+xml"/>
                \(manifest)
              </manifest>
              <spine><itemref idref="page1"/></spine>
            </package>
            """.utf8),
            "OEBPS/nav.xhtml": Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
              <head><title>Nav</title></head>
              <body><nav epub:type="toc"><ol><li><a href="page1.xhtml">Page 1</a></li></ol></nav></body>
            </html>
            """.utf8),
            "OEBPS/page1.xhtml": Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml">
              <head><title>Page 1</title></head>
              <body>\(body)</body>
            </html>
            """.utf8),
        ]
        for (index, name) in names.enumerated() {
            let value = CGFloat(index) / CGFloat(names.count)
            entries["OEBPS/Images/\(name)"] = Self.png(red: value, green: 0.4, blue: 0.6)
        }

        let archiveURL = try await EPUBTestFixtures.makeArchive(entries: entries)
        defer { try? FileManager.default.removeItem(at: archiveURL.deletingLastPathComponent()) }
        let session = try await PublicationSession.open(sourceURL: archiveURL)
        let adapter = EPUBBrowserLayoutResourceAdapter(session: session)

        let prefetched = await adapter.prefetchImages(
            forChapter: 0,
            html: entries["OEBPS/page1.xhtml"].flatMap { String(data: $0, encoding: .utf8) } ?? "",
            renderWidth: 320
        )

        #expect(Set(prefetched.keys) == Set(names.map { "Images/\($0)" }))
        #expect(prefetched.values.allSatisfy { $0.size.width > 0 && $0.size.height > 0 })
    }
}
