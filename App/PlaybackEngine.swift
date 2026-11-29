#if os(iOS)
import Foundation
import Perception
import UIKit
import AVKit
import TVCore
import YingxiaAether

struct PlaybackFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct AudioServicesResumeContext: Sendable {
    let mediaID: String
    let position: Double
    let duration: Double
    let selections: PlaybackSelections
}

struct PlaybackTrack: Identifiable, Equatable {
    enum Kind: String { case video, audio, subtitle }
    let id: String
    let kind: Kind
    let title: String
    var codec: String?
    var language: String?
    var selected: Bool
    var width: Int? = nil
    var height: Int? = nil
}
struct PlaybackSubtitleBitmap: Identifiable, Equatable {
    let id: Int
    let image: UIImage
    let origin: CGPoint
    let canvasSize: CGSize

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.image === rhs.image && lhs.origin == rhs.origin && lhs.canvasSize == rhs.canvasSize
    }
}


/// Cached parts keep stable identities between clock ticks, including overlapping ASS cues.
@MainActor private final class ExternalSubtitleDocument {
    let document: SubtitleDocument
    var timing: SubtitleTiming
    private var index: ExternalSubtitleIndex?
    private var preparation: Task<Void, Never>?
    init(_ document: SubtitleDocument, timing: SubtitleTiming) {
        self.document = document; self.timing = timing
    }
    deinit { preparation?.cancel() }
    func parts(at time: Double, styledOnly: Bool = false) -> [SubtitlePart] {
        if styledOnly && !document.format.isStyled { return [] }
        if let index { return styledOnly && !index.styled ? [] : index.parts(at: time) }
        if preparation == nil {
            preparation = Task.detached(priority: .utility) { [weak self, document] in
                guard let index = ExternalSubtitleIndex(document), !Task.isCancelled else { return }
                await self?.install(index)
            }
        }
        return []
    }
    private func install(_ value: ExternalSubtitleIndex) { index = value; preparation = nil }
}

