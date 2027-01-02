import Foundation

/// Unified library 5c-4: what Explore's 「相關」 row shows (design §13.3: 同作者、同系列, and
/// the same work from another source once the work index exists; open decision 5).
///
/// Seeded by the copy opened most recently — 繼續閱讀's first card — so the row is about one
/// book (maintainer, 2026-10-11: one seed, not every 繼續閱讀 copy). It never repeats a copy
/// 繼續閱讀 shows. In order of evidence:
/// 1. the seed's own work in another place (a WebDAV file of the book being read, another
///    copy of it), each member that is not the seed's own source item;
/// 2. other works of the seed's series;
/// 3. other works by the seed's authors.
/// Steps 2 and 3 show one card per work, a shelf copy before an indexed file.
///
/// Pure, and run off the main actor: at Phase 2's size the index holds 20,000 files.
enum RelatedWorks {
    /// - Parameters:
    ///   - seed: the copy opened most recently (`SourceItemKey.copy`).
    ///   - continueReading: every copy 繼續閱讀 shows, the seed among them; none is picked.
    ///   - shown: the nodes a card may stand for: shelf copies, and files a connection indexed.
    ///     A reading record off the shelf is in the index and is left out here.
    static func pick(in index: WorkIndex, seed: SourceItemKey, continueReading: Set<SourceItemKey>,
                     shown: Set<SourceItemKey>, limit: Int) -> [SourceItemKey] {
        guard limit > 0 else { return [] }
        let excluded = continueReading.union([seed])

        let seedPosition = entryPosition(of: seed, in: index.entries)
        let seedEntry = seedPosition.map { index.entries[$0] }
        // The file the seed was downloaded from is the book being read, not a related one.
        let seedSource = seedEntry?.record.key

        // Only the seed's own series and authors matter; indexing every series and author in a
        // 20,000-file index made this scan the cost of the row.
        let seedSeries = seedEntry?.seriesKey
        let seedAuthors = Set(seedEntry?.authorKeys ?? [])
        var bySeries: [Int] = []
        var byAuthor: [String: [Int]] = [:]
        var candidateKeys: Set<SourceItemKey> = []
        if seedEntry != nil {
            for (position, entry) in index.entries.enumerated() where shown.contains(entry.nodeKey) {
                if let seedSeries, entry.seriesKey == seedSeries {
                    bySeries.append(position)
                    candidateKeys.insert(entry.nodeKey)
                }
                if !seedAuthors.isEmpty {
                    var matched: [String] = []
                    for author in entry.authorKeys where seedAuthors.contains(author) {
                        if !matched.contains(author) { matched.append(author) }
                    }
                    guard !matched.isEmpty else { continue }
                    candidateKeys.insert(entry.nodeKey)
                    for author in matched { byAuthor[author, default: []].append(position) }
                }
            }
        }

        // Scan the works once for the seed, the excluded works and the works of the few
        // candidate entries, instead of indexing every work member in the whole library.
        var seedWork: Int?
        var excludedWorks: Set<Int> = []
        var workOfCandidate: [SourceItemKey: Int] = [:]
        for (position, work) in index.works.enumerated() {
            for member in work.members {
                if member == seed, seedWork == nil { seedWork = position }
                if excluded.contains(member) { excludedWorks.insert(position) }
                if candidateKeys.contains(member) { workOfCandidate[member] = position }
            }
        }

        var picked: [SourceItemKey] = []
        var pickedNodes: Set<SourceItemKey> = []
        var pickedWorks: Set<Int> = []
        func add(_ node: SourceItemKey) -> Bool {
            guard pickedNodes.insert(node).inserted else { return picked.count < limit }
            picked.append(node)
            return picked.count < limit
        }

        // 1. The seed's work, from elsewhere.
        if let seedWork {
            for member in index.works[seedWork].members.sorted(by: { $0.sortKey < $1.sortKey })
            where !excluded.contains(member) && shown.contains(member) {
                guard let at = entryPosition(of: member, in: index.entries),
                      index.entries[at].record.key != seedSource else { continue }
                if !add(member) { return picked }
            }
        }

        // 2 and 3. Other works: one card each.
        func addWorks(of candidates: [Int]) -> Bool {
            var choice: [Int: Int] = [:]
            var order: [Int] = []
            for position in candidates {
                let entry = index.entries[position]
                guard let work = workOfCandidate[entry.nodeKey],
                      !excludedWorks.contains(work), !pickedWorks.contains(work) else { continue }
                if let current = choice[work] {
                    // A shelf copy stands for its work before an indexed file does.
                    if index.entries[current].record.copyID == nil, entry.record.copyID != nil { choice[work] = position }
                } else {
                    choice[work] = position
                    order.append(work)
                }
            }
            for work in order {
                pickedWorks.insert(work)
                if let position = choice[work], !add(index.entries[position].nodeKey) { return false }
            }
            return true
        }
        guard let seedEntry else { return picked }
        if let seedSeries, seedEntry.seriesKey == seedSeries, !bySeries.isEmpty {
            if !addWorks(of: bySeries.sorted { index.entries[$0].titleKey < index.entries[$1].titleKey }) { return picked }
        }
        for author in seedEntry.authorKeys {
            guard let candidates = byAuthor[author] else { continue }
            if !addWorks(of: candidates.sorted { index.entries[$0].titleKey < index.entries[$1].titleKey }) { return picked }
        }
        return picked
    }

    /// The position of `key` in `entries`, which `WorkIndex` keeps sorted by node key.
    private static func entryPosition(of key: SourceItemKey, in entries: [WorkIndexEntry]) -> Int? {
        let target = key.sortKey
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].nodeKey.sortKey < target {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low < entries.count, entries[low].nodeKey == key else { return nil }
        return low
    }
}
