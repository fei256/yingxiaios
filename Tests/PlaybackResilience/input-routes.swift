import Foundation

@main struct PlaybackInputChecks {
    static func main() {
        let movie = URL(string: "https://media.invalid/file.mp4")!
        precondition(PlaybackInputRoute.resolve(url: movie, format: nil, separateAudio: false) == .direct)
        precondition(PlaybackInputRoute.resolve(url: movie, format: nil, separateAudio: true) == .separateTracks)
        precondition(PlaybackInputRoute.resolve(url: movie, format: "application/DASH+xml; charset=utf-8", separateAudio: false) == .dash)
        precondition(PlaybackInputRoute.resolve(url: movie, format: "VVC", separateAudio: false) == .extendedCodec)
        for scheme in ["rtsp", "rtsps", "rtmp", "rtmps", "udp", "rtp"] {
            precondition(PlaybackInputRoute.resolve(url: URL(string: "\(scheme)://media.invalid/live")!, format: nil, separateAudio: false) == .networkStream)
        }
    }
}
