import Foundation
import Testing

/// Root screens read their cached source lists from publishers; observing `BookSourceStore`
/// as a view object invalidated every tab body on each source edit.
@Suite("Root store observation", .serialized)
struct RootStoreObservationTests {
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test("root source lists are driven by publishers, not observed stores")
    func rootsDoNotObserveBookSourceStore() throws {
        let files = [
            "Modules/Features/Explore/Home/ExploreHome.swift",
            "Modules/Features/Library/LibraryTabRoot.swift",
            "Modules/Features/Library/LibraryEntries.swift",
        ]
        for file in files {
            let source = try String(
                contentsOf: Self.repositoryRoot.appendingPathComponent(file),
                encoding: .utf8
            )
            #expect(!source.contains("@ObservedObject private var sourceStore"))
            #expect(source.contains("private let sourceStore = BookSourceStore.shared"))
        }
    }
}