// The worker constructs the cue objects privately, then transfers them to the main actor.
private final class ExternalSubtitleIndex: @unchecked Sendable {
    private let cues: [SubtitlePart]
    private let reach: [Double]
    let styled: Bool
    init?(_ document: SubtitleDocument) {
        var parts: [SubtitlePart] = []
        if document.format.isStyled, let text = document.sourceText {
            let parser = AssParse(), scanner = Scanner(string: text)
            _ = scanner.scanCharacters(from: .controlCharacters)
            if parser.canParse(scanner: scanner) {
                while !scanner.isAtEnd {
                    guard !Task.isCancelled else { return nil }
                    if let part = parser.parsePart(scanner: scanner) { parts.append(part) }
                }
            }
        }
        styled = !parts.isEmpty
        guard !Task.isCancelled else { return nil }
        if parts.isEmpty {
            parts = document.cues.map { SubtitlePart(Double($0.start) / 1_000_000, Double($0.end) / 1_000_000, $0.text) }
        }
        cues = parts.sorted { $0.start < $1.start }
        var latest = -Double.infinity
        reach = cues.map { latest = max(latest, $0.end); return latest }
    }
    func parts(at time: Double) -> [SubtitlePart] {
        var low = 0, high = cues.count
        while low < high {
            let middle = (low + high) / 2
            if cues[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        var index = low - 1, result: [SubtitlePart] = []
        while index >= 0, reach[index] > time {
            if cues[index].end > time { result.append(cues[index]) }
            index -= 1
        }
        return result.reversed()
    }
}

private struct EmbeddedASS {
    private var header: String?
    private var parser = AssParse()
    private var active: [Int: (AetherPlayback.ASSEvent, SubtitlePart)] = [:]

    mutating func render(_ caption: AetherPlayback.Captions) -> [SubtitlePart] {
        if caption.header != header {
            header = caption.header
            active.removeAll()
            parser = AssParse()
            if let header { _ = parser.canParse(scanner: Scanner(string: header)) }
        }
        var next: [Int: (AetherPlayback.ASSEvent, SubtitlePart)] = [:]
        let parts = caption.events.map { event -> SubtitlePart in
            let part: SubtitlePart
            if let match = active[event.id], match.0 == event { part = match.1 }
            else { part = parser.embedded(event.raw, start: event.start, end: event.end) ?? SubtitlePart(event.start, event.end, event.raw) }
            next[event.id] = (event, part)
            return part
        }
        active = next
        return parts
    }
}

struct PlaybackChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    let start: Double
    var end: Double? = nil
}

/// Owns the Aether session, track selections and one serialized seek at a time.
@MainActor @Perceptible final class PlaybackEngine: NSObject {
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var bufferedPosition = 0.0
    private(set) var presentationSize = CGSize.zero
    private(set) var mediaID: String?
    private(set) var isReady = false
    private(set) var paused = true
    private(set) var buffering = false
    private(set) var hasPicture = false
    @PerceptionIgnored private(set) var hasPresentedPicture = false
    private(set) var tracks: [PlaybackTrack] = []
    private(set) var chapters: [PlaybackChapter] = []
    private(set) var subtitleLines: [String] = []
    private(set) var subtitleImages: [UIImage] = []
    private(set) var subtitleBitmaps: [PlaybackSubtitleBitmap] = []
    private(set) var subtitleStyledParts: [SubtitlePart] = []
    private(set) var secondarySubtitleLines: [String] = []
    private(set) var secondarySubtitleImages: [UIImage] = []
    private(set) var secondarySubtitleBitmaps: [PlaybackSubtitleBitmap] = []
    private(set) var secondarySubtitleStyledParts: [SubtitlePart] = []
    private(set) var bytesRead: Int64 = 0
    private(set) var bitrate: Double = 0
    private(set) var frameRate: Double = 0
    private(set) var currentDecoder = "准备中"
    private(set) var canSelectSoftware = false
    private(set) var prefersSoftware = UserDefaults.standard.bool(forKey: "local.aether.software")
    var suggestsCodecAdapter: Bool { aether?.suggestsCodecAdapter == true }
    func setSoftware(_ enabled: Bool) {
        guard canSelectSoftware, prefersSoftware != enabled else { return }
        prefersSoftware = enabled
        UserDefaults.standard.set(enabled, forKey: "local.aether.software")
        onReopenRequested?()
    }
    private(set) var videoSelection: String?
    private(set) var audioSelection: String?
    private(set) var subtitleSelection: String?
    private(set) var secondarySubtitleSelection: String? = "no"
    @PerceptionIgnored private var primaryASS = EmbeddedASS()
    @PerceptionIgnored private var secondaryASS = EmbeddedASS()
    private(set) var subtitleDelay = 0.0
    private(set) var subtitleSourceTime = 0.0
    private(set) var secondarySubtitleSourceTime = 0.0
    private(set) var playbackInfo = PlaybackInfo()
    private(set) var videoBitDepth: Int?
    private(set) var audioDelay = 0.0
    private(set) var muted = false
    private(set) var volume: Float = 1
    var speed: Float = 1 {
        didSet {
            guard speed != oldValue else { return }
            if let aether, wantsPlaying, isReady, !seeking { aether.play(rate: speed) }
        }
    }
    @PerceptionIgnored private var aether: AetherPlayback?
    var onReplayRequested: (() -> Void)?
    private var backendView: UIView? { aether?.view }
    @PerceptionIgnored private var appliedAetherSubtitles: (String?, String?)?
    @PerceptionIgnored private var aetherReadyDelivered = false
    var onUserSeek: ((Double) -> Void)?
    var onReady: (() -> Void)?
    var onTick: (() -> Void)?
    var onFinish: ((Error?) -> Void)?
    var onAudioServicesResume: ((AudioServicesResumeContext) -> Bool)?
    @PerceptionIgnored private var audioServicesGate = PlaybackUserResumeGate<AudioServicesResumeContext>()
    var requiresAudioServicesResume: Bool { audioServicesGate.context != nil }
    var audioServicesAvailable: Bool { audioServicesGate.available }
    var onReopenRequested: (() -> Void)?
    private(set) var renderingRevision = UUID()
    var renderView: UIView? { externalHost == nil ? backendView : nil }
    @PerceptionIgnored private var pipSubtitleRenderer: PictureInPictureSubtitleRenderer?
    var needsSoftwarePiPOverlay: Bool { aether?.needsSoftwarePiPOverlay == true }
    var pipController: AVPictureInPictureController? { aether?.pipController }
    var pictureInPictureActive: Bool { pipController?.isPictureInPictureActive == true }
    var inputRevision: UUID { openID }
    var seeking: Bool { currentSeek != nil || pendingSeek != nil }
    var timelineRevision: Int { renderingTimeline }
    /// The first actual picture can arrive after a paused seek's completion.
    /// Publish only stopped-picture changes so an idle overlay can settle once.
    private(set) var stoppedPictureRevision = 0

