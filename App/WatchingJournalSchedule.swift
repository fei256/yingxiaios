import Foundation
import Perception
import TVCore

struct JournalTrackedWork: Identifiable, Sendable {
    let id: String
    let entries: [PlaybackHistoryEntry]
    let saved: FavoriteVideo?
    let scope: String?
    var latest: PlaybackHistoryEntry? { entries.first }
    var title: String { latest?.context.displayTitle ?? saved?.videoName ?? "" }
    var origin: URL { latest?.context.origin ?? saved!.origin }
    var sourceKey: String { latest?.context.sourceKey ?? saved!.sourceKey }
    var sourceName: String { latest?.context.sourceName ?? saved?.sourceName ?? "" }
    var videoID: String { latest?.context.videoID ?? saved!.videoID }
    var poster: URL? { latest?.context.poster ?? saved?.poster }
    var posterHeaders: [String: String] { latest?.context.posterHeaders ?? saved?.posterHeaders ?? [:] }
    var year: String? { latest?.context.year ?? saved?.year }
    var matchKey: String {
        TMDBMatchStore.key(source: PosterPresentation.matchSourceIdentity(origin: origin, sourceKey: sourceKey), video: videoID)
    }
    var routeEntry: PlaybackHistoryEntry {
        if let latest { return latest }
        var context = PlaybackHistoryContext(origin: origin, sourceKey: sourceKey, sourceName: sourceName,
                                             videoID: videoID, videoName: title, poster: poster,
                                             episodeID: "", episodeName: "", episodeFlag: "")
        context.year = year
        context.posterHeaders = posterHeaders.isEmpty ? nil : posterHeaders
        context.historyScope = scope ?? ""
        return PlaybackHistoryEntry(context: context, position: 0, duration: 0, updatedAt: .distantPast)
    }
    static func catalogKey(origin: URL, source: String, video: String) -> String {
        EpisodeSkipSettings.scope(origin: PlaybackHistoryContext.sourceIdentity(origin), source: source, video: video)
    }
    static func history(_ entries: [PlaybackHistoryEntry]) -> [Self] {
        let sorted = entries.sorted { $0.updatedAt > $1.updatedAt }
        var groups: [String: [PlaybackHistoryEntry]] = [:]
        var order: [String] = []
        for entry in sorted {
            let key = catalogKey(origin: entry.context.origin, source: entry.context.sourceKey, video: entry.context.videoID)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(entry)
        }
        return order.map { Self(id: $0, entries: groups[$0] ?? [], saved: nil, scope: groups[$0]?.first?.context.libraryScope) }
    }
    static func favorite(_ saved: FavoriteVideo, indexed: [String: Self], scope: String?) -> Self {
        let key = catalogKey(origin: saved.origin, source: saved.sourceKey, video: saved.videoID)
        return Self(id: key, entries: indexed[key]?.entries ?? [], saved: saved, scope: scope)
    }
}

struct JournalSources: Equatable, Sendable {
    struct CatalogSource: Equatable, Sendable {
        let key: String
        let origin: URL
        let isBuiltIn: Bool
    }

    let scope: String?
    let catalog: [CatalogSource]
    let enabledOrigins: Set<URL>
}

struct JournalLibraryInput: Equatable, Sendable {
    let entries: [PlaybackHistoryEntry]
    let favorites: [FavoriteItem]
    let sources: JournalSources
    private struct Source: Hashable {
        let key: String
        let origin: URL
    }

