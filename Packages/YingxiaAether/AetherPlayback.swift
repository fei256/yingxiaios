@preconcurrency import AVFoundation
import AVKit
import UIKit
import Combine
import CoreText
@_implementationOnly import AetherEngine

public protocol AetherStreamInput: AnyObject, Sendable {
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32
    func cancel()
}

private final class BroadcastReader: IOReader {
    let input: any AetherStreamInput
    init(_ input: any AetherStreamInput) { self.input = input }
    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { input.read(buffer, size: size) }
    func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
    func cancel() { input.cancel() }
    func close() { input.cancel() }
    var discImageProbeEnabled: Bool { false }
}

/// The app links only this dynamic framework. Keep package and FFmpeg types inside it.
@MainActor
public final class AetherPlayback: NSObject {
    public struct Track {
        public let id: Int
        public let name: String
        public let codec: String
        public let language: String?
        public let preferred: Bool

        fileprivate init(option: AVMediaSelectionOption, id: Int, preferred: Bool) {
            self.id = id
            name = option.displayName
            language = option.extendedLanguageTag ?? option.locale?.identifier
            codec = ""
            self.preferred = preferred
        }

        fileprivate init(_ track: TrackInfo) {
            id = track.id
            name = track.name
            codec = track.codec
            language = track.language
            preferred = track.isDefault
        }
    }

    public struct ASSEvent: Equatable {
        public let id: Int
        public let start: Double
        public let end: Double
        public let raw: String
    }

    public struct Captions {
        public var lines: [String] = []
        public var bitmaps: [Bitmap] = []
        public var events: [ASSEvent] = []
        public var header: String?
    }

    public struct Bitmap {
        public let id: Int
        public let image: CGImage
        public let origin: CGPoint
        public let canvas: CGSize
    }

