import Foundation

/// Generic pieces of the CloudKit record sync: a per-id record, the shadow entry
/// that remembers what this device last saw, the last-write-wins merge, and the
/// UserDefaults store for shadows. The shadow keys keep their historical
/// `yd_firestore_shadow_` prefix so shadows written by earlier builds still load.
struct SyncRecord<Value> {
    var id: String
    var value: Value?
    var updatedAt: Date
    var deleted: Bool
}

struct SyncShadowEntry: Codable, Equatable {
    var updatedAt: Date
    var hash: String
    var deleted: Bool
}

enum SyncMerge {
    /// Last-write-wins merge that understands tombstones in both directions.
    /// Returns the resolved values plus an updated shadow (per-id timestamp/hash/deleted).
    static func merge<Value>(
        local: [Value],
        remote: [SyncRecord<Value>],
        shadow: [String: SyncShadowEntry],
        id: (Value) -> String,
        hash: (Value) -> String,
        fallbackUpdatedAt: (Value) -> Date
    ) -> (values: [Value], shadow: [String: SyncShadowEntry]) {
        var orderedIDs: [String] = []
        let totalCount = max(local.count, shadow.count)
        var valuesByID: [String: Value] = .init(minimumCapacity: totalCount)
        var newShadow: [String: SyncShadowEntry] = .init(minimumCapacity: max(totalCount, remote.count))

        // Carry forward tombstones we already know about (local deletions, possibly not pushed yet).
        for (sid, entry) in shadow where entry.deleted {
            newShadow[sid] = entry
        }

        // Seed with local values.
        for value in local {
            let valueID = id(value)
            orderedIDs.append(valueID)
            valuesByID[valueID] = value
            let updatedAt = shadow[valueID]?.updatedAt ?? fallbackUpdatedAt(value)
            newShadow[valueID] = SyncShadowEntry(updatedAt: updatedAt, hash: hash(value), deleted: false)
        }

        for record in remote {
            let localEntry = newShadow[record.id]

            if record.deleted {
                // Remote deletion wins unless we have a strictly newer local edit.
                if let localEntry, !localEntry.deleted, localEntry.updatedAt > record.updatedAt {
                    continue
                }
                valuesByID[record.id] = nil
                newShadow[record.id] = SyncShadowEntry(updatedAt: record.updatedAt, hash: "", deleted: true)
                continue
            }

            guard let value = record.value else { continue }

            if let localEntry {
                // We already have (or previously tombstoned) this id locally.
                if record.updatedAt >= localEntry.updatedAt {
                    if localEntry.deleted {
                        orderedIDs.append(record.id)
                    }
                    valuesByID[record.id] = value
                    newShadow[record.id] = SyncShadowEntry(updatedAt: record.updatedAt, hash: hash(value), deleted: false)
                }
            } else {
                // Brand new remote item.
                orderedIDs.append(record.id)
                valuesByID[record.id] = value
                newShadow[record.id] = SyncShadowEntry(updatedAt: record.updatedAt, hash: hash(value), deleted: false)
            }
        }

        let values = orderedIDs.compactMap { valuesByID[$0] }
        return (values, newShadow)
    }
}

enum SyncShadowStore {
    private static let prefix = "yd_firestore_shadow_"

    static func load(_ collection: String, defaults: UserDefaults = .standard) -> [String: SyncShadowEntry] {
        // Only a shadow this device never wrote is empty. One that cannot be read is
        // logged and treated as unknown, so the next merge re-asks the cloud for everything
        // instead of trusting a half-read store.
        guard let data = defaults.data(forKey: prefix + collection) else { return [:] }
        do {
            return try JSONDecoder().decode([String: SyncShadowEntry].self, from: data)
        } catch {
            AppLogger.sync("shadow store decode failed collection=\(collection) - treating as empty",
                           error: error, level: .warning)
            return [:]
        }
    }

    static func save(_ collection: String, _ entries: [String: SyncShadowEntry], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: prefix + collection)
    }

    static func clearAll(collections: [String]) {
        for collection in collections {
            UserDefaults.standard.removeObject(forKey: prefix + collection)
        }
    }
}
