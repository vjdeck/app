import QuartzCore
import XCTest

/// A linked web video's waveform reads the video's time on its render thread: the page's exact
/// time carried forward, a seek or scratch the Deck made at once, eased from frame to frame.
final class WebBrowserDeckClockTests: XCTestCase {
    private let samples = WebBrowserPlaybackClockStore()
    private lazy var clock = WebBrowserDeckClock(samples: samples)

    private func linked(_ change: (inout WebBrowserDeckClock.LinkState) -> Void = { _ in }) {
        var state = WebBrowserDeckClock.LinkState()
        state.hasVideo = true
        state.duration = 180
        state.isPlaying = true
        change(&state)
        clock.update(state)
    }

    private func sample(_ time: Double, at wallTime: Double, rate: Double = 1, advancing: Bool = true) {
        samples.set(WebBrowserPlaybackClockSample(mediaTime: time, wallTime: wallTime, rate: rate,
                                                  isAdvancing: advancing))
    }

    private func read(wall: Double, uptime: CFTimeInterval = 0) -> WebBrowserDeckClock.Reading? {
        clock.reading(atUptime: uptime, wallTime: wall)
    }

    func testNothingToReadWithoutAVideo() {
        sample(10, at: 1000)
        XCTAssertNil(read(wall: 1000))
        linked { $0.hasVideo = false }
        XCTAssertNil(read(wall: 1000))
    }

    func testAPlayingVideoMovesOnFromThePagesExactTime() throws {
        linked()
        sample(10, at: 1000)
        let reading = try XCTUnwrap(read(wall: 1000.1))
        XCTAssertEqual(reading.seconds, 10.1, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1)

        let stalled = try XCTUnwrap(read(wall: 1001))
        XCTAssertEqual(stalled.seconds, 10.6, accuracy: 1e-9, "no newer time: the page has stalled")
        XCTAssertEqual(stalled.rate, 0)
    }

    func testARateTheDeckSetsAppliesFromWhenItSetIt() throws {
        linked { $0.rate = 1.2; $0.rateWallTime = 1000.05 }
        sample(10, at: 1000)
        let reading = try XCTUnwrap(read(wall: 1000.15))
        XCTAssertEqual(reading.seconds, 10 + 0.05 + 0.1 * 1.2, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1.2)

        // A sample read after the change carries its own rate.
        sample(10.2, at: 1000.2, rate: 1.2)
        XCTAssertEqual(try XCTUnwrap(read(wall: 1000.3)).seconds, 10.2 + 0.1 * 1.2, accuracy: 1e-9)
    }

    func testRateChangesBetweenTwoSamplesAddUp() throws {
        linked()
        sample(10, at: 1000)
        // A fader drag: the link notes where the time is at each change, as `WebBrowserDeckLink` does.
        var expected = 10.0
        var last = 1000.0
        var lastRate = 1.0
        for (wall, rate) in [(1000.02, 1.1), (1000.04, 1.2), (1000.06, 1.3)] {
            let carried = try XCTUnwrap(clock.carriedTime(atWallTime: wall))
            expected += (wall - last) * lastRate
            XCTAssertEqual(carried.seconds, expected, accuracy: 1e-9)
            linked {
                $0.rate = rate
                $0.rateWallTime = wall
                $0.rateMediaTime = carried.seconds
                $0.rateSampleWallTime = carried.sampleWallTime
            }
            last = wall
            lastRate = rate
        }
        let reading = try XCTUnwrap(read(wall: 1000.1))
        // Spelled out step by step: one long literal sum is too slow for CI's type checker.
        let steps: [Double] = [0.02 * 1.0, 0.02 * 1.1, 0.02 * 1.2, 0.04 * 1.3]
        let total: Double = steps.reduce(10, +)
        XCTAssertEqual(reading.seconds, total, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1.3)
    }

    func testAPausedVideoShowsItsExactTime() throws {
        linked { $0.isPlaying = false; $0.anchorTime = 12.3 }
        sample(12.345, at: 1000, advancing: false)
        XCTAssertEqual(read(wall: 1005), .init(seconds: 12.345, rate: 0))
    }

