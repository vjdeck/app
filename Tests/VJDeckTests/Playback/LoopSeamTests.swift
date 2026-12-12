import XCTest
import CoreMedia

/// Plays a looping file through the real decode thread with an offline audio
/// engine pulled in real time, as an output device would, and looks at the
/// audio around each loop.
final class LoopSeamTests: XCTestCase {
    /// Calls the engine's render callback every buffer period on its own thread
    /// and keeps what it returns.
    private final class RealTimePump {
        private let engine: PCMAudioEngine
        private let frames: Int
        private let lock = NSLock()
        private var output: [Float] = []
        private var running = true
        private var thread: Thread?

        init(engine: PCMAudioEngine, frames: Int = 512) {
            self.engine = engine
            self.frames = frames
        }

        func start() {
            let period = Double(frames) / 44_100
            let thread = Thread { [self] in
                var next = CACurrentMediaTime()
                while lock.withLock({ running }) {
                    let buffer = engine.renderOffline(frameCount: frames)
                    lock.withLock { output.append(contentsOf: buffer) }
                    next += period
                    let wait = next - CACurrentMediaTime()
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                }
            }
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()
        }

        func stop() -> [Float] {
            lock.withLock { running = false }
            Thread.sleep(forTimeInterval: 0.05)
            return lock.withLock { output }
        }
    }

    /// The longest run of silent samples once the tone has started, in seconds.
    private func longestSilence(in samples: [Float]) -> Double {
        guard let first = samples.firstIndex(where: { abs($0) > 0.01 }),
              let last = samples.lastIndex(where: { abs($0) > 0.01 }) else { return .infinity }
        var longest = 0, run = 0
        for sample in samples[first...last] {
            if abs(sample) < 1e-4 { run += 1; longest = max(longest, run) } else { run = 0 }
        }
        return Double(longest) / 44_100
    }

    /// The largest change between neighbouring samples, over the tone's peak.
    private func largestRelativeStep(in samples: [Float]) -> Float {
        let peak = samples.map { abs($0) }.max() ?? 0
        guard peak > 0 else { return 0 }
        return (zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0) / peak
    }

    @MainActor
    private func measureLoopSeam(masterTempo: Bool, outputLatency: Double) async throws -> (silence: Double, step: Float, loops: Int) {
        let settings = AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: masterTempo, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        )
        let player = FFmpegInProcessPlayer(loadID: 91, settingsSnapshot: settings)
        defer { player.cleanup() }
        var engine: PCMAudioEngine?
        player.makeOfflineAudioEngineForTesting = { samples in
            let offline = PCMAudioEngine()
            offline.prepareOffline(samples: samples)
            offline.setOutputLatencyForTesting(outputLatency)
            engine = offline
            return offline
        }
        player.isLooping = true
        // CI has no ffmpeg on the path; extract with the bundled one.
        let fixture = TestPaths.fixture("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: fixture)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: fixture) }
        try await player.loadVideo(url: fixture)
        let audio = try XCTUnwrap(engine)
        let pump = RealTimePump(engine: audio)
        player.play()
        pump.start()
        defer { _ = pump.stop() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(6))
        while player.completedLoopCountForTesting < 3 && clock.now < deadline {
            player.presentFrameForTesting()
            try await Task.sleep(for: .milliseconds(5))
        }
        // Let the third loop's start play out before stopping.
        try await Task.sleep(for: .milliseconds(200))
        let output = pump.stop()
        return (longestSilence(in: output), largestRelativeStep(in: output), player.completedLoopCountForTesting)
    }

    /// The audio runs from the loop's end into its start without the gap the
    /// decode loop's reset used to leave, at any output latency, and the
    /// video keeps looping with it.
    func testLoopSeamHasNoGapOrClick() async throws {
        for masterTempo in [false, true] {
            for latency in [0.0, 0.02, 0.15] {
                let result = try await measureLoopSeam(masterTempo: masterTempo, outputLatency: latency)
                print(String(format: "[LoopSeam] masterTempo=%@ latency=%.0fms loops=%d longest silence=%.1fms step=%.3f",
                             masterTempo ? "on" : "off", latency * 1000, result.loops, result.silence * 1000, result.step))
                XCTAssertGreaterThanOrEqual(result.loops, 2)
                XCTAssertLessThan(result.silence, 0.001)
                // A 440 Hz tone changes by at most 6.3% of its peak per sample.
                XCTAssertLessThan(result.step, 0.08)
            }
        }
    }

    /// Frames are picked for the vsync they are shown at, a refresh or so
    /// ahead of the audio rendered so far; the deck still stops at a
    /// non-looping out point only once the audio has reached it.
    @MainActor
    func testANonLoopingOutPointStopsWhenTheAudioReachesIt() async throws {
        let settings = AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        )
        let player = FFmpegInProcessPlayer(loadID: 92, settingsSnapshot: settings)
        defer { player.cleanup() }
        var engine: PCMAudioEngine?
        player.makeOfflineAudioEngineForTesting = { samples in
            let offline = PCMAudioEngine()
            offline.prepareOffline(samples: samples)
            engine = offline
            return offline
        }
        player.isLooping = false
        let fixture = TestPaths.fixture("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: fixture)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: fixture) }
        try await player.loadVideo(url: fixture)
        let audio = try XCTUnwrap(engine)
        player.setPlaybackRange(PlaybackRange(start: 0, end: 0.5))
        let end = CMTimeGetSeconds(player.duration) * 0.5

        let pump = RealTimePump(engine: audio)
        player.play()
        pump.start()
        defer { _ = pump.stop() }
        var heard = 0.0
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while clock.now < deadline {
            if case .stopped = player.state { break }
            heard = audio.currentTime
            // Well ahead of the audio, as a frame for the coming vsync is.
            player.presentFrameForTesting(at: CACurrentMediaTime() + 0.05)
            try await Task.sleep(for: .milliseconds(2))
        }
        guard case .stopped = player.state else { return XCTFail("Expected a stop at the out point") }
        XCTAssertGreaterThan(heard, end - 512 / 44_100 - 0.003, "stopped before the audio reached the out point")
    }
}
