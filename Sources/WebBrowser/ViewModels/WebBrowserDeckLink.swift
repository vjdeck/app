import Combine
import Foundation
import QuartzCore

/// Links a Deck to the Web Browser tab it shows. The Deck's transport drives the tab's video
/// through the tab's own controls (the same ones its playback bar uses), and the tab's state comes
/// back as a `State` the Deck mirrors, so the Deck and the playback bar never disagree.
///
/// The page reports its time rounded to 0.1 s every ~180 ms, with the exact time it read. The
/// Deck's clock and waveform run on that exact time (`WebBrowserDeckClock`); the link's own clock,
/// interpolated from the rounded reports, stands in while a scratch seek waits to be sent.
@MainActor
final class WebBrowserDeckLink {
    struct State: Equatable {
        /// The tab has a `<video>` to control (Canvas mode and pages without video do not).
        var hasVideo = false
        var isSeekable = false
        var isPlaying = false
        var duration: Double = 0
        var isLooping = true
        /// The sustained rate the playback bar's fader set.
        var playbackRate: Double = 1
        /// A held Slow/Fast nudge on the tab, if any.
        var nudgeRate: Double?
        /// The rate Auto Sync runs the video at, while it does.
        var autoSyncRate: Double?
        var volume: Double = 1
        var isMuted = false
        var cuePoint: Double = 0
        var isCueHeld = false
        var hotCues: [Double?] = HotCueSlots.empty
        var markers: [Double] = []
        var playbackRange: PlaybackRange?
        var waveformData: WaveformData?
        var waveformRevision: Int = 0
        var isLoadingWaveform = false
        /// The decoded audio behind `waveformData`, for Auto Sync.
        var referenceAudio: WebBrowserReferenceAudio?
        #if DEBUG
        var waveformDebugSource: String?
        #endif

        static func == (lhs: State, rhs: State) -> Bool {
            let coreEqual =
                lhs.hasVideo == rhs.hasVideo &&
                lhs.isSeekable == rhs.isSeekable &&
                lhs.isPlaying == rhs.isPlaying &&
                lhs.duration == rhs.duration &&
                lhs.isLooping == rhs.isLooping &&
                lhs.playbackRate == rhs.playbackRate &&
                lhs.nudgeRate == rhs.nudgeRate &&
                lhs.autoSyncRate == rhs.autoSyncRate &&
                lhs.volume == rhs.volume &&
                lhs.isMuted == rhs.isMuted &&
                lhs.cuePoint == rhs.cuePoint &&
                lhs.isCueHeld == rhs.isCueHeld &&
                lhs.hotCues == rhs.hotCues &&
                lhs.markers == rhs.markers &&
                lhs.playbackRange == rhs.playbackRange &&
                lhs.waveformRevision == rhs.waveformRevision &&
                lhs.isLoadingWaveform == rhs.isLoadingWaveform &&
                lhs.referenceAudio === rhs.referenceAudio
            #if DEBUG
            return coreEqual && lhs.waveformDebugSource == rhs.waveformDebugSource
            #else
            return coreEqual
            #endif
        }
    }

    /// Seeks sent while scratching or dragging the playhead, at most this often.
    private static let scrubSeekInterval: CFTimeInterval = 1.0 / 30.0
    /// Reports closer than this to the interpolated time ease into it instead of jumping.
    private static let softCorrectionWindow: Double = 0.35
    /// Small backward steps while playing are a new exact time landing a little behind the
    /// carried one, not seeks; the waveform eases over the same steps. Kept short so a loop back
    /// of more than this shows (a playback range under about 0.15 s may not).
    private static let backwardJitterWindow = WebBrowserDeckClock.Smoother.backwardSnapDistance
    /// The page reports only when its time changes, so a buffering stall sends nothing. Past this
    /// long without a report the clock holds instead of running ahead of the stalled video (long
    /// enough for 0.25× playback, whose 0.1 s report steps take 0.4 s).
    private static let maxExtrapolation = WebBrowserDeckClock.maxExtrapolation

    private(set) weak var tab: WebBrowserTab?
    private(set) var state = State()
    /// The video's time for the Deck's waveform, which reads it on its render thread.
    let clock: WebBrowserDeckClock
    private let onChange: (State) -> Void
    private var tabCancellable: AnyCancellable?
    private var isRefreshScheduled = false

    // Clock anchor: the time last reported (or sought to) and when.
    private var anchorTime: Double = 0
    private var anchorUptime: CFTimeInterval = 0
    private var anchorRate: Double = 1
    private var anchorPlaying = false
    private var lastReportedTime: Double?
    private var lastShownTime: Double = 0
    private var rateWallTime: Double = -.infinity
    private var rateMediaTime: Double = 0
    private var rateSampleWallTime: Double?