    private let engine: AetherEngine
    private let surface = AetherPlayerView(frame: .zero)
    private var seekObserver: AnyCancellable?
    private var seekTask: Task<Void, Never>?
    private weak var pipLayer: CALayer?
    private weak var previousHost: UIView?
    private static let nativeAudioBase = 1_000_000
    private weak var renditionItem: AVPlayerItem?
    private var audibleGroup: AVMediaSelectionGroup?
    private var requestedAudio: Int?
    public var trackSwitchNeedsReopen: Bool { streamInput != nil }
    private var streamInput: (any AetherStreamInput)?
    private var stopped = false
    private var primarySubtitle: Int?
    private var secondarySubtitle: Int?
    private var registeredFonts: [CGFont] = []
    private var fontObserver: AnyCancellable?
    public private(set) var pipController: AVPictureInPictureController?
    public var onSetPlaying: ((Bool) -> Void)?
    public var onSkip: ((Double, @escaping (Bool) -> Void) -> Void)?
    public var view: UIView { surface }
    public var time: Double { engine.currentTime }
    public var sourceTime: Double { engine.sourceTime }
    public var maximumRate: Float { engine.maxSupportedRate }
    public var liveSeekRange: ClosedRange<Double>? {
        guard engine.isLive else { return nil }
        if let item = engine.directPlaylistItem {
            let ranges = item.seekableTimeRanges.map(\.timeRangeValue)
            guard let range = ranges.last(where: { CMTimeRangeContainsTime($0, time: item.currentTime()) }) ?? ranges.last else { return nil }
            let lower = range.start.seconds, upper = range.end.seconds
            return lower.isFinite && upper.isFinite && upper > lower ? lower...upper : nil
        }
        return engine.seekableLiveRange
    }
    public var seekable: Bool {
        if engine.isLive { return liveSeekRange != nil }
        if let probed = engine.probedSourceIsSeekable { return probed }
        return (engine.directPlaylistItem ?? engine.currentAVPlayerItem)?.seekableTimeRanges.isEmpty == false
    }
    public var duration: Double { engine.duration }
    public var sourceBytesRead: Int64 { engine.liveTelemetry?.demuxerBytesFetched ?? 0 }
    public var buffered: Double { engine.bufferedPosition }
    public var ready: Bool { engine.isSessionReady }
    public var buffering: Bool { engine.isBuffering || engine.state == .loading }
    public private(set) var hasPicture = false
    public var audioOnlyRoute: Bool { engine.videoRoute == .audio }
    public func sampleFirstOutput() async {
        if ready, let item = engine.directPlaylistItem, renditionItem !== item {
            renditionItem = item
            let group = try? await item.asset.loadMediaSelectionGroup(for: .audible)
            guard !stopped, engine.directPlaylistItem === item else { return }
            audibleGroup = group
            if let id = requestedAudio, let group, group.options.indices.contains(id - Self.nativeAudioBase) {
                item.select(group.options[id - Self.nativeAudioBase], in: group)
            }
        }
        guard !hasPicture, !stopped else { return }
        let available = audioOnlyRoute ? ready : await engine.hasVideoOutput()
        if !stopped { hasPicture = available }
    }
    public var systemPlaying: Bool? {
        switch engine.state {
        case .playing: return true
        case .paused: return false
        default: return nil
        }
    }
    public var ended: Bool { engine.state == .ended }
    public var failure: String? {
        if case .error(let message) = engine.state { return message }
        return engine.audioDelivery == .droppedNoPipeline ? "Aether 无法播放此音轨" : nil
    }
    public var size: CGSize {
        let source = CGSize(width: CGFloat(engine.sourceVideoWidth), height: CGFloat(engine.sourceVideoHeight))
        return source.width > 0 ? source : engine.currentAVPlayerItem?.presentationSize ?? .zero
    }
    public var permitsSoftwareSelection: Bool {
        engine.videoRoute == .loopback || engine.videoRoute == .software
    }
    public var suggestsCodecAdapter: Bool {
        if engine.audioDelivery == .droppedNoPipeline { return true }
        let video = engine.sourceVideoCodecName?.lowercased() ?? ""
        if ["vvc", "avs2", "avs3", "vp5"].contains(video) { return true }
        guard let failure = engine.errorInfo else { return false }
        return failure.kind == .noPlayableTrackWithinBudget || failure.kind == .audioBridgeProducedNoOutput
    }
    public var decoder: String { engine.activeVideoDecoder ?? engine.videoRoute.rawValue }
    public var hardwareDecoding: Bool? {
        guard let label = engine.activeVideoDecoder else { return nil }
        if label.hasSuffix("(HW)") { return true }
        if label.hasSuffix("(SW)") { return false }
        return nil
    }
    public var videoBitrate: Double? { engine.sourceVideoBitrate > 0 ? Double(engine.sourceVideoBitrate) : nil }
    public var audioTracks: [Track] {
        guard let group = audibleGroup, renditionItem === engine.directPlaylistItem else { return engine.audioTracks.map(Track.init) }
        return group.options.enumerated().map { ordinal, option in
            Track(option: option, id: Self.nativeAudioBase + ordinal, preferred: group.defaultOption == option)
        }
    }
    public var subtitleTracks: [Track] { engine.subtitleTracks.map(Track.init) }
    public var activeAudio: Int? {
        if let group = audibleGroup, let item = engine.directPlaylistItem, item === renditionItem,
           let option = item.currentMediaSelection.selectedMediaOption(in: group), let ordinal = group.options.firstIndex(of: option) {
            return Self.nativeAudioBase + ordinal
        }
        return engine.activeAudioTrackIndex
    }
    public var chapters: [(id: Int, title: String, start: Double, end: Double)] {
        engine.mediaChapters.map { ($0.id, $0.name, $0.startSeconds, $0.startSeconds + $0.durationSeconds) }
    }
    public var frameRate: Double? { engine.sourceVideoFrameRate ?? probeFrameRate }
    public var videoCodec: String? { engine.sourceVideoCodecName ?? probeCodec }
    private var probeFrameRate: Double?
    private var probeCodec: String?

