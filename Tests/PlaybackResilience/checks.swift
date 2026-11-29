import Foundation

private struct Failure: Error { let message: String }
@main enum PlaybackResilienceChecks {
    static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(message: message) }
    }
    static func main() throws {
        var results: [[String: Any]] = []
        func check(_ name: String, _ action: () throws -> Void) throws {
            try action(); results.append(["name": name, "passed": true]); print("PASS \(name)")
        }
        try check("media service loss blocks user resume until the reset notification") {
            var gate = PlaybackUserResumeGate<String>()
            gate.suspend(context: "episode-at-90", available: false)
            try require(gate.userResumeContext == nil && !gate.available, "Unavailable services allowed playback")
            gate.suspend(context: nil, available: true)
            try require(gate.userResumeContext == "episode-at-90", "Reset lost the playback context")
        }
        try check("duplicate reset events preserve the first context and do not consume user intent") {
            var gate = PlaybackUserResumeGate<String>()
            gate.suspend(context: "first", available: false)
            gate.suspend(context: "later-empty-core", available: true)
            try require(gate.userResumeContext == "first" && gate.context == "first", "Reset overwrote its saved selection and position")
            gate.clearPending()
            try require(gate.context == nil && gate.available, "A completed user reopen retained its old context")
        }
        try check("stopping media clears the old context while unavailable hardware remains gated") {
            var gate = PlaybackUserResumeGate<String>()
            gate.suspend(context: "old", available: false); gate.clearPending()
            try require(gate.context == nil && !gate.available, "Stop accidentally reactivated media services")
            gate.suspend(context: "new-user-selection", available: false)
            gate.suspend(context: nil, available: true)
            try require(gate.userResumeContext == "new-user-selection", "A new media selection revived the old episode")
        }
        if CommandLine.arguments.count > 1 {
            try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
        }
        print("Playback resilience: all \(results.count) production checks passed")
    }
}