    var selections: PlaybackSelections {
        PlaybackSelections(video: videoSelection, audio: audioSelection, subtitle: subtitleSelection,
                           secondarySubtitle: secondarySubtitleSelection)
    }
    var startupMediaTime: Double? { hasPicture ? position : nil }
    private(set) var liveSeekRange: ClosedRange<Double>?
    private var seekRange: ClosedRange<Double>? {
        guard isReady else { return nil }
        if let liveSeekRange { return liveSeekRange }
        guard duration > 0, aether?.seekable == true else { return nil }
        return 0...max(0, duration - 0.05)
    }
    var seekable: Bool { seekRange != nil }
    var displayPosition: Double { position }
    var maximumRate: Float { aether?.maximumRate ?? (videoSelection == "no" ? 3 : 2) }
    @PerceptionIgnored private var openID = UUID()
    @PerceptionIgnored private var suppliedChapters: [PlaybackChapter] = []
    @PerceptionIgnored private weak var observedPiP: AVPictureInPictureController?
    @PerceptionIgnored private var clock: Task<Void, Never>?
    @PerceptionIgnored private var thumbnailReader: PlaybackThumbnailReader?
    @PerceptionIgnored private weak var externalHost: UIView?
    @PerceptionIgnored private var audioOff = false
    @PerceptionIgnored private var subtitlePolicy = SubtitleTrackSelection()
    @PerceptionIgnored private var externalSubtitleDocuments: [String: ExternalSubtitleDocument] = [:]
    @PerceptionIgnored private var externalSubtitleOrder: [String] = []
    @PerceptionIgnored private var wantsPlaying = false
    @PerceptionIgnored private var nextPlaybackInfoSample = 0.0
    @PerceptionIgnored private var lastStoppedPicture: Double?
    @PerceptionIgnored private var seekSequence = 0
    // A suspended overlay must wake for a paused seek even when the sampled
    // position is unchanged. This changes only at explicit transport boundaries.
    private var renderingTimeline = 0
    private struct SeekRequest {
        let sequence: Int
        let time: Double
        let completion: (Bool) -> Void
    }
    @PerceptionIgnored private var currentSeek: SeekRequest?
    @PerceptionIgnored private var pendingSeek: SeekRequest?


    func open(url: URL, headers: [String: String], mediaID: String, format: String?, isLive: Bool,
              cacheIOURL: URL?, audioOnly: Bool, startPosition: Double?, selections: PlaybackSelections?) {
        shutdown()
        self.mediaID = mediaID
        videoSelection = audioOnly ? "no" : "auto"
        audioSelection = selections?.audio
        audioOff = audioSelection == "no"
        subtitlePolicy.selectPrimary(selections?.subtitle)
        subtitlePolicy.selectSecondary(selections?.secondarySubtitle ?? "no")
        subtitleSelection = subtitlePolicy.primary
        secondarySubtitleSelection = subtitlePolicy.secondary
        guard audioServicesGate.available else {
            audioServicesGate.suspend(context: AudioServicesResumeContext(mediaID: mediaID, position: startPosition ?? 0,
                duration: 0, selections: self.selections), available: false)
            onFinish?(PlaybackAudioFailure.unavailable())
            return
        }
        let address = cacheIOURL ?? url
        let requestHeaders = cacheIOURL == nil ? headers : [:]
        thumbnailReader = PlaybackThumbnailReader(url: address, headers: requestHeaders)
        let mime = format?.lowercased().components(separatedBy: ";").first
        let hls = ["hls", "m3u8", "application/vnd.apple.mpegurl", "application/x-mpegurl"].contains(mime ?? "")
            || url.pathExtension.lowercased() == "m3u8" || address.pathExtension.lowercased() == "m3u8"
        openAether(url: address, headers: requestHeaders, live: isLive, hls: hls, audioOnly: audioOnly, startPosition: startPosition)
    }