    public static func make() throws -> AetherPlayback { try AetherPlayback(engine: AetherEngine()) }

    private init(engine: AetherEngine) {
        self.engine = engine
        super.init()
        engine.bind(view: surface)
        fontObserver = engine.$fontAttachments.sink { [weak self] fonts in self?.replaceFonts(fonts) }
    }

    public func load(url: URL, headers: [String: String], live: Bool, hls: Bool, audioOnly: Bool, startPosition: Double?, audio: Int32?, software: Bool = false, input: (any AetherStreamInput)? = nil) async throws {
        var options = LoadOptions()
        options.httpHeaders = headers
        options.isLive = live
        requestedAudio = audio.map(Int.init)
        options.audioOnly = audioOnly
        options.preferredDecodePath = software ? .software : .automatic
        options.nativeRemoteHLS = hls && !url.isFileURL
        options.prepareNativeSubtitles = true
        options.preserveASSMarkup = true
        options.autoplay = false
        streamInput = input
        let source: MediaSource = input.map { .custom(BroadcastReader($0), formatHint: "mpegts") } ?? .url(url)
        let probe = try await engine.load(source: source, startPosition: startPosition, options: options, audioSourceStreamIndex: audio)
        if stopped {
            engine.stop(resetDisplayCriteria: false, finalTeardown: false)
            throw CancellationError()
        }
        try Task.checkCancellation()
        probeFrameRate = probe?.videoFrameRate
        probeCodec = probe?.videoCodecName
    }

    private func replaceFonts(_ fonts: [FontAttachment]) {
        for font in registeredFonts { CTFontManagerUnregisterGraphicsFont(font, nil) }
        registeredFonts.removeAll()
        var remainingFontBytes = 32 * 1024 * 1024
        for font in fonts where !font.data.isEmpty && font.data.count <= remainingFontBytes {
            remainingFontBytes -= font.data.count
            if let provider = CGDataProvider(data: font.data as CFData), let face = CGFont(provider),
               CTFontManagerRegisterGraphicsFont(face, nil) { registeredFonts.append(face) }
        }
    }

    public func stop() {
        stopped = true
        streamInput?.cancel()
        streamInput = nil
        fontObserver = nil
        replaceFonts([])
        seekObserver = nil
        seekTask?.cancel()
        pipController?.stopPictureInPicture()
        engine.unbind(view: surface)
        engine.stop()
        surface.removeFromSuperview()
    }

    public func play(rate: Float) { engine.play(); engine.setRate(rate) }
    public func pause() { engine.pause() }
    public func setVolume(_ volume: Float) { engine.volume = volume }
    public func setAudioDelay(_ delay: Double) { engine.setAudioDelay(delay) }
    public func selectAudio(_ index: Int) {
        requestedAudio = index
        if let item = engine.directPlaylistItem, let group = audibleGroup,
           item === renditionItem, group.options.indices.contains(index - Self.nativeAudioBase) {
            item.select(group.options[index - Self.nativeAudioBase], in: group)
        } else {
            engine.selectAudioTrack(index: index)
        }
    }
    public func selectSubtitle(_ index: Int?, secondary: Bool) {
        if secondary {
            secondarySubtitle = index
            if let index { engine.selectSecondarySubtitleTrack(index: index) } else { engine.clearSecondarySubtitle() }
        } else {
            primarySubtitle = index
            if let index { engine.selectSubtitleTrack(index: index) } else { engine.clearSubtitle() }
        }
    }

