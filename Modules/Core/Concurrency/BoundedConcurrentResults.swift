import Foundation

/// Runs `operation` for every key with at most `maxConcurrent` calls in flight.
///
/// Image-heavy chapters load many illustrations through the same loader. Sequential
/// awaiting spends network and archive latency one image at a time; starting every
/// image at once risks decoded-image memory spikes (a print scan can be ~24 MB).
/// Keys are caller-deduplicated; the returned dictionary holds every completed key.
///
/// Child tasks are structured, so they inherit task-local tracing such as
/// `ReaderDocumentTrace.renderLeaves` and propagate cancellation. On cancellation no
/// new keys start and the in-flight calls are cancelled; work already finished is
/// returned as a partial result.
enum BoundedConcurrentResults {
    static func run<Key: Hashable & Sendable, Value: Sendable>(
        keys: [Key],
        maxConcurrent: Int,
        operation: @escaping @Sendable (Key) async -> Value
    ) async -> [Key: Value] {
        guard !keys.isEmpty, maxConcurrent > 0, !Task.isCancelled else { return [:] }

        var results: [Key: Value] = [:]
        await withTaskGroup(of: (Key, Value).self) { group in
            var nextIndex = 0
            let initialCount = min(maxConcurrent, keys.count)
            while nextIndex < initialCount {
                let key = keys[nextIndex]
                nextIndex += 1
                group.addTask { (key, await operation(key)) }
            }
            while let (key, value) = await group.next() {
                results[key] = value
                if Task.isCancelled {
                    group.cancelAll()
                } else if nextIndex < keys.count {
                    let nextKey = keys[nextIndex]
                    nextIndex += 1
                    group.addTask { (nextKey, await operation(nextKey)) }
                }
            }
        }
        return results
    }
}
