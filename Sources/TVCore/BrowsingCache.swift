import Foundation

/// Disk snapshots of browse pages. Video bytes and playback resolution have their own lifetimes.
public final class BrowsingCache: Sendable {
    public static let home = BrowsingCache("home", defaultHours: 168)
    public static let sources = BrowsingCache("sources", defaultHours: 12)
    static let legacyFeaturedKey = "local.discover.featured.v1"
    public let preferenceKey: String
    public let defaultHours: Int
    private let storage: MediaCache
    public var revision: UInt64 { storage.revision }
    public var hours: Int { UserDefaults.standard.object(forKey: preferenceKey) as? Int ?? defaultHours }

    public struct Snapshot<Value: Codable & Sendable>: Codable, Sendable {
        public let value: Value
        public let date: Date
    }

    init(_ name: String, defaultHours: Int, root: URL = URL.cachesDirectory.appending(path: "YingxiaBrowse-v1")) {
        preferenceKey = "local.browseCache." + name + ".hours"
        self.defaultHours = defaultHours
        storage = MediaCache(root: root.appending(path: name), budget: 16 * 1024 * 1024)
    }

    public func ticket() -> MediaCache.Ticket { storage.ticket() }
    public func clear() {
        if self === Self.home { UserDefaults.standard.removeObject(forKey: Self.legacyFeaturedKey) }
        storage.clear()
    }

    public func read<Value: Codable & Sendable>(_ type: Value.Type, key: String) -> Snapshot<Value>? {
        let lifetime = TimeInterval(hours) * 3600
        guard lifetime > 0, let data = storage.data(for: key, kind: .catalog),
              let snapshot = try? JSONDecoder().decode(Snapshot<Value>.self, from: data),
              (0..<lifetime).contains(Date().timeIntervalSince(snapshot.date)) else { return nil }
        return snapshot
    }

    public func save<Value: Codable & Sendable>(_ value: Value, key: String, ticket: MediaCache.Ticket, date: Date = Date()) {
        guard hours > 0, !Task.isCancelled,
              let data = try? JSONEncoder().encode(Snapshot(value: value, date: date)) else { return }
        storage.store(data, for: key, kind: .catalog, ttl: TimeInterval(hours) * 3600, ticket: ticket, now: date, keepNewerRequest: true)
    }
}