    func testWhileAScratchSeekWaitsTheLinksClockShows() throws {
        // The page reports an earlier scratch seek after the Deck's next one, still unsent.
        sample(41.9, at: 1000.3, advancing: false)
        linked { $0.isPlaying = false; $0.anchorTime = 42; $0.followsLink = true }
        XCTAssertEqual(read(wall: 1000.4), .init(seconds: 42, rate: 0))

        // Sent: the tab holds its sample at the target.
        sample(42, at: 1000.4, advancing: false)
        linked { $0.isPlaying = false; $0.anchorTime = 42 }
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 42, rate: 0))

        // Scratching a playing video: a waiting seek shows at once too, not eased.
        linked { $0.anchorTime = 41.5; $0.anchorUptime = 100; $0.followsLink = true }
        let scratched = try XCTUnwrap(read(wall: 1000.5, uptime: 100.01))
        XCTAssertEqual(scratched.seconds, 41.51, accuracy: 1e-9)
        XCTAssertEqual(scratched.rate, 0)
    }

    func testWithoutExactTimesTheLinksClockRuns() throws {
        linked { $0.anchorTime = 5; $0.anchorUptime = 100 }
        let reading = try XCTUnwrap(read(wall: 0, uptime: 100.3))
        XCTAssertEqual(reading.seconds, 5.3, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1)
        XCTAssertEqual(read(wall: 0, uptime: 102), .init(seconds: 5.8, rate: 0))
    }

    func testTheTimeStopsAtThePlaybackRangeEndAndTheVideoEnd() {
        linked { $0.playbackRange = PlaybackRange(start: 0.1, end: 0.2) }  // 18–36 s
        sample(35.95, at: 1000)
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 36, rate: 0))

        // Read a little past the end before the page looped: still the end.
        sample(36.2, at: 1000)
        XCTAssertEqual(read(wall: 1000.1), .init(seconds: 36, rate: 0))

        // Paused past the range end: there, up to the video's end.
        sample(100, at: 1000, advancing: false)
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 100, rate: 0))
        linked { $0.playbackRange = nil }
        sample(179.9, at: 1000)
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 180, rate: 0))
    }

    // MARK: Smoother

    func testANewExactTimeBendsTheMotionInsteadOfSteppingIt() {
        var smoother = WebBrowserDeckClock.Smoother()
        let frame = 1.0 / 60
        var shown: [Double] = []
        for i in 0..<60 {
            let t = Double(i) * frame
            // The page's next sample says the video is 20 ms further on than the last one did.
            let reading = 10 + t + (t >= 0.2 ? 0.02 : 0)
            shown.append(smoother.seconds(for: .init(seconds: reading, rate: 1), at: t))
        }
        let steps = zip(shown.dropFirst(), shown).map { $0 - $1 }
        XCTAssertLessThan(steps.max()! - frame, 0.004, "never more than a quarter of the step in a frame")
        XCTAssertGreaterThan(steps.min()!, 0, "always forward")
        XCTAssertEqual(shown.last!, 10 + 59 * frame + 0.02, accuracy: 0.0005, "caught up")
    }

    func testAHeldTimeASeekAndAGapShowAtOnce() {
        var smoother = WebBrowserDeckClock.Smoother()
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10, rate: 1), at: 0), 10)
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10.5, rate: 0), at: 0.016), 10.5, "paused")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10.517, rate: 1), at: 0.033), 10.517, accuracy: 1e-9,
                       "plays on from where it held")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 30, rate: 1), at: 0.05), 30, "a seek")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 29.9, rate: 1), at: 0.066), 29.9, "a short loop back")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 30.1, rate: 1), at: 1), 30.1, "after a gap")
    }

    func testASlowVideoEasedBackHoldsInsteadOfSteppingBack() {
        var smoother = WebBrowserDeckClock.Smoother()
        let frame = 1.0 / 60
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10, rate: 0.5), at: 0), 10)
        // At half speed, a sample 70 ms behind pulls back more than a frame carries on.
        let shown = smoother.seconds(for: .init(seconds: 10 + 0.5 * frame - 0.07, rate: 0.5), at: frame)
        XCTAssertEqual(shown, 10)
    }
}

