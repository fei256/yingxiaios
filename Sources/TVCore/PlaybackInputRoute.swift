import Foundation

public enum PlaybackInputRoute: Equatable, Sendable {
    case direct, separateTracks, dash, networkStream, extendedCodec

    public static func resolve(url: URL, format: String?, separateAudio: Bool) -> Self {
        if separateAudio { return .separateTracks }
        let scheme = url.scheme?.lowercased() ?? ""
        if ["rtsp", "rtsps", "rtmp", "rtmps", "udp", "rtp"].contains(scheme) { return .networkStream }
        let mime = (format ?? "").lowercased().components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
        let tags = [mime, url.pathExtension.lowercased()]
        if tags.contains(where: { ["mpd", "dash", "application/dash+xml"].contains($0) }) { return .dash }
        if tags.contains(where: { ["vvc", "h266", "avs2", "avs3", "av3a"].contains($0) }) { return .extendedCodec }
        return .direct
    }
}
