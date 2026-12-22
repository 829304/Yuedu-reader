import Foundation
import Testing
@testable import yuedu_app

/// A popular title merged from hundreds of sources used to rebuild its row presentation over
/// every existing origin on each append and scan the origin array for duplicates. Appending
/// must keep the same presentation and membership checks as constructing from the full list.
@Suite("SearchBook incremental row state", .serialized)
struct SearchBookIncrementalStateTests {

    private func origin(
        _ sourceId: UUID,
        url: String,
        intro: String = "",
        lastChapter: String = "",
        runtimeVariables: [String: String]? = nil
    ) -> BookOrigin {
        BookOrigin(
            sourceId: sourceId,
            sourceName: "測試來源",
            bookUrl: url,
            tocUrl: "",
            coverUrl: "",
            intro: intro,
            lastChapter: lastChapter,
            wordCount: "",
            kind: "",
            runtimeVariables: runtimeVariables
        )
    }

    @Test("appending origins matches constructing the row from the full list")
    func appendMatchesFullConstruction() {
        let firstSource = UUID()
        let secondSource = UUID()
        let scenarios: [(name: String, origins: [BookOrigin])] = [
            (
                "三體",
                [
                    origin(firstSource, url: "https://a.test/1", intro: "<p>短簡介</p>", lastChapter: "第一章"),
                    origin(secondSource, url: "https://b.test/2", intro: "<p>比較長的簡介內容</p>", lastChapter: "第二章"),
                ]
            ),
            (
                "1.",
                [
                    origin(firstSource, url: "https://a.test/1", intro: "<p>第一個來源的簡介，內容較長。</p>"),
                    origin(secondSource, url: "https://b.test/2", intro: "<p>短</p>", lastChapter: "第十章 尾聲"),
                    origin(firstSource, url: "https://a.test/3", intro: "", lastChapter: "第一章"),
                ]
            ),
            (
                "",
                [
                    origin(firstSource, url: "https://a.test/1", intro: "<p>同長度簡介甲</p>"),
                    origin(secondSource, url: "https://b.test/2", intro: "<p>同長度簡介乙</p>"),
                    origin(firstSource, url: "https://a.test/3", intro: "<p>更長的簡介內容，用來更新主簡介。</p>", runtimeVariables: ["book.type": "1"]),
                    origin(secondSource, url: "https://b.test/4", intro: "<p>短</p>", runtimeVariables: ["book.type": "2"]),
                ]
            ),
        ]

        for scenario in scenarios {
            let prepared = SearchResultPresentationBuilder.prepareOrigins(
                scenario.origins,
                sourceStore: .shared
            )
            let incremental = SearchBook(
                name: scenario.name,
                author: "作者",
                preparedOrigins: []
            )
            for item in prepared {
                incremental.append(item)
            }
            let full = SearchBook(
                name: scenario.name,
                author: "作者",
                preparedOrigins: prepared
            )

            #expect(incremental.displayName == full.displayName)
            #expect(incremental.displayIntro == full.displayIntro)
            #expect(incremental.detailIntro == full.detailIntro)
            #expect(incremental.intro == full.intro)
            #expect(incremental.inferredContentKind() == full.inferredContentKind())
            for kind in [OnlineBookContentKind.text, .audio, .manga] {
                #expect(
                    incremental.preferredOrigin(for: kind)?.bookUrl
                        == full.preferredOrigin(for: kind)?.bookUrl
                )
            }
            let snapshot = incremental.publicationSnapshot()
            #expect(snapshot.displayName == full.displayName)
            #expect(snapshot.displayIntro == full.displayIntro)
            #expect(snapshot.detailIntro == full.detailIntro)
            #expect(snapshot.inferredContentKind() == full.inferredContentKind())
            for (index, item) in prepared.enumerated() {
                #expect(incremental.ownDetailIntro(at: index) == full.ownDetailIntro(at: index))
                #expect(incremental.contentKind(for: item.origin) == full.contentKind(for: item.origin))
            }
        }
    }

    @Test("origin membership is tracked as origins are appended")
    func originMembershipTracksAppends() {
        let source = UUID()
        let first = origin(source, url: "https://a.test/1")
        let second = origin(source, url: "https://a.test/2")
        let prepared = SearchResultPresentationBuilder.prepareOrigins(
            [first, second],
            sourceStore: .shared
        )
        let book = SearchBook(name: "三體", author: "作者", preparedOrigins: [prepared[0]])

        #expect(book.containsOrigin(sourceId: source, bookUrl: first.bookUrl))
        #expect(!book.containsOrigin(sourceId: source, bookUrl: second.bookUrl))

        book.append(prepared[1])

        #expect(book.containsOrigin(sourceId: source, bookUrl: second.bookUrl))
        #expect(!book.containsOrigin(sourceId: UUID(), bookUrl: second.bookUrl))
    }
}