    nonisolated func library() async throws -> JournalLibrary {
        try Task.checkCancellation()
        var result = JournalLibrary(sources: sources)
        guard !entries.isEmpty || !favorites.isEmpty else { return result }
        var available = Set<Source>()
        var builtIns = Set<Source>()
        for site in sources.catalog {
            try Task.checkCancellation()
            available.insert(Source(key: site.key, origin: PlaybackHistoryContext.sourceIdentity(site.origin)))
            if site.isBuiltIn { builtIns.insert(Source(key: site.key, origin: site.origin)) }
        }
        func sourceEnabled(_ key: String, origin: URL) -> Bool {
            LocalMediaLibrary.isLocalSource(key) || key == CloudFiles.sourceKey ||
                sources.enabledOrigins.contains(PlaybackHistoryContext.sourceIdentity(origin)) || builtIns.contains(Source(key: key, origin: origin))
        }
        let visible = try entries.filter { entry in
            try Task.checkCancellation()
            return entry.context.libraryScope == sources.scope && sourceEnabled(entry.context.sourceKey, origin: entry.context.origin)
        }
        result.works = JournalTrackedWork.history(visible)
        let indexed = Dictionary(uniqueKeysWithValues: result.works.map { ($0.id, $0) })
        var trackedIDs = Set(indexed.keys)
        result.tracked = result.works
        for saved in Favorites.titleVideos(in: favorites) {
            try Task.checkCancellation()
            let work = JournalTrackedWork.favorite(saved, indexed: indexed, scope: sources.scope)
            if work.latest == nil {
                let isLocal = LocalMediaLibrary.isLocalSource(saved.sourceKey)
                let identity = PlaybackHistoryContext.sourceIdentity(saved.origin)
                let hasSite = saved.sourceKey != CloudFiles.sourceKey && sourceEnabled(saved.sourceKey, origin: saved.origin) &&
                    available.contains(Source(key: saved.sourceKey, origin: identity))
                guard hasSite || (isLocal && saved.origin == LocalMediaLibrary.origin &&
                                  LocalMediaLibrary.shared.record(sourceKey: saved.sourceKey, id: saved.videoID) != nil) else { continue }
                result.later.append(work)
                if trackedIDs.insert(work.id).inserted { result.tracked.append(work) }
            }
            result.favorites.append(work)
        }
        var days = Set<String>()
        for entry in visible {
            try Task.checkCancellation()
            if entry.watchActivity == nil { result.hasLegacyProgress = true }
            for (day, seconds) in entry.watchActivity?.days ?? [:] where seconds.isFinite && seconds > 0 {
                days.insert(day)
                result.seconds += seconds
            }
        }
        result.days = days.count
        result.trackedIDs = result.tracked.map(\.id)
        return result
    }
}

struct JournalLibrary: Sendable {
    var sources: JournalSources?
    var hasLegacyProgress = false
    var works: [JournalTrackedWork] = []
    var favorites: [JournalTrackedWork] = []
    var later: [JournalTrackedWork] = []
    var tracked: [JournalTrackedWork] = []
    var trackedIDs: [String] = []
    var seconds: Double = 0
    var days = 0
}

struct JournalScheduledEpisode: Identifiable {
    let work: JournalTrackedWork
    let date: String
    let season: Int
    let number: Int
    var id: String { "\(work.id)|\(date)|\(season)|\(number)" }
    var title: String { "第 \(season) 季 · 第 \(number) 集" }
}

@MainActor @Perceptible final class WatchingJournalSchedule {
    private struct TitleSchedule: Sendable {
        let details: TMDBMatch.Details
        var airings: [String: [(season: Int, number: Int)]] = [:]

        init(_ details: TMDBMatch.Details) {
            self.details = details
            guard details.mediaType == .tv else { return }
            if let season = details.season, season.number > 0 {
                for episode in season.episodes where episode.number > 0 {
                    if let day = episode.airDate { airings[day, default: []].append((season.number, episode.number)) }
                }
            }
            if let next = details.nextEpisode, next.season > 0, next.number > 0 {
                airings[next.date, default: []].append((next.season, next.number))
            }
        }
    }

    private var titles: [String: TitleSchedule] = [:]
    private var matches: [String: TMDBMatch.Match] = [:]
    func details(for work: JournalTrackedWork) -> TMDBMatch.Details? { titles[work.id]?.details }
    private(set) var loading = false
    private(set) var failed = Set<String>()
    @PerceptionIgnored private var loadID = UUID()

    private struct Request: Sendable {
        let key: String
        let matchKey: String
        let type: TMDBMatch.MediaType
        let id: Int
        let season: Int?
    }
    private enum Response: Sendable {
        case unchanged
        case updated(Request, TitleSchedule)
        case failed(String)
    }

    private struct CachedSchedule: Sendable {
        var titles: [String: TitleSchedule] = [:]
        var matches: [String: TMDBMatch.Match] = [:]
        var requests: [Request] = []
    }