/// The Deck's link keeps the clock up to date as the tab reports and as the Deck seeks.
@MainActor
final class WebBrowserDeckClockLinkTests: XCTestCase {
    private let capture = WebBrowserCaptureService.shared
    private var browser: WebBrowserViewModel!
    private var tab: WebBrowserTab!
    private var deck: PlayerViewModel!

    override func setUp() async throws {
        browser = WebBrowserViewModel(captureService: capture)
        tab = browser.selectedTab
        tab.pageController = ClockRecordingPageController()
        deck = PlayerViewModel()
    }

    override func tearDown() async throws {
        deck.cleanup()
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        deck = nil
        tab = nil
        browser = nil
    }

    private func report(playing: Bool, time: Double, precise: (time: Double, wallTime: Double, advancing: Bool),
                        seekSerial: Int = 0) {
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
            "isPlaying": playing, "isMuted": false, "volume": tab.volume, "isLooping": tab.isLooping,
            "playbackRate": 1.0, "currentTime": time, "duration": 180.0, "isLive": false,
            "count": 1, "activeIndex": 0, "corsBlocked": false,
            "preciseTime": precise.time, "clockWallMs": precise.wallTime * 1000,
            "clockAdvancing": precise.advancing, "seekSerial": seekSerial,
        ], for: tab.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    private func reading() -> WebBrowserDeckClock.Reading? {
        deck.browserVideoClock()?.reading(atUptime: CACurrentMediaTime())
    }

