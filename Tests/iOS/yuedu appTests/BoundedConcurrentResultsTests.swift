import Foundation
import Testing
@testable import yuedu_app

@Suite("Bounded concurrent results", .serialized)
struct BoundedConcurrentResultsTests {
    private struct Snapshot: Sendable {
        let active: Int
        let maxActive: Int
        let started: [Int]
    }

    private actor Probe {
        let limit: Int
        private var active = 0
        private var maxActive = 0
        private var started: [Int] = []
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var targetWaiter: CheckedContinuation<Void, Never>?

        init(limit: Int) {
            self.limit = limit
        }

        func operation(_ key: Int) async -> Int {
            active += 1
            maxActive = max(maxActive, active)
            started.append(key)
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
            return key * 2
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

        func snapshot() -> Snapshot {
            Snapshot(active: active, maxActive: maxActive, started: started)
        }
    }

    @Test("never exceeds the concurrency cap and returns every result", .timeLimit(.minutes(1)))
    func boundedConcurrencyReturnsEveryResult() async {
        let keys = Array(0..<12)
        let probe = Probe(limit: 4)
        let run = Task {
            await BoundedConcurrentResults.run(keys: keys, maxConcurrent: 4) { key in
                await probe.operation(key)
            }
        }

        await probe.waitForActive(4)
        let waiting = await probe.snapshot()
        #expect(waiting.active == 4)
        #expect(waiting.maxActive <= 4)

        await probe.release()
        let results = await run.value
        #expect(results.count == keys.count)
        #expect(keys.allSatisfy { results[$0] == $0 * 2 })

        let finished = await probe.snapshot()
        #expect(finished.maxActive == 4)
        #expect(Set(finished.started) == Set(keys))
    }

    @Test("cancellation stops adding keys and returns completed work", .timeLimit(.minutes(1)))
    func cancellationStopsNewWork() async {
        let keys = Array(0..<12)
        let probe = Probe(limit: 4)
        let run = Task {
            await BoundedConcurrentResults.run(keys: keys, maxConcurrent: 4) { key in
                await probe.operation(key)
            }
        }

        await probe.waitForActive(4)
        run.cancel()
        await probe.release()
        let results = await run.value

        #expect(!results.isEmpty)
        #expect(results.count <= 4)
        #expect(results.count < keys.count)
        let finished = await probe.snapshot()
        #expect(finished.started.count <= 4)
        #expect(finished.started.count == results.count)
    }
}
