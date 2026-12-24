import Foundation

/// Runtime memory-budget accounting snapshot emitted by `BoundedAudioBufferCache`.
public struct AudioBufferCacheMetrics: Equatable, Sendable {
    public let maxBytes: Int
    public let currentBytes: Int
    public let peakBytes: Int
    public let cachedEntryCount: Int
    public let hitCount: Int
    public let missCount: Int
    public let evictionCount: Int
    public let oversizedBypassCount: Int

    public init(
        maxBytes: Int,
        currentBytes: Int,
        peakBytes: Int,
        cachedEntryCount: Int,
        hitCount: Int,
        missCount: Int,
        evictionCount: Int,
        oversizedBypassCount: Int
    ) {
        self.maxBytes = maxBytes
        self.currentBytes = currentBytes
        self.peakBytes = peakBytes
        self.cachedEntryCount = cachedEntryCount
        self.hitCount = hitCount
        self.missCount = missCount
        self.evictionCount = evictionCount
        self.oversizedBypassCount = oversizedBypassCount
    }
}

/// Deterministic LRU byte-budgeted cache for decoded mono Float32 analysis buffers in `SyncEngine`.
///
/// Guarantees `currentBytes <= maxBytes` and `peakBytes <= maxBytes` at all times:
/// - Evicts least-recently-used entries (excluding an optional `pinnedKey` currently in active
///   correlation) before inserting a new buffer.
/// - Refuses to retain any single buffer that exceeds `maxBytes` (or cannot fit alongside a
///   pinned active reference), allowing the caller to use the buffer immediately without
///   exceeding the configured cache memory budget.
public struct BoundedAudioBufferCache<Key: Hashable & Sendable>: Sendable {
    public let maxBytes: Int

    private var entries: [Key: [Float]] = [:]
    private var accessOrder: [Key] = []
    private var currentBytes: Int = 0
    private var peakBytes: Int = 0
    private var hitCount: Int = 0
    private var missCount: Int = 0
    private var evictionCount: Int = 0
    private var oversizedBypassCount: Int = 0

    public init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    /// Exact byte footprint of a Float32 PCM buffer (`samples.count * MemoryLayout<Float>.stride`).
    public static func byteSize(of samples: [Float]) -> Int {
        samples.count * MemoryLayout<Float>.stride
    }

    /// Current accounting snapshot.
    public var metrics: AudioBufferCacheMetrics {
        AudioBufferCacheMetrics(
            maxBytes: maxBytes,
            currentBytes: currentBytes,
            peakBytes: peakBytes,
            cachedEntryCount: entries.count,
            hitCount: hitCount,
            missCount: missCount,
            evictionCount: evictionCount,
            oversizedBypassCount: oversizedBypassCount
        )
    }

    /// Looks up a cached buffer and refreshes its recency position on hit.
    public mutating func get(_ key: Key) -> [Float]? {
        guard let samples = entries[key] else {
            missCount += 1
            return nil
        }
        hitCount += 1
        touch(key)
        return samples
    }

    /// Inserts `samples` under `key` while strictly enforcing `currentBytes <= maxBytes`.
    /// Returns `true` if retained in cache, or `false` if bypassed to uphold the byte budget.
    @discardableResult
    public mutating func insert(_ samples: [Float], for key: Key, pinnedKey: Key? = nil) -> Bool {
        let entryBytes = Self.byteSize(of: samples)
        if let existing = entries.removeValue(forKey: key) {
            currentBytes = max(0, currentBytes - Self.byteSize(of: existing))
            removeFromOrder(key)
        }

        guard maxBytes > 0, entryBytes <= maxBytes else {
            oversizedBypassCount += 1
            return false
        }

        // Check whether evicting all non-pinned entries can free enough headroom before mutating.
        let pinnedBytes: Int
        if let pinnedKey, pinnedKey != key, let pinned = entries[pinnedKey] {
            pinnedBytes = Self.byteSize(of: pinned)
        } else {
            pinnedBytes = 0
        }
        guard pinnedBytes + entryBytes <= maxBytes else {
            oversizedBypassCount += 1
            return false
        }

        while currentBytes + entryBytes > maxBytes {
            guard let evictIdx = accessOrder.firstIndex(where: { $0 != pinnedKey }) else {
                oversizedBypassCount += 1
                return false
            }
            let evictedKey = accessOrder.remove(at: evictIdx)
            if let evicted = entries.removeValue(forKey: evictedKey) {
                currentBytes = max(0, currentBytes - Self.byteSize(of: evicted))
                evictionCount += 1
            }
        }

        entries[key] = samples
        accessOrder.append(key)
        currentBytes += entryBytes
        if currentBytes > peakBytes {
            peakBytes = currentBytes
        }
        return true
    }

    /// Removes one cached key if present.
    public mutating func removeValue(for key: Key) {
        if let removed = entries.removeValue(forKey: key) {
            currentBytes = max(0, currentBytes - Self.byteSize(of: removed))
            removeFromOrder(key)
        }
    }

    /// Releases all retained buffers while preserving peak/hit/miss/eviction metrics for inspection.
    public mutating func removeAll(keepingCapacity: Bool = false) {
        entries.removeAll(keepingCapacity: keepingCapacity)
        accessOrder.removeAll(keepingCapacity: keepingCapacity)
        currentBytes = 0
    }

    private mutating func touch(_ key: Key) {
        removeFromOrder(key)
        accessOrder.append(key)
    }

    private mutating func removeFromOrder(_ key: Key) {
        if let idx = accessOrder.firstIndex(of: key) {
            accessOrder.remove(at: idx)
        }
    }
}