    private func openAether(url: URL, headers: [String: String], live: Bool, hls: Bool, audioOnly: Bool, startPosition: Double?) {
        let opening = openID
        wantsPlaying = true; paused = false; buffering = true
        currentDecoder = "AetherEngine"
        clock = Task { [weak self] in
            guard let self, self.openID == opening, !Task.isCancelled else { return }
            do {
                let player = try AetherPlayback.make()
                self.aether = player
                self.renderingRevision = UUID()
                if let host = self.externalHost {
                    player.view.frame = host.bounds
                    player.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    host.addSubview(player.view)
                }
                player.onSetPlaying = { [weak self] play in
                    if play { self?.play() } else { self?.pause() }
                }
                player.onSkip = { [weak self] offset, done in
                    guard let self else { done(false); return }
                    self.seekFromUser(to: self.position + offset, completion: done)
                }
                let route = PlaybackInputRoute.resolve(url: url, format: nil, separateAudio: false)
                let liveDASH = live && route == .dash && url.host == "127.0.0.1" && url.path.hasPrefix("/dash-cache/")
                let broadcast = liveDASH || route == .networkStream
                    ? try BroadcastInput(url: url, headers: headers, dash: liveDASH) : nil
                try await player.load(url: url, headers: headers, live: live, hls: hls, audioOnly: audioOnly, startPosition: startPosition, audio: self.audioSelection.flatMap(Int32.init), software: self.prefersSoftware && !hls && !audioOnly, input: broadcast)
                guard self.openID == opening, !Task.isCancelled else { return }
                player.setVolume(self.muted || self.audioOff ? 0 : self.volume)
                player.setAudioDelay(self.audioDelay)
                if self.wantsPlaying { player.play(rate: min(self.speed, player.maximumRate)) } else { player.pause() }
                while self.openID == opening && !Task.isCancelled {
                    if let failure = player.failure { self.onFinish?(PlaybackFailure(message: failure)); return }
                    await player.sampleFirstOutput()
                    guard self.openID == opening, !Task.isCancelled else { return }
                    self.sampleAether(player)
                    guard self.openID == opening else { return }
                    if player.ended {
                        self.position = self.duration; self.wantsPlaying = false; self.paused = true; self.buffering = false
                        self.onFinish?(nil)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                if self.openID == opening, !Task.isCancelled { self.onFinish?(error) }
            }
        }
    }

    private func sampleAether(_ player: AetherPlayback) {
        if !seeking { position = Self.finite(player.time) }
        bytesRead = player.sourceBytesRead
        duration = Self.finite(player.duration)
        liveSeekRange = player.liveSeekRange.flatMap { $0.lowerBound.isFinite && $0.upperBound.isFinite && $0.upperBound > $0.lowerBound ? $0 : nil }
        bufferedPosition = max(position, Self.finite(player.buffered))
        presentationSize = player.size
        if isReady && !player.ready { appliedAetherSubtitles = nil }
        isReady = player.ready
        if pictureInPictureActive, !seeking, let playing = player.systemPlaying {
            wantsPlaying = playing; paused = !playing
        }
        buffering = wantsPlaying && player.buffering
        hasPicture = player.hasPicture
        if hasPicture { hasPresentedPicture = true }
        sampleStoppedPicture(position)
        player.updatePiPController()
        if observedPiP !== pipController { observedPiP = pipController; renderingRevision = UUID() }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextPlaybackInfoSample || (isReady && !aetherReadyDelivered) {
            nextPlaybackInfoSample = now + 1
            currentDecoder = "AetherEngine · " + player.decoder
            canSelectSoftware = player.permitsSoftwareSelection
            frameRate = Self.finite(player.frameRate ?? 0)
            var info = PlaybackInfo()
            info.width = Int(presentationSize.width); info.height = Int(presentationSize.height)
            info.frameRate = player.frameRate
            info.videoCodecName = player.videoCodec
            info.hardwareDecoding = player.hardwareDecoding
            info.bitrate = player.videoBitrate
            bitrate = player.videoBitrate ?? 0
            if playbackInfo != info { playbackInfo = info }
            refreshAetherTracks(player)
        }
        if !seeking { sampleAetherSubtitles(player) }
        if isReady, !aetherReadyDelivered { aetherReadyDelivered = true; onReady?() }
        if aether === player { onTick?() }
    }

    private func aetherSubtitlePair(_ player: AetherPlayback) -> (primary: String?, secondary: String?) {
        let subs = player.subtitleTracks
        let ids = subs.map { String($0.id) }
        return subtitlePolicy.resolved(available: ids + externalSubtitleOrder,
            preferred: subs.first(where: \.preferred).map { String($0.id) }, automaticAvailable: ids)
    }

    private func refreshAetherTracks(_ player: AetherPlayback) {
        let pair = aetherSubtitlePair(player)
        var available: [PlaybackTrack] = []
        if presentationSize.width > 0 || videoSelection == "no" {
            available.append(PlaybackTrack(id: "auto", kind: .video, title: player.videoCodec ?? "视频",
                codec: player.videoCodec, selected: videoSelection != "no", width: Int(presentationSize.width), height: Int(presentationSize.height)))
        }
        available += player.audioTracks.map { track in
            PlaybackTrack(id: String(track.id), kind: .audio, title: track.name, codec: track.codec,
                            language: track.language, selected: !audioOff && track.id == player.activeAudio)
        }
        available += player.subtitleTracks.map { track in
            PlaybackTrack(id: String(track.id), kind: .subtitle, title: track.name, codec: track.codec,
                            language: track.language, selected: String(track.id) == pair.primary)
        }
        available += externalSubtitleOrder.compactMap { id in
            guard let doc = externalSubtitleDocuments[id]?.document else { return nil }
            return PlaybackTrack(id: id, kind: .subtitle, title: doc.name, codec: doc.format.rawValue,
                                   language: doc.language, selected: id == pair.primary)
        }
        if tracks != available { tracks = available }
        let chapterList = suppliedChapters.isEmpty ? player.chapters.map { PlaybackChapter(id: $0.id, title: $0.title, start: $0.start, end: $0.end) } : suppliedChapters
        if chapters != chapterList { chapters = chapterList }
        guard player.ready else { return }
        if appliedAetherSubtitles == nil || appliedAetherSubtitles?.0 != pair.primary {
            player.selectSubtitle(pair.primary.flatMap(Int.init), secondary: false)
        }
        if appliedAetherSubtitles == nil || appliedAetherSubtitles?.1 != pair.secondary {
            player.selectSubtitle(pair.secondary.flatMap(Int.init), secondary: true)
        }
        appliedAetherSubtitles = pair
    }

    private func sampleAetherSubtitles(_ player: AetherPlayback) {
        func bitmaps(_ values: [AetherPlayback.Bitmap], previous: [PlaybackSubtitleBitmap]) -> [PlaybackSubtitleBitmap] {
            values.map { value in
                if let match = previous.first(where: { $0.id == value.id && $0.image.cgImage === value.image
                    && $0.origin == value.origin && $0.canvasSize == value.canvas }) { return match }
                return PlaybackSubtitleBitmap(id: value.id, image: UIImage(cgImage: value.image), origin: value.origin, canvasSize: value.canvas)
            }
        }
        let primary = player.subtitles(secondary: false, delay: subtitleDelay)
        subtitleSourceTime = player.sourceTime - subtitleDelay
        let primaryParts = primaryASS.render(primary)
        if primaryParts.map(ObjectIdentifier.init) != subtitleStyledParts.map(ObjectIdentifier.init) {
            withMutation(keyPath: \.subtitleStyledParts) { subtitleStyledParts = primaryParts }
        }
        let lines = SubtitleStyle.lines(primary.lines + primaryParts.compactMap { $0.text?.string })
        if lines != subtitleLines { subtitleLines = lines }
        let pictures = bitmaps(primary.bitmaps, previous: subtitleBitmaps)
        if pictures != subtitleBitmaps { subtitleBitmaps = pictures; subtitleImages = pictures.map(\.image) }
        if let id = appliedAetherSubtitles?.1, let external = externalSubtitleDocuments[id] {
            let time = Double(external.timing.source(at: position)) / 1_000_000
            let parts = external.parts(at: time)
            secondarySubtitleSourceTime = time
            secondarySubtitleLines = SubtitleStyle.lines(parts.compactMap { $0.text?.string })
            secondarySubtitleStyledParts = external.document.format.isStyled ? parts : []
            secondarySubtitleImages = []; secondarySubtitleBitmaps = []
        } else {
            let secondary = player.subtitles(secondary: true, delay: subtitleDelay)
            secondarySubtitleSourceTime = player.sourceTime - subtitleDelay
            let parts = secondaryASS.render(secondary)
            if parts.map(ObjectIdentifier.init) != secondarySubtitleStyledParts.map(ObjectIdentifier.init) {
                withMutation(keyPath: \.secondarySubtitleStyledParts) { secondarySubtitleStyledParts = parts }
            }
            let lines = SubtitleStyle.lines(secondary.lines + parts.compactMap { $0.text?.string })
            if lines != secondarySubtitleLines { secondarySubtitleLines = lines }
            let pictures = bitmaps(secondary.bitmaps, previous: secondarySubtitleBitmaps)
            if pictures != secondarySubtitleBitmaps { secondarySubtitleBitmaps = pictures; secondarySubtitleImages = pictures.map(\.image) }
        }
    }
    func shutdown() {
        audioServicesGate.clearPending()
        PictureInPicture.shared.stop(engine: self)
        openID = UUID()
        clock?.cancel(); clock = nil
        aether?.stop(); aether = nil
        aetherReadyDelivered = false; appliedAetherSubtitles = nil
        thumbnailReader?.cancel(); thumbnailReader = nil
        let cancelled = [currentSeek, pendingSeek].compactMap { $0 }
        currentSeek = nil; pendingSeek = nil; seekSequence += 1; renderingTimeline &+= 1
        observedPiP = nil
        nextPlaybackInfoSample = 0
        pipSubtitleRenderer = nil
        canSelectSoftware = false
        videoBitDepth = nil
        mediaID = nil; position = 0; duration = 0; bufferedPosition = 0
        lastStoppedPicture = nil
        liveSeekRange = nil
        isReady = false; paused = true; buffering = false; wantsPlaying = false; hasPicture = false
        hasPresentedPicture = false
        externalSubtitleDocuments = [:]; externalSubtitleOrder = []
        primaryASS = EmbeddedASS()
        secondaryASS = EmbeddedASS()
        tracks = []; chapters = []; clearSubtitleOutput(); presentationSize = .zero
        bytesRead = 0; bitrate = 0; frameRate = 0; audioOff = false
        videoSelection = nil; audioSelection = nil; subtitleSelection = nil; secondarySubtitleSelection = "no"; subtitlePolicy = SubtitleTrackSelection(); suppliedChapters = []; playbackInfo = PlaybackInfo(); currentDecoder = "准备中"
        renderingRevision = UUID()
        for request in cancelled { request.completion(false) }
    }
    func play() {
        guard audioServicesGate.available else { return }
        if let context = audioServicesGate.userResumeContext {
            wantsPlaying = true; paused = false
            if onAudioServicesResume?(context) == true { audioServicesGate.clearPending() }
            else { wantsPlaying = false; paused = true }
            return
        }
        if aether?.ended == true { onReplayRequested?(); return }
        wantsPlaying = true; paused = false
        if isReady, duration > 0, position >= duration - 0.1 {
            seek(to: 0)
        } else if currentSeek == nil, isReady {
            aether?.play(rate: speed)
        }
    }
    func pause() { wantsPlaying = false; paused = true; aether?.pause() }
    func suspendForAudioServices(available: Bool) {
        let context = audioServicesGate.context ?? mediaID.map {
            AudioServicesResumeContext(mediaID: $0, position: position, duration: duration, selections: selections)
        }
        shutdown()
        audioServicesGate.suspend(context: context, available: available)
        if let context {
            mediaID = context.mediaID; position = context.position; duration = context.duration
            videoSelection = context.selections.video; audioSelection = context.selections.audio
            subtitlePolicy.selectPrimary(context.selections.subtitle)
            subtitlePolicy.selectSecondary(context.selections.secondarySubtitle)
            subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
            audioOff = context.selections.audio == "no"
        }
    }
    func resumeAfterForeground() {
        if let aether {
            aether.view.setNeedsLayout()
            if aetherReadyDelivered { sampleAether(aether) }
            return
        }
    }

    func retainPictureInPictureSource() { aether?.retainPiPSurface() }
    func setPictureInPictureActive(_ active: Bool) {
        aether?.setPiPActive(active)
        if !active { pipSubtitleRenderer = nil }
    }

    func updatePiPSubtitles(primary: PlayerSubtitlePresentation, secondary: PlayerSubtitlePresentation) {
        guard let player = aether, player.needsSoftwarePiPOverlay else { return }
        let now = player.sourceTime
        let size = player.size
        guard now.isFinite, size.width > 0, size.height > 0 else { return }
        let scale = min(1, 960 / size.width, 540 / size.height)
        let canvas = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        let renderer = pipSubtitleRenderer ?? PictureInPictureSubtitleRenderer()
        pipSubtitleRenderer = renderer
        let image = renderer.image(primary: primary, secondary: secondary, style: SubtitleStyle.load(), size: canvas)
        // Frame PTS and player.sourceTime share the source axis. Expire snapshots across seeks or a paused host.
        let end = min(primary.styledParts.map { now + $0.end - primary.sourceTime }.filter { $0 > now }.min() ?? .infinity,
                      secondary.styledParts.map { now + $0.end - secondary.sourceTime }.filter { $0 > now }.min() ?? .infinity)
        player.setSoftwarePiPOverlay(image, window: (now - 0.15)...min(now + 1, end))
    }
    func preparePictureInPicture() { aether?.updatePiPController() }

    func setMuted(_ value: Bool) { muted = value; aether?.setVolume(value || audioOff ? 0 : volume) }
    func setVolume(_ value: Float) { volume = min(1, max(0, value)); aether?.setVolume(muted || audioOff ? 0 : volume) }
    func setAudioDelay(_ value: Double) {
        guard value.isFinite else { return }
        audioDelay = min(10, max(-10, value)); aether?.setAudioDelay(audioDelay)
    }
    func setSubtitleDelay(_ value: Double) {
        guard value.isFinite else { return }
        subtitleDelay = min(60, max(-60, value))
        if let aether { sampleAetherSubtitles(aether) }
    }
    func setContentMode(_ mode: UIView.ContentMode) { aether?.setContentMode(mode) }
    func showOnExternalDisplay(_ host: UIView?) {
        guard externalHost !== host else { return }
        backendView?.removeFromSuperview(); externalHost = host
        if let host, let picture = backendView {
            picture.frame = host.bounds; picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(picture)
        }
        renderingRevision = UUID()
    }
    func seekFromUser(to time: Double, completion: @escaping (Bool) -> Void = { _ in }) {
        if let range = seekRange, time.isFinite { onUserSeek?(min(max(range.lowerBound, time), range.upperBound)) }
        seek(to: time, completion: completion)
    }
    func seek(to requested: Double, completion: @escaping (Bool) -> Void = { _ in }) {
        guard requested.isFinite, let range = seekRange else { completion(false); return }
        seekSequence += 1
        renderingTimeline &+= 1
        let target = min(max(range.lowerBound, requested), range.upperBound)
        let request = SeekRequest(sequence: seekSequence, time: target, completion: completion)
        if let previous = pendingSeek { previous.completion(false) }
        pendingSeek = request
        clearSubtitleOutput()
        position = target
        if currentSeek == nil { performNextSeek() }
    }
    private func performNextSeek() {
        if let aether, let request = pendingSeek {
            pendingSeek = nil; currentSeek = request
            aether.seek(to: request.time) { [weak self, weak aether] ok in
                guard let self, let aether, self.aether === aether, self.currentSeek?.sequence == request.sequence else { return }
                self.currentSeek = nil
                let superseded = self.pendingSeek != nil
                if !superseded { self.position = Self.finite(aether.time); self.renderingTimeline &+= 1 }
                request.completion(ok && !superseded)
                if self.aether === aether, self.currentSeek == nil { self.performNextSeek() }
            }
            return
        }
    }

    func selectVideo(id: String?) {
        let next = id == "no" ? "no" : "auto"
        guard next != videoSelection else { return }
        videoSelection = next
        onReopenRequested?()
    }
    func selectAudio(id: String?) {
        audioSelection = id
        audioOff = id == "no"
        setMuted(muted)
        guard !audioOff, let aether else { return }
        if let stream = id.flatMap(Int.init) ?? aether.audioTracks.first(where: \.preferred)?.id ?? aether.audioTracks.first?.id {
            if aether.trackSwitchNeedsReopen, stream != aether.activeAudio { onReopenRequested?(); return }
            aether.selectAudio(stream)
        }
        refreshAetherTracks(aether)
    }
    func resolvedSubtitleSelection(_ target: SubtitleTrackSelection.Target) -> String? {
        guard let aether else { return nil }
        let pair = aetherSubtitlePair(aether)
        return target == .primary ? pair.primary : pair.secondary
    }
    func registerExternalSubtitle(_ document: SubtitleDocument, timing: SubtitleTiming) {
        guard mediaID != nil else { return }
        if externalSubtitleDocuments[document.id] == nil { externalSubtitleOrder.append(document.id) }
        externalSubtitleDocuments[document.id] = ExternalSubtitleDocument(document, timing: timing)
        clearSubtitleOutput(); refreshTracks(); onTick?()
    }
    func externalStyledParts(_ id: String, at time: Double) -> [SubtitlePart] {
        externalSubtitleDocuments[id]?.parts(at: time, styledOnly: true) ?? []
    }
    func removeExternalSubtitle(_ id: String) {
        guard externalSubtitleDocuments.removeValue(forKey: id) != nil else { return }
        externalSubtitleOrder.removeAll { $0 == id }
        if subtitlePolicy.primary == id { subtitlePolicy.selectPrimary("no") }
        if subtitlePolicy.secondary == id { subtitlePolicy.selectSecondary("no") }
        subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); refreshTracks(); onTick?()
    }
    func setExternalSubtitleTiming(_ timing: SubtitleTiming) {
        for document in externalSubtitleDocuments.values { document.timing = timing }
        clearSubtitleOutput(); onTick?()
    }
    func selectSubtitle(id: String?) {
        guard mediaID != nil else { return }
        subtitlePolicy.selectPrimary(id)
        subtitleSelection = subtitlePolicy.primary
        secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); onTick?()
        refreshTracks()
    }
    func selectSecondarySubtitle(id: String?) {
        guard mediaID != nil else { return }
        subtitlePolicy.selectSecondary(id)
        subtitleSelection = subtitlePolicy.primary
        secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); onTick?()
        refreshTracks()
    }
    private func sampleStoppedPicture(_ value: Double) {
        guard value.isFinite, value >= 0, lastStoppedPicture != value else { return }
        lastStoppedPicture = value
        guard paused || buffering || seeking else { return }
        stoppedPictureRevision &+= 1
    }
    private func clearSubtitleOutput() {
        subtitleSourceTime = 0; secondarySubtitleSourceTime = 0
        subtitleLines = []; subtitleImages = []; subtitleBitmaps = []; subtitleStyledParts = []
        secondarySubtitleLines = []; secondarySubtitleImages = []; secondarySubtitleBitmaps = []; secondarySubtitleStyledParts = []
    }
    private func refreshTracks() {
        if let aether { refreshAetherTracks(aether) }
    }
    func thumbnail(at time: Double) async -> CGImage? {
        guard time.isFinite, time >= 0, let reader = thumbnailReader, let identity = mediaID else { return nil }
        if let snapshot = await aether?.bufferedThumbnail(at: time) {
            return mediaID == identity && !Task.isCancelled ? snapshot : nil
        }
        guard mediaID == identity, !Task.isCancelled, reader.readsWithoutOrigin || paused
                || (hasPicture && !buffering && bufferedPosition - position >= 3) else { return nil }
        let image = await reader.image(at: time)
        guard mediaID == identity, thumbnailReader === reader else { return nil }
        return image
    }
    func setDiscChapters(_ chapters: [PlaybackChapter]) {
        suppliedChapters = chapters
        if !chapters.isEmpty { self.chapters = chapters }
    }
    private static func finite(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
    var failureDiagnostic: String {
        "decoder=\(currentDecoder) ready=\(isReady) picture=\(hasPicture) time=\(position) seeking=\(seeking)"
    }
}
#endif
