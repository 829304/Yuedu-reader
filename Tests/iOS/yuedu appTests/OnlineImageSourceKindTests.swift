@testable import YueduCoreText
import Foundation
import Testing
@testable import yuedu_app

@Suite("Online image source diagnostics", .serialized)
struct OnlineImageSourceKindTests {
    @Test("data URIs are classified from their metadata header, never the payload")
    func dataURIKindUsesHeaderOnly() {
        let payloadWithSVG = "data:image/png;base64," + String(repeating: "SVG", count: 20_000)
        #expect(OnlineImageLoader.sourceKind(forSource: payloadWithSVG) == "data")
        #expect(OnlineImageLoader.sourceKind(forSource: "data:image/svg+xml;base64,PHN2Zz4=") == "svg")
        #expect(OnlineImageLoader.sourceKind(forSource: "data:image/svg+xml,%3Csvg%2F%3E") == "svg")
        #expect(OnlineImageLoader.sourceKind(forSource: "data:image/png;base64") == "data")
    }

    @Test("http sources and non-loadable paths keep their existing kinds")
    func otherSourceKindsRemainUnchanged() {
        #expect(OnlineImageLoader.sourceKind(forSource: "https://example.com/a.jpg") == "http")
        #expect(OnlineImageLoader.sourceKind(forSource: "http://example.com/a.jpg") == "http")
        #expect(OnlineImageLoader.sourceKind(forSource: "../Images/a.jpg") == "other")
    }
}