    private nonisolated static func cachedSchedule(_ works: [JournalTrackedWork]) async throws -> CachedSchedule {
        var cache = CachedSchedule()
        for work in works {
            try Task.checkCancellation()
            let key = work.matchKey
            let choice = await TMDBMatchStore.shared.choice(for: key)
            if case .none? = choice { continue }
            let answer = await TMDBMatchStore.shared.calendarMatch(for: key)
            try Task.checkCancellation()
            if let answer, answer.status == .matched, let cached = answer.details {
                cache.titles[work.id] = TitleSchedule(cached)
                cache.matches[work.id] = answer.match
            }
            if case .work(let type, let id, let season)? = choice {
                cache.requests.append(Request(key: work.id, matchKey: key, type: type, id: id, season: season))
            } else if let match = answer?.match, answer?.status == .matched {
                cache.requests.append(Request(key: work.id, matchKey: key, type: match.mediaType, id: match.id, season: match.season))
            }
        }
        return cache
    }

    func load(_ works: [JournalTrackedWork]) async {
        let active = UUID()
        loadID = active
        loading = !works.isEmpty
        failed.removeAll()
        defer { if loadID == active { loading = false } }
        guard let cache = try? await Self.cachedSchedule(works), !Task.isCancelled, loadID == active else { return }
        titles = cache.titles
        matches = cache.matches
        await withTaskGroup(of: Response.self) { group in
            var remaining = cache.requests.makeIterator()
            func enqueue(_ request: Request) {
                let cached = cache.titles[request.key]?.details
                group.addTask {
                    guard let value = try? await TMDBMatch.details(request.type, id: request.id, season: request.season)
                    else { return .failed(request.key) }
                    if value == cached { return .unchanged }
                    return .updated(request, TitleSchedule(value))
                }
            }
            for _ in 0..<4 { if let request = remaining.next() { enqueue(request) } }
            for await response in group {
                guard !Task.isCancelled, loadID == active else { group.cancelAll(); return }
                switch response {
                case .unchanged: break
                case .updated(let request, let title):
                    titles[request.key] = title
                    _ = await TMDBMatchStore.shared.update(title.details, for: request.matchKey)
                case .failed(let key): failed.insert(key)
                }
                if let request = remaining.next() { enqueue(request) }
            }
        }
    }

    func episodes(_ works: [JournalTrackedWork], on days: Set<String>) -> [JournalScheduledEpisode] {
        var seen = Set<String>()
        var result: [JournalScheduledEpisode] = []
        for work in works {
            guard let title = titles[work.id] else { continue }
            for day in days {
                for episode in title.airings[day] ?? [] {
                    guard seen.insert("\(title.details.id)|\(day)|\(episode.season)|\(episode.number)").inserted else { continue }
                    result.append(JournalScheduledEpisode(work: work, date: day, season: episode.season, number: episode.number))
                }
            }
        }
        return result.sorted {
            if $0.date != $1.date { return $0.date < $1.date }
            if $0.work.title != $1.work.title { return $0.work.title.localizedStandardCompare($1.work.title) == .orderedAscending }
            return $0.number < $1.number
        }
    }

    func progress(_ work: JournalTrackedWork) -> (label: String, fraction: Double) {
        guard let entry = work.latest else { return ("尚未开始观看", 0) }
        if entry.context.readingProgress != nil { return (HistoryFormat.status(entry), entry.progress) }
        let parsed = LocalDetailEpisodeNumbers.numbers(entry.context.episodeName)
        if let detail = details(for: work), detail.mediaType == .tv, let episode = parsed.episode {
            let season = parsed.season ?? matches[work.id]?.season ?? detail.season?.number ?? 1
            let count = detail.seasons.first { $0.number == season }?.episodeCount ?? detail.season?.episodes.count ?? 0
            if matches[work.id]?.numbering != .absolute, count > 0, episode > 0, episode <= count {
                return ("第 \(season) 季 · 第 \(episode)/\(count) 集", (Double(episode - 1) + entry.progress) / Double(count))
            }
        }
        let episode = EpisodeLabels.historyLabel(entry.context.episodeName, showsDetails: false)
        return ([episode, HistoryFormat.status(entry)].filter { !$0.isEmpty }.joined(separator: " · "), entry.progress)
    }
}