    // Throttled seeks for scratching and playhead drags.
    private var lastScrubSeekUptime: CFTimeInterval = 0
    private var pendingScrubSeek: Double?
    /// The tab's `seekSerial` when the waiting seek was queued. A seek made on the tab after it
    /// (its ± or seek bar) is newer, and the waiting one is dropped.
    private var pendingScrubSeekSerial = 0
    private var scrubSeekTimer: Timer?

    // Paused Slow/Fast nudges scrub by seeking, since a page cannot play backwards.
    private var nudgeScrubTimer: Timer?
    private var nudgeScrubPosition: Double = 0
    private var nudgeScrubLastUptime: CFTimeInterval = 0

    init(tab: WebBrowserTab, onChange: @escaping (State) -> Void) {
        self.tab = tab
        self.onChange = onChange
        clock = WebBrowserDeckClock(samples: tab.playbackClockStore)
        tab.attachDeckClock(clock)
        // objectWillChange fires before the value changes, so read the tab on the next turn.
        tabCancellable = tab.objectWillChange.sink { [weak self] _ in
            self?.scheduleRefresh()
        }
        refresh()
    }

    func invalidate() {
        tab?.detachDeckClock(clock)
        tabCancellable?.cancel()
        tabCancellable = nil
        stopNudgeScrub()
        scrubSeekTimer?.invalidate()
        scrubSeekTimer = nil
        pendingScrubSeek = nil
    }

    // MARK: - Tab → Deck