    public func subtitles(secondary: Bool, delay: Double) -> Captions {
        let time = sourceTime - delay
        let cues = secondary ? engine.secondarySubtitleCues : engine.subtitleCues
        let index = secondary ? secondarySubtitle : primarySubtitle
        let track = engine.subtitleTracks.first { $0.id == index }
        let styled = ["ass", "ssa"].contains(track?.codec.lowercased() ?? "")
        var result = Captions()
        result.header = track?.assHeader
        for cue in cues where cue.startTime <= time && time < cue.endTime {
            if let text = cue.text {
                if styled {
                    result.events.append(ASSEvent(id: cue.id, start: cue.startTime, end: cue.endTime, raw: text))
                } else { result.lines.append(text) }
            }
            if case .image(let image) = cue.body {
                let canvas = image.canvasSize == .zero ? size : image.canvasSize
                let origin = CGPoint(x: image.position.minX * canvas.width, y: image.position.minY * canvas.height)
                result.bitmaps.append(Bitmap(id: cue.id, image: image.cgImage, origin: origin, canvas: canvas))
            }
        }
        return result
    }

    public func seek(to target: Double, completion: @escaping (Bool) -> Void) {
        var seekID: UInt64?
        seekObserver = engine.seekEvents.sink { [weak self] event in
            guard let self, !self.stopped, event.origin != .nativeScrub else { return }
            switch event.outcome {
            case .began:
                if abs(event.target - target) < 0.1 { seekID = event.id }
                return
            case .rejected: guard abs(event.target - target) < 0.1 else { return }
            default: guard event.id == seekID else { return }
            }
            self.seekObserver = nil
            if case .landed = event.outcome { completion(true) } else { completion(false) }
        }
        seekTask = Task { [weak self] in
            guard let self, !self.stopped else { return }
            await self.engine.seek(to: target)
        }
    }

    public func bufferedThumbnail(at time: Double) async -> CGImage? {
        await engine.scrubThumbnail(atSeconds: time, maxWidth: 320)
    }

    public func setContentMode(_ mode: UIView.ContentMode) {
        surface.contentMode = mode
        engine.videoGravity = mode == .scaleAspectFill ? .resizeAspectFill : mode == .scaleToFill ? .resize : .resizeAspect
    }
    public var compositedPiPFrames: Int { engine.hostPiPOverlayFrames }
    public var needsSoftwarePiPOverlay: Bool { engine.pictureInPictureActive && engine.videoRoute == .software }
    public func setSoftwarePiPOverlay(_ image: CGImage?, window: ClosedRange<Double>) {
        engine.setSoftwarePiPOverlay(image, window: window)
    }
    public func retainPiPSurface() {
        guard let host = surface.superview, let window = host.window, host !== window else { return }
        let frame = surface.convert(surface.bounds, to: window)
        previousHost = host
        window.insertSubview(surface, at: 0)
        surface.frame = frame
    }
    public func setPiPActive(_ active: Bool) {
        guard engine.pictureInPictureActive != active else { return }
        engine.pictureInPictureActive = active
        if engine.nativeSubtitleRenditionsServed { engine.setNativeSubtitleRendering(active) }
        if !active {
            if surface.superview is UIWindow, let host = previousHost, host.window != nil {
                host.addSubview(surface)
                host.setNeedsLayout()
            }
            previousHost = nil
        }
    }
    public func updatePiPController() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let layer = (engine.nativePlayerLayer as CALayer?) ?? engine.softwarePiPSource?.layer
        guard layer !== pipLayer else { return }
        pipLayer = layer
        if let layer = engine.nativePlayerLayer {
            pipController = AVPictureInPictureController(playerLayer: layer)
        } else if let source = engine.softwarePiPSource {
            pipController = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: source.layer, playbackDelegate: self))
        } else {
            pipController = nil
        }
    }
}

extension AetherPlayback: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    public func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) { onSetPlaying?(playing) }
    public func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        engine.softwarePiPSource?.timeRange() ?? .invalid
    }
    public func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        engine.softwarePiPSource?.isPaused ?? true
    }
    public func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    public func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime) async {
        guard let onSkip else { return }
        await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in
            onSkip(interval.seconds) { _ in reply.resume() }
        }
    }
}