    func testAScratchSeekTheTabHasNotBeenSentShowsOverThePagesEarlierTime() throws {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: false, time: 31.0, precise: (31.0, Date().timeIntervalSince1970, false))
        let link = WebBrowserDeckLink(tab: tab) { _ in }
        defer { link.invalidate() }
        let now = CACurrentMediaTime()
        link.scrubSeek(toSeconds: 40, now: now)
        link.scrubSeek(toSeconds: 41, now: now)  // within the throttle: waits
        // The page's report of the first seek arrives after the second.
        tab.recordPlaybackClockSample(
            WebBrowserPlaybackClockSample(mediaTime: 40, wallTime: Date().timeIntervalSince1970, rate: 1, isAdvancing: false),
            seekSerial: 1_000, mediaSrc: "")
        // So does the tab's change for the first seek (its time is now 40).
        link.refresh()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 41)
        link.flushScrubSeek()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 41)
    }

    func testTheLinkedVideosClockFollowsTheTabAndTheDeck() throws {
        XCTAssertNil(deck.browserVideoClock())
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        XCTAssertNil(reading(), "no video yet")

        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 31.007, accuracy: 1e-9)
        XCTAssertEqual(deck.currentTimeSeconds, 31.007, accuracy: 1e-6, "the Deck clock shows the same time")

        // Paused there, CUE sets the cue where the waveform shows the playhead.
        tab.cuePress()
        tab.cueRelease()
        XCTAssertEqual(tab.cuePointSeconds, 31.007, accuracy: 1e-9)

        // Right after a paused scratch, CUE takes its last position even if not sent yet.
        deck.scratchSeek(toNormalized: 0.2)
        deck.scratchSeek(toNormalized: 0.21)
        deck.cuePress()
        deck.cueRelease()
        XCTAssertEqual(tab.cuePointSeconds, 37.8, accuracy: 1e-9)

        XCTAssertTrue(deck.seek(toNormalized: 0.5))
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 90, accuracy: 1e-9, "a seek shows at once")

        let before = Date().timeIntervalSince1970
        // The page has run the seek (its serial is at least the Deck's) and plays on from there.
        report(playing: true, time: 90.0, precise: (90.0, before, true), seekSerial: 1_000)
        let playing = try XCTUnwrap(reading())
        let after = Date().timeIntervalSince1970
        XCTAssertGreaterThanOrEqual(playing.seconds, 90)
        XCTAssertLessThanOrEqual(playing.seconds, 90 + (after - before) + 0.001)
        XCTAssertEqual(playing.rate, 1)

        deck.disconnectBrowserInput()
        XCTAssertNil(deck.browserVideoClock())
    }

    func testThePlaybackBarCuesAndStepsFromTheExactTime() throws {
        // Paused at an exact time the rounded report misses.
        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        tab.setCuePointHere()
        XCTAssertEqual(tab.cuePointSeconds, 31.007, accuracy: 1e-9)
        tab.seekBy(-5)
        XCTAssertEqual(try XCTUnwrap(tab.exactCurrentTime()), 26.007, accuracy: 1e-9)
        // A second step goes on from the first one's target, before the page reports it.
        tab.seekBy(-5)
        XCTAssertEqual(try XCTUnwrap(tab.exactCurrentTime()), 21.007, accuracy: 1e-9)

        // Playing: the rounded report lags; the exact time runs on from when the page read it.
        let read = Date().timeIntervalSince1970 - 0.15
        report(playing: true, time: 39.9, precise: (40.0, read, true), seekSerial: 1_000)
        tab.setCuePointHere()
        let elapsed = Date().timeIntervalSince1970 - read
        XCTAssertGreaterThanOrEqual(tab.cuePointSeconds, 40.15)
        XCTAssertLessThanOrEqual(tab.cuePointSeconds, 40 + elapsed)

        // Looping a range: not past its end, where the page has looped or stopped the video.
        tab.setPlaybackRange(PlaybackRange(start: 0.1, end: 0.2))  // 18–36 s
        report(playing: true, time: 35.9, precise: (35.95, Date().timeIntervalSince1970 - 0.3, true), seekSerial: 1_000)
        tab.setCuePointHere()
        XCTAssertEqual(tab.cuePointSeconds, 36, accuracy: 1e-9)
    }

    func testALinkedTabReadsTheDecksClock() throws {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        let clock = try XCTUnwrap(deck.browserVideoClock())
        XCTAssertTrue(tab.deckClocks.count == 1 && tab.deckClocks[0] === clock)

        // A second Deck's clock knows of its scratch seek still waiting; the tab's samples do not.
        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        let link = WebBrowserDeckLink(tab: tab) { _ in }
        XCTAssertEqual(tab.deckClocks.count, 2)
        let now = CACurrentMediaTime()
        link.scrubSeek(toSeconds: 40, now: now)
        link.scrubSeek(toSeconds: 41, now: now)  // within the throttle: waits
        XCTAssertEqual(tab.exactCurrentTime(), 41)

        // That Deck lets go: the first Deck's clock stays, until it lets go too.
        link.invalidate()
        XCTAssertTrue(tab.deckClocks.count == 1 && tab.deckClocks[0] === clock)
        deck.disconnectBrowserInput()
        XCTAssertTrue(tab.deckClocks.isEmpty)
    }

    func testASeekOnTheTabWinsOverAScratchSeekStillWaiting() throws {
        report(playing: false, time: 31.0, precise: (31.0, Date().timeIntervalSince1970, false))
        let link = WebBrowserDeckLink(tab: tab) { _ in }
        defer { link.invalidate() }
        let now = CACurrentMediaTime()
        link.scrubSeek(toSeconds: 40, now: now)
        link.scrubSeek(toSeconds: 41, now: now)  // within the throttle: waits

        // The playback bar's + steps on from where the scratch was going. The link reads the
        // tab before the throttle's timer fires, and shows the step.
        tab.seekBy(5)
        link.refresh()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 46)
        link.flushScrubSeek()
        XCTAssertEqual(tab.detectedMedia?.currentTime, 46, "the waiting scratch seek is not sent")

        // The timer can also fire first.
        link.scrubSeek(toSeconds: 50, now: now)  // still within the throttle: waits
        tab.seekBy(5)
        link.flushScrubSeek()
        XCTAssertEqual(tab.detectedMedia?.currentTime, 55, "the waiting scratch seek is not sent")
        link.refresh()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 55)
    }
}

private final class ClockRecordingPageController: WebBrowserPageController {
    func loadURLString(_ urlString: String) {}
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    func evaluateJavaScript(_ script: String) {}
    func setAudioMuted(_ muted: Bool) {}
    func updateMirrorSize(width: Int, height: Int) {}
    func close() {}
}