    private func scheduleRefresh() {
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isRefreshScheduled = false
            self.refresh()
        }
    }

    func refresh() {
        guard let tab else { return }
        let media = tab.detectedMedia
        let hasVideo = media?.sourceMode == .video
        var next = State()
        next.hasVideo = hasVideo
        next.isSeekable = media?.isSeekable ?? false
        next.isPlaying = hasVideo && (media?.isPlaying ?? false)
        next.duration = next.isSeekable ? (media?.duration ?? 0) : 0
        next.isLooping = tab.isLooping
        next.playbackRate = tab.playbackRate
        next.nudgeRate = tab.isSpeedNudging ? tab.effectivePlaybackRate : nil
        next.autoSyncRate = tab.autoSyncRate
        next.volume = tab.volume
        next.isMuted = tab.isPageMuted
        next.cuePoint = tab.cuePointSeconds
        next.isCueHeld = tab.isCueHeld
        next.hotCues = tab.hotCues
        next.markers = tab.markers
        next.playbackRange = tab.playbackRange
        next.waveformData = hasVideo ? tab.waveformData : nil
        next.waveformRevision = hasVideo ? tab.waveformRevision : 0
        next.isLoadingWaveform = hasVideo && tab.isLoadingWaveform
        next.referenceAudio = hasVideo ? tab.referenceAudio : nil
        #if DEBUG
        next.waveformDebugSource = hasVideo ? tab.waveformDebugSource : nil
        #endif

        if pendingScrubSeek != nil, tab.seekSerial != pendingScrubSeekSerial {
            // Show where the tab's own seek went.
            cancelPendingScrubSeek()
        }
        updateClockAnchor(media: hasVideo ? media : nil, rate: tab.effectivePlaybackRate)
        state = next
        publishClock()

        // Delivered even when unchanged: the Deck also edits its copy directly (hot cues, markers,
        // range) before this refresh runs, and the tab may have been reset back in the meantime.
        onChange(next)
    }

    private func updateClockAnchor(media: WebBrowserDetectedMedia?, rate: Double) {
        guard let media else {
            anchorTime = 0
            anchorUptime = CACurrentMediaTime()
            anchorPlaying = false
            lastReportedTime = nil
            lastShownTime = 0
            return
        }
        let now = CACurrentMediaTime()
        let reported = media.currentTime
        let playingChanged = media.isPlaying != anchorPlaying
        let rateChanged = abs(rate - anchorRate) > 0.0001
        guard reported != lastReportedTime || playingChanged || rateChanged else { return }

        let predicted = interpolatedTime(at: now)
        let reportMoved = reported != lastReportedTime
        lastReportedTime = reported
        // A scratch seek still waiting to be sent is newer than anything the page reports.
        if reportMoved && pendingScrubSeek == nil {
            if anchorPlaying && media.isPlaying && abs(reported - predicted) < Self.softCorrectionWindow {
                // The report lags and is rounded: drift toward it instead of jumping.
                anchorTime = predicted + (reported - predicted) * 0.25
            } else {
                anchorTime = reported
            }
        } else {
            anchorTime = predicted
        }
        anchorUptime = now
        if rateChanged {
            // Where the exact time is now, at the rate until now: the next change goes on from it.
            let wall = Date().timeIntervalSince1970
            let carried = clock.carriedTime(atWallTime: wall)
            rateWallTime = wall
            rateMediaTime = carried?.seconds ?? 0
            rateSampleWallTime = carried?.sampleWallTime
        }
        anchorRate = rate
        anchorPlaying = media.isPlaying
    }

    private func publishClock() {
        clock.update(WebBrowserDeckClock.LinkState(
            hasVideo: state.hasVideo,
            duration: state.duration,
            playbackRange: state.playbackRange,
            anchorTime: anchorTime,
            anchorUptime: anchorUptime,
            rate: anchorRate,
            rateWallTime: rateWallTime,
            rateMediaTime: rateMediaTime,
            rateSampleWallTime: rateSampleWallTime,
            isPlaying: anchorPlaying,
            followsLink: pendingScrubSeek != nil
        ))
    }

    private func interpolatedTime(at now: CFTimeInterval) -> Double {
        guard anchorPlaying else { return anchorTime }
        let elapsed = min(max(0, now - anchorUptime), Self.maxExtrapolation)
        return anchorTime + elapsed * anchorRate
    }

    /// The tab's playback time for the Deck clock; nil without a video. The same time the
    /// waveform draws (see `WebBrowserDeckClock`), so a cue or a scratch starts where it shows.
    func currentTime(at now: CFTimeInterval = CACurrentMediaTime()) -> Double? {
        guard let reading = clock.reading(atUptime: now) else { return nil }
        var time = reading.seconds
        if reading.rate > 0, time < lastShownTime, lastShownTime - time < Self.backwardJitterWindow {
            time = lastShownTime
        }
        lastShownTime = time
        return time
    }

    /// The tab's playback time to the millisecond, for Auto Sync: the clock's reading without
    /// `currentTime(at:)`'s hold on small backward steps; nil until the page sends an exact time.
    func precisePlaybackTime(atWallTime now: Double = Date().timeIntervalSince1970) -> Double? {
        guard tab?.playbackClockSample != nil else { return nil }
        let uptime = CACurrentMediaTime() + (now - Date().timeIntervalSince1970)
        return clock.reading(atUptime: uptime, wallTime: now)?.seconds
    }

    private func jumpClock(to seconds: Double, at now: CFTimeInterval = CACurrentMediaTime()) {
        anchorTime = seconds
        anchorUptime = now
        lastShownTime = seconds
    }

    // MARK: - Deck → Tab

    func seek(toSeconds seconds: Double) {
        cancelPendingScrubSeek()
        jumpClock(to: seconds)
        tab?.seek(to: seconds)
        publishClock()
    }

    /// Seeks for scratching and playhead drags, throttled; the last one always lands.
    func scrubSeek(toSeconds seconds: Double, now: CFTimeInterval = CACurrentMediaTime()) {
        jumpClock(to: seconds, at: now)
        let elapsed = now - lastScrubSeekUptime
        if elapsed >= Self.scrubSeekInterval {
            pendingScrubSeek = nil
            lastScrubSeekUptime = now
            tab?.seek(to: seconds)
            publishClock()
            return
        }
        pendingScrubSeek = seconds
        pendingScrubSeekSerial = tab?.seekSerial ?? 0
        publishClock()
        guard scrubSeekTimer == nil else { return }
        let timer = Timer(timeInterval: Self.scrubSeekInterval - elapsed, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scrubSeekTimer = nil
                self?.flushScrubSeek()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        scrubSeekTimer = timer
    }

    func flushScrubSeek() {
        scrubSeekTimer?.invalidate()
        scrubSeekTimer = nil
        guard let target = pendingScrubSeek else { return }
        pendingScrubSeek = nil
        if tab?.seekSerial == pendingScrubSeekSerial {
            lastScrubSeekUptime = CACurrentMediaTime()
            tab?.seek(to: target)
        }
        publishClock()
    }

    /// Drops a scratch seek still waiting, for a move that puts the video elsewhere (a seek, CUE
    /// going back to the cue point).
    func cancelPendingScrubSeek() {
        scrubSeekTimer?.invalidate()
        scrubSeekTimer = nil
        guard pendingScrubSeek != nil else { return }
        pendingScrubSeek = nil
        publishClock()
    }

    /// Moves a paused video at `rate` seconds per second (negative runs backwards) until stopped.
    func startNudgeScrub(rate: Double, from position: Double) {
        stopNudgeScrub()
        nudgeScrubPosition = position
        nudgeScrubLastUptime = CACurrentMediaTime()
        let timer = Timer(timeInterval: Self.scrubSeekInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                let dt = now - self.nudgeScrubLastUptime
                self.nudgeScrubLastUptime = now
                var lower = 0.0
                var upper = self.state.duration
                if let range = self.state.playbackRange {
                    lower = range.start * self.state.duration
                    upper = range.end * self.state.duration
                }
                let next = max(lower, min(upper, self.nudgeScrubPosition + rate * dt))
                guard next != self.nudgeScrubPosition else { return }
                self.nudgeScrubPosition = next
                self.scrubSeek(toSeconds: next)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        nudgeScrubTimer = timer
    }

    func stopNudgeScrub() {
        guard let timer = nudgeScrubTimer else { return }
        timer.invalidate()
        nudgeScrubTimer = nil
        flushScrubSeek()
    }
}
