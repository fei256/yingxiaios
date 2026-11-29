import Foundation

public struct PlaybackUserResumeGate<Context: Sendable> {
    public private(set) var context: Context?
    public private(set) var available = true
    public init() {}
    public mutating func suspend(context: Context?, available: Bool) {
        if self.context == nil { self.context = context }
        self.available = available
    }
    public var userResumeContext: Context? { available ? context : nil }
    public mutating func clearPending() { context = nil }
}


public enum PlaybackAudioFailure {
    private static let domain = "Yingxia.AudioSession"

    public static func unavailable() -> NSError {
        NSError(domain: domain, code: 1, userInfo: [NSLocalizedDescriptionKey: "音频服务暂时不可用，请恢复后继续播放"])
    }

    public static func isUnavailable(_ error: Error) -> Bool {
        let cause = error as NSError
        return cause.domain == domain && cause.code == 1
    }
}
