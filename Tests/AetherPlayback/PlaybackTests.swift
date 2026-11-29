import XCTest
import UIKit
import Darwin
import YingxiaAether

// moving-tone.mp4 is a generated 14-second 160×96 H.264 test pattern with a 440 Hz AAC tone.
final class AetherPlaybackTests: XCTestCase {
    @MainActor
    private func until(_ description: String, timeout: TimeInterval = 25,
                       _ predicate: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try await predicate() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw NSError(domain: "AetherPlaybackChecks", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: description])
    }

    @MainActor
    func testVideoProducesPictureAndSeeks() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "moving-tone", withExtension: "mp4"))
        let window = UIWindow(frame: UIScreen.main.bounds)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let player = try AetherPlayback.make()
        defer { player.stop(); window.isHidden = true }
        host.view.addSubview(player.view)
        player.view.frame = host.view.bounds
        try await player.load(url: url, headers: [:], live: false, hls: false, audioOnly: false, startPosition: nil, audio: nil)
        player.play(rate: 1)
        try await until("No picture and advancing video clock on 16.1") {
            await player.sampleFirstOutput()
            return player.hasPicture && player.time > 0.35
        }
        XCTAssertFalse(player.audioOnlyRoute)
        XCTAssertGreaterThan(player.size.width, 0)
        XCTAssertFalse(player.audioTracks.isEmpty)
        XCTAssertTrue(player.seekable)
        var completed: Bool?
        player.seek(to: 5) { completed = $0 }
        try await until("Video seek failed to land") { completed != nil && player.time > 4.5 }
        XCTAssertEqual(completed, true)
        XCTAssertNil(player.failure)
    }

    @MainActor
    func testAudioOnlyUsesTheAudioRouteAndAdvances() async throws {
        let player = try AetherPlayback.make()
        defer { player.stop() }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "moving-tone", withExtension: "mp4"))
        try await player.load(url: url, headers: [:], live: false, hls: false, audioOnly: true, startPosition: nil, audio: nil)
        player.play(rate: 1)
        try await until("No advancing audio-only clock") { player.ready && player.time > 0.35 }
        XCTAssertTrue(player.audioOnlyRoute)
        XCTAssertGreaterThan(player.duration, 8)
        XCTAssertNil(player.failure)
    }

    @MainActor
    func testASSHeaderEventsAndDeferredFontOnSoftwareRoute() async throws {
        // The first cue lives in CodecPrivate only. A separate packet at 12 s keeps the track present.
        let url = try XCTUnwrap(Bundle.main.url(forResource: "header-events", withExtension: "mkv"))
        let player = try AetherPlayback.make()
        let window = UIWindow(frame: UIScreen.main.bounds)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { player.stop(); window.isHidden = true }
        host.view.addSubview(player.view)
        player.view.frame = host.view.bounds
        try await player.load(url: url, headers: [:], live: false, hls: false, audioOnly: false,
                              startPosition: nil, audio: nil, software: true)
        let track = try XCTUnwrap(player.subtitleTracks.first { $0.codec.lowercased() == "ass" })
        player.selectSubtitle(track.id, secondary: false)
        player.play(rate: 1)
        try await until("The software player did not publish the styled header-only ASS cue") {
            await player.sampleFirstOutput()
            let captions = player.subtitles(secondary: false, delay: 0)
            return player.hasPicture && captions.header?.contains("YingxiaFixture") == true
                && captions.events.contains { $0.raw.contains("{\\i1}HEADER ONLY") && abs($0.start - 0.1) < 0.08 }
        }
        player.pause()
        try await until("Attached font never became available after playback started", timeout: 55) {
            UIFont(name: "YingxiaFixture-Regular", size: 16) != nil
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 64)).image { drawing in
            UIColor.red.setFill()
            drawing.fill(CGRect(x: 0, y: 44, width: 96, height: 20))
        }
        player.setPiPActive(true)
        defer { player.setPiPActive(false) }
        XCTAssertTrue(player.needsSoftwarePiPOverlay)
        player.setSoftwarePiPOverlay(try XCTUnwrap(image.cgImage), window: 0...14)
        player.play(rate: 1)
        try await until("No software frame received the supplied PiP overlay") { player.compositedPiPFrames > 0 }
    }

    func testPackagedFilterRegistry() throws {
        let folder = try XCTUnwrap(Bundle.main.privateFrameworksURL)
        let runtime = folder.appendingPathComponent("AetherLibavfilter.framework/AetherLibavfilter")
        let handle = try XCTUnwrap(dlopen(runtime.path, RTLD_NOW | RTLD_LOCAL))
        defer { dlclose(handle) }
        typealias FindFilter = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
        let lookup = unsafeBitCast(try XCTUnwrap(dlsym(handle, "avfilter_get_by_name")), to: FindFilter.self)
        for name in ["buffer", "buffersink", "bwdif"] {
            XCTAssertNotNil(name.withCString { lookup($0) }, "Missing filter in simulator runtime: \(name)")
        }
    }
}
