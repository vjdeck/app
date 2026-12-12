import Combine
import CoreGraphics
import Foundation
import QuartzCore

/// Represents a single browser tab with its own navigation history, media state,
/// Deck-style playback controls, source mode (`Video` / `Canvas`), mute override,
/// and live Chromium (CEF) page controller.
@MainActor
final class WebBrowserTab: Identifiable, ObservableObject {
    static let minPlaybackRate: Double = 0.25
    static let maxPlaybackRate: Double = 2.0
    static let defaultPlaybackRate: Double = 1.0

    /// Piecewise-linear mapping that places `1.00×` dead-center (`0.5`) on the fader:
    /// `[0.0, 0.5] -> [0.25×, 1.00×]`, `[0.5, 1.0] -> [1.00×, 2.00×]`.
    static func rate(forNormalizedFader position: Double) -> Double {
        let p = max(0, min(1, position))
        if p <= 0.5 {
            return minPlaybackRate + (p / 0.5) * (defaultPlaybackRate - minPlaybackRate)
        } else {
            return defaultPlaybackRate + ((p - 0.5) / 0.5) * (maxPlaybackRate - defaultPlaybackRate)
        }
    }

    /// The fader's rate as set by a drag or a MIDI fader: it snaps to `1.00×` around the center
    /// detent and moves in 0.05 steps elsewhere.
    static func snappedRate(forNormalizedFader position: Double) -> Double {
        if abs(position - 0.5) < 0.035 { return defaultPlaybackRate }
        return (rate(forNormalizedFader: position) * 20).rounded() / 20
    }

    static func normalizedFader(forRate rate: Double) -> Double {
        let r = max(minPlaybackRate, min(maxPlaybackRate, rate))
        if r <= defaultPlaybackRate {
            return 0.5 * (r - minPlaybackRate) / (defaultPlaybackRate - minPlaybackRate)
        } else {
            return 0.5 + 0.5 * (r - defaultPlaybackRate) / (maxPlaybackRate - defaultPlaybackRate)
        }
    }

    let id: UUID
    @Published var urlText: String
    /// The address the tab has loaded or is loading; unlike `urlText`, never an unsubmitted draft.
    @Published var committedAddress: String
    @Published var currentURL: URL?
    @Published var title: String
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var estimatedProgress: Double = 0
    @Published var navigationError: String?
    /// Records this tab's visits in Web Browser history; nil when history is not recorded.
    var visitRecorder: WebBrowserHistoryTabRecorder?
    @Published var detectedMedia: WebBrowserDetectedMedia?
    @Published var detectedSources: [WebBrowserDetectedSourceItem] = []
    /// Whether the multi-source hover preview atlas is currently open for this tab.
    private(set) var isPreviewAtlasActive = false
    /// Expected pixel size of the current preview atlas layout, so Metal never samples an atlas
    /// painted for a different grid geometry.
    private(set) var expectedPreviewAtlasPixelSize: CGSize = .zero
    /// The page is playing sound (unmuted media or WebAudio), as reported by the tracker script.
    var isAudible = false {
        didSet {
            guard isAudible != oldValue else { return }
            if isAudible {
                showAudioIndicator()
            } else {
                holdAudioIndicator()
            }
        }
    }
    /// Drives the tab's speaker icon: on as soon as the page is audible, off only after
    /// `audioIndicatorHold` of silence, so short gaps (buffering, or the moment between unmuting and
    /// the page's next report) don't make the icon blink.
    @Published private(set) var showsAudioIndicator = false
    @Published var isPageMuted = false
    @Published var volume: Double = 1.0
    @Published var isLooping = true
    @Published var playbackRate: Double = 1.0
    @Published private(set) var activeNudgeRate: Double?
    /// Set by Auto Sync on a Deck routed here while it runs. It drives the video instead of the
    /// fader's `playbackRate`, which is kept for when sync stops; a held nudge still wins.
    @Published private(set) var autoSyncRate: Double?
    /// The page's latest exact time (see `WebBrowserPlaybackClockSample`). Not published: the
    /// rounded `detectedMedia.currentTime` already reports progress.
    private(set) var playbackClockSample: WebBrowserPlaybackClockSample? {
        didSet { playbackClockStore.set(playbackClockSample) }
    }
    /// The source (`mediaSrc`) `playbackClockSample` belongs to.
    private var playbackClockSource: String?
    /// `playbackClockSample` for a linked Deck's waveform, which reads it on its render thread.
    nonisolated let playbackClockStore = WebBrowserPlaybackClockStore()
    /// The clocks of the Decks linked to this tab, which know what the tab does not: the Decks'
    /// rate changes since the page's last exact time, and a scratch seek still waiting.
    private let linkedDeckClocks = NSHashTable<WebBrowserDeckClock>.weakObjects()
    var deckClocks: [WebBrowserDeckClock] { linkedDeckClocks.allObjects }

    func attachDeckClock(_ clock: WebBrowserDeckClock) {
        linkedDeckClocks.add(clock)
    }

    func detachDeckClock(_ clock: WebBrowserDeckClock) {
        linkedDeckClocks.remove(clock)
    }
    @Published var cuePointSeconds: Double = 0 {
        didSet { if cuePointSeconds != oldValue { saveCueState() } }
    }
    @Published var isCueHeld = false
    @Published var sourceMode: WebBrowserSourceMode = .video
    /// Hot cues, markers and playback range a Deck routed to this tab sets on its video
    /// (normalized 0–1). Kept on the tab so every Deck showing it shares them; cleared when the
    /// tab moves to another video. Saved with the cue point per video (`identifyVideoForCues`).
    @Published var hotCues: [Double?] = HotCueSlots.empty {
        didSet { if hotCues != oldValue { saveCueState() } }
    }
    @Published var markers: [Double] = [] {
        didSet { if markers != oldValue { saveCueState() } }
    }
    @Published private(set) var playbackRange: PlaybackRange?
    /// Waveform analyzed for <=10-minute routed web videos. The service also saves it to disk.
    @Published var waveformData: WaveformData? {
        didSet {
            if oldValue != nil || waveformData != nil {
                waveformRevision &+= 1
            }
        }
    }
    @Published private(set) var waveformRevision: Int = 0
    @Published var isLoadingWaveform: Bool = false
    /// The decoded audio `waveformData` was drawn from, for a routed Deck's Auto Sync. In RAM only;
    /// nil until it is decoded (a cached waveform can show first) or when it could not be.
    @Published private(set) var referenceAudio: WebBrowserReferenceAudio?
    #if DEBUG
    @Published var waveformDebugSource: String?
    #endif

    private(set) var isCuePreviewing = false
    private var lastNonZeroVolume: Double = 1.0
    private var audioIndicatorOffTask: Task<Void, Never>?
    /// How long the speaker icon outlasts the sound (tests shorten it).
    var audioIndicatorHold: Duration = .milliseconds(1500)
    /// Sound would play if the tab's mute were lifted (tracker report), so unmuting can show the
    /// speaker before the page's next report.
    var isAudibleIfUnmuted = false
    /// A text field in the page has focus (tracker report): keyboard mappings let keys through.
    var isEditingText = false
    private var lastSeekTargetTime: Double?
    private var lastSeekUptimeNs: UInt64 = 0
    /// Numbers each seek sent to the page, which echoes the latest one with its exact times.
    private(set) var seekSerial = 0
    /// A seek whose exact times have not come back yet; older ones are set aside until then.
    private var pendingClockSeek: (serial: Int, uptimeNs: UInt64)?
    private var lastRateEditUptimeNs: UInt64 = 0
    private var lastVolumeEditUptimeNs: UInt64 = 0
    private var lastCaptureGeometry: (width: Int, height: Int, hasSource: Bool, corsBlocked: Bool)?
    private(set) var observedManifests: [WebBrowserObservedManifest] = []
    /// Bilibili play-info JSON seen since the current document loaded. Unlike manifests it survives
    /// SPA navigations: the player fetches the next video's play-info ahead of time and reuses it
    /// once the address changes, so each entry is matched to the page when an analysis starts.
    private(set) var observedPlayInfos: [WebBrowserObservedPlayInfo] = []
    /// Bumped by each recorded manifest or play-info for the current page; 0 while there are none.
    private var manifestVersion: Int = 0
    private var activeRequestManifestVersion: Int = 0
    private var waveformTask: Task<Void, Never>?
    private var waveformGeneration: Int = 0
    private var activeWaveformBaseKey: String?
    private var activeWaveformDuration: Double = 0
    private var lastAttemptedWaveformBaseKey: String?
    private var lastAttemptedWaveformDuration: Double = 0
    /// Where the cue state is saved. `cueIdentity` is the video the tab's cue state belongs to
    /// (nil until one is identified); `cueStoreKey` is nil while edits are not saved.
    private var cueStore: WebBrowserVideoStore?
    private var cueIdentity: WebBrowserVideoIdentity?
    private var cueStoreKey: String?
    private var isRestoringCueState = false
    /// Edits made while none could be saved (an ad, several videos the tab cannot tell apart, the
    /// outgoing video after an address change, or before a video was named). They are not the
    /// named video's, so naming a video replaces them with its saved state.
    private var hasUnsavedCueEdits = false
    /// The video shown when the address moved to another one. A SPA player keeps reporting it
    /// for a moment, paired with the new address, so those reports name nothing and start no
    /// waveform analysis.
    private var outgoingMedia: (mediaSrc: String, duration: Double, untilNs: UInt64)?
    private static let outgoingMediaHoldNs: UInt64 = 3_000_000_000

    private static let maxObservedManifests = 16
    private static let maxObservedPlayInfos = 12
    private static let waveformDurationMatchTolerance: Double = 2.0

    private static let localEditGraceNs: UInt64 = 350_000_000
    private static let clockSeekGraceNs: UInt64 = 1_500_000_000

    weak var pageController: (any WebBrowserPageController)?

    var hasVideo: Bool {
        detectedMedia?.sourceMode == .video
    }

    /// The live rate currently applied to the video: a held nudge, else Auto Sync's rate, else the
    /// sustained fader rate.
    var effectivePlaybackRate: Double {
        activeNudgeRate ?? autoSyncRate ?? playbackRate
    }

    var isSpeedNudging: Bool {
        activeNudgeRate != nil
    }

    init(
        id: UUID = UUID(),
        initialURLString: String = WebBrowserURLResolver.homeURL.absoluteString,
        title: String = "New Tab"
    ) {
        self.id = id
        self.urlText = initialURLString
        self.committedAddress = initialURLString
        self.title = title
    }

    func shouldNotifyCaptureService(width: Int, height: Int, hasSource: Bool, corsBlocked: Bool) -> Bool {
        let next = (width: width, height: height, hasSource: hasSource, corsBlocked: corsBlocked)
        if let prev = lastCaptureGeometry,
           prev.width == next.width,
           prev.height == next.height,
           prev.hasSource == next.hasSource,
           prev.corsBlocked == next.corsBlocked {
            return false
        }
        lastCaptureGeometry = next
        return true
    }

    func resetCaptureGeometryCache() {
        lastCaptureGeometry = nil
    }

    func load(url: URL) {
        navigationError = nil
        urlText = url.absoluteString
        committedAddress = url.absoluteString
        pageController?.loadURLString(url.absoluteString)
    }

    func goBack() { pageController?.goBack() }
    func goForward() { pageController?.goForward() }

    func reloadOrStop() {
        guard let pageController else { return }
        if isLoading {
            pageController.stopLoading()
        } else if currentURL != nil {
            navigationError = nil
            pageController.reload()
        } else if let url = WebBrowserURLResolver.resolve(urlText) {
            load(url: url)
        }
    }

    func togglePlayPause() {
        if isCueHeld {
            isCueHeld = false
            if isCuePreviewing {
                // CUE + Play during a held preview commits playback: releasing CUE no longer snaps
                // back (standard DJ deck behavior).
                isCuePreviewing = false
                return
            }
            // CUE was pressed while playing (now paused at the cue point): Play resumes playback.
        }
        pageController?.evaluateJavaScript("window.__vjdeckTogglePlayPause && window.__vjdeckTogglePlayPause();")
    }

    /// Plays or pauses the video outright (Deck hot cues and Stop need a state, not a toggle).
    func setPlaying(_ playing: Bool) {
        if isCueHeld {
            isCueHeld = false
            isCuePreviewing = false
        }
        let jsBool = playing ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetPlaying && window.__vjdeckSetPlaying(\(jsBool));")
    }

    /// Limits playback to `range` of the video: it starts at the in point and ends, or loops, at
    /// the out point. Enforced in the page, frame by frame.
    func setPlaybackRange(_ range: PlaybackRange?) {
        guard range != playbackRange else { return }
        playbackRange = range
        applyPlaybackRange()
        saveCueState()
    }

    private func applyPlaybackRange() {
        let args = playbackRange.map { "\($0.start), \($0.end)" } ?? "null, null"
        pageController?.evaluateJavaScript("window.__vjdeckSetPlaybackRange && window.__vjdeckSetPlaybackRange(\(args));")
    }

    func seek(to seconds: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(media.duration, seconds))
        lastSeekTargetTime = clamped
        lastSeekUptimeNs = DispatchTime.now().uptimeNanoseconds
        seekSerial &+= 1
        pendingClockSeek = (seekSerial, lastSeekUptimeNs)
        detectedMedia = media.withCurrentTime(clamped)
        // Held at the target until the page reports it playing from there.
        playbackClockSource = media.mediaSrc
        playbackClockSample = WebBrowserPlaybackClockSample(
            mediaTime: clamped,
            wallTime: Date().timeIntervalSince1970,
            rate: effectivePlaybackRate,
            isAdvancing: false
        )
        pageController?.evaluateJavaScript("window.__vjdeckSeek && window.__vjdeckSeek(\(clamped), \(seekSerial));")
    }

    func seek(toNormalized normalized: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(1, normalized))
        seek(to: clamped * media.duration)
    }

    func seekBy(_ deltaSeconds: Double) {
        guard detectedMedia?.isSeekable == true, let position = exactCurrentTime() else { return }
        seek(to: position + deltaSeconds)
    }

    /// The video's time now to the millisecond, where a linked Deck's waveform shows it: the
    /// page's exact time carried forward (no further than the range end while it plays), else
    /// its rounded report. Nil without a video source.
    func exactCurrentTime() -> Double? {
        guard let media = detectedMedia, media.sourceMode == .video else { return nil }
        // A Deck scratching the video knows where it is going; any other linked Deck reads the same.
        let clocks = deckClocks
        if let clock = clocks.first(where: \.followsLink) ?? clocks.first,
           let reading = clock.reading(atUptime: CACurrentMediaTime()) {
            return reading.seconds
        }
        let sample = playbackClockSample
        let time = sample?.mediaTime(atWallTime: Date().timeIntervalSince1970) ?? media.currentTime
        let limit = WebBrowserDeckClock.limit(
            from: sample?.mediaTime ?? media.currentTime,
            playing: sample?.isAdvancing ?? media.isPlaying,
            duration: media.duration,
            range: playbackRange
        )
        return max(0, limit.map { min($0, time) } ?? time)
    }

    func toggleLoop() {
        setLoop(!isLooping)
    }

    func setLoop(_ enabled: Bool) {
        isLooping = enabled
        let jsBool = enabled ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetLoop && window.__vjdeckSetLoop(\(jsBool));")
    }

    func applyLoopOverrideIfNeeded() {
        let jsBool = isLooping ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetLoop && window.__vjdeckSetLoop(\(jsBool));")
    }

    func setMuted(_ muted: Bool) {
        if !muted && isPageMuted {
            noteUnmuted()
        }
        isPageMuted = muted
        pageController?.setAudioMuted(muted)
        let jsBool = muted ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(\(jsBool));")
    }

    /// Toggles mute intelligently: if unmuting from 0% volume, restores the last non-zero volume.
    func toggleMute() {
        if isPageMuted || volume <= 0.001 {
            if volume <= 0.001 {
                let restored = max(0.05, min(1.0, lastNonZeroVolume))
                setVolume(restored)
            } else {
                setMuted(false)
            }
        } else {
            setMuted(true)
        }
    }

    func setVolume(_ value: Double) {
        let clamped = max(0, min(1, value))
        if clamped > 0.01 {
            lastNonZeroVolume = clamped
        }
        let willUnmute = clamped > 0.001 && isPageMuted
        guard abs(clamped - volume) >= 0.004 || willUnmute else { return }
        if willUnmute {
            noteUnmuted()
        }
        volume = clamped
        if willUnmute {
            isPageMuted = false
            pageController?.setAudioMuted(false)
        }
        lastVolumeEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        pageController?.evaluateJavaScript("window.__vjdeckSetVolume && window.__vjdeckSetVolume(\(clamped));")
    }

    /// Navigation: the old page's sound is gone, so the icon goes without the hold.
    func clearAudioIndicator() {
        isAudible = false
        audioIndicatorOffTask?.cancel()
        audioIndicatorOffTask = nil
        isAudibleIfUnmuted = false
        showsAudioIndicator = false
    }

    private func showAudioIndicator() {
        audioIndicatorOffTask?.cancel()
        audioIndicatorOffTask = nil
        if !showsAudioIndicator {
            showsAudioIndicator = true
        }
    }

    private func holdAudioIndicator() {
        audioIndicatorOffTask?.cancel()
        let hold = audioIndicatorHold
        audioIndicatorOffTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: hold)
            guard let self, !Task.isCancelled, !self.isAudible else { return }
            self.audioIndicatorOffTask = nil
            self.showsAudioIndicator = false
        }
    }

    /// The page reports sound only on its next update, so a tab with sound gets its speaker back
    /// immediately instead of blinking out between the muted and audible icons.
    private func noteUnmuted() {
        guard isAudibleIfUnmuted else { return }
        showAudioIndicator()
        if !isAudible {
            holdAudioIndicator()
        }
    }

    func applyMuteOverrideIfNeeded() {
        pageController?.setAudioMuted(isPageMuted)
        guard isPageMuted else { return }
        pageController?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(true);")
    }

    func applySourceMode() {
        let modeStr = sourceMode.rawValue
        pageController?.evaluateJavaScript("window.__vjdeckSetSourceMode && window.__vjdeckSetSourceMode('\(modeStr)');")
    }

    /// A Deck shows this tab. In Canvas mode the page then keeps drawing while the window is
    /// unfocused (the tracker holds back the window's blur from it).
    private(set) var isRoutedToDeck = false

    func setRoutedToDeck(_ routed: Bool) {
        guard routed != isRoutedToDeck else { return }
        isRoutedToDeck = routed
        applyDeckOutputState()
    }

    func applyDeckOutputState() {
        pageController?.evaluateJavaScript(
            "window.__vjdeckSetDeckOutput && window.__vjdeckSetDeckOutput(\(isRoutedToDeck));"
        )
    }

    func setPlaybackRate(_ rate: Double) {
        let clamped = max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        guard abs(clamped - playbackRate) >= 0.001 else { return }
        playbackRate = clamped
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        guard activeNudgeRate == nil, autoSyncRate == nil else { return }
        applyPlaybackRateToWebView(clamped)
    }

    /// Hands the video's rate to Auto Sync (nil hands it back to the fader's `playbackRate`).
    func setAutoSyncRate(_ rate: Double?) {
        let next = rate.flatMap { rate -> Double? in
            guard rate.isFinite, rate > 0 else { return nil }
            return max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        }
        guard next != autoSyncRate else { return }
        autoSyncRate = next
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        guard activeNudgeRate == nil else { return }
        applyPlaybackRateToWebView(next ?? playbackRate)
    }

    func resetPlaybackRate() {
        setPlaybackRate(Self.defaultPlaybackRate)
    }

    /// Temporarily overrides `<video>.playbackRate` while a fixed-speed Slow/Fast
    /// button is held down, matching VJDeck's Deck nudge behavior.
    func beginSpeedNudge(_ rate: Double) {
        let clamped = max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        activeNudgeRate = clamped
        applyPlaybackRateToWebView(clamped)
    }

    /// Releases the momentary speed nudge and immediately restores the sustained `playbackRate`.
    func endSpeedNudge() {
        guard activeNudgeRate != nil else { return }
        activeNudgeRate = nil
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        applyPlaybackRateToWebView(autoSyncRate ?? playbackRate)
    }

    func clearActiveSpeedNudge() {
        activeNudgeRate = nil
    }

    /// The tab moved to another video: its cue, hot cues, markers and range belonged to the old one.
    /// They stay saved for it; the next video's are restored once it is identified.
    func resetCueState() {
        cueIdentity = nil
        cueStoreKey = nil
        outgoingMedia = nil
        isCueHeld = false
        isCuePreviewing = false
        lastSeekTargetTime = nil
        lastSeekUptimeNs = 0
        clearPlaybackClockSample()
        clearCuePositionsWithoutSaving()
    }

    /// The saved cues were cleared (Settings › Browser): the tab's copy goes too, so the next edit
    /// does not write them back. The video stays named, so that edit is saved.
    func discardSavedCueState() {
        clearCuePositionsWithoutSaving()
    }

    /// After `resetCueState()` for an address change: reports of `media` (same source and length)
    /// still describe the outgoing video for up to a few seconds.
    func holdCueIdentity(whileReporting media: WebBrowserDetectedMedia?,
                         nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard let media, media.isSeekable else { return }
        outgoingMedia = (media.mediaSrc, media.duration, nowNs + Self.outgoingMediaHoldNs)
    }

    /// Whether `media` is still the outgoing video of the last address change (see `outgoingMedia`).
    private func isOutgoingMedia(_ media: WebBrowserDetectedMedia, nowNs: UInt64) -> Bool {
        guard let outgoing = outgoingMedia else { return false }
        if media.mediaSrc == outgoing.mediaSrc, abs(media.duration - outgoing.duration) < 0.5,
           nowNs < outgoing.untilNs {
            return true
        }
        outgoingMedia = nil
        return false
    }

    private func clearCuePositionsWithoutSaving() {
        isRestoringCueState = true
        clearCuePositions()
        isRestoringCueState = false
        hasUnsavedCueEdits = false
    }

    private func clearCuePositions() {
        cuePointSeconds = 0
        if hotCues.contains(where: { $0 != nil }) { hotCues = HotCueSlots.empty }
        if !markers.isEmpty { markers = [] }
        // A same-document (SPA) navigation keeps the page script, so clear its range too.
        setPlaybackRange(nil)
    }

    /// Names the video now playing for its saved cue state (`WebBrowserVideoIdentity`); edits are
    /// saved from then on. A newly named video gets its saved cue point, hot cues, markers and
    /// range, or starts empty: the tab's cues belonged to another video (and stay saved there) or
    /// were edited while none could be saved (`hasUnsavedCueEdits`). A page whose videos cannot be
    /// told apart stops saving, but the cues still belong to the video named last.
    func identifyVideoForCues(
        pageURL: URL?,
        store: WebBrowserVideoStore?,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        guard let store, let pageURL, let media = detectedMedia, media.isSeekable, !media.isAdPlaying else {
            return
        }
        if isOutgoingMedia(media, nowNs: nowNs) { return }
        guard let identity = WebBrowserVideoIdentity(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            duration: media.duration,
            sourceCount: media.sourceCount
        ) else {
            cueStoreKey = nil
            return
        }
        if store === cueStore, let current = cueIdentity, identity.isSameVideo(as: current) {
            // Named again after an ad or a stretch it could not be named: save again, and drop
            // the edits made meanwhile, which were not this video's.
            guard cueStoreKey == nil || hasUnsavedCueEdits else { return }
            let saved = store.cues(forKeys: identity.lookupKeys, duration: media.duration)
            cueStoreKey = saved?.key ?? cueStoreKey ?? identity.storageKey
            if hasUnsavedCueEdits { applySavedCues(saved?.cues, duration: media.duration) }
            return
        }
        let replacesNamedVideo = cueIdentity != nil
        cueStore = store
        cueIdentity = identity
        let saved = store.cues(forKeys: identity.lookupKeys, duration: media.duration)
        cueStoreKey = saved?.key ?? identity.storageKey
        guard saved != nil || replacesNamedVideo || hasUnsavedCueEdits else { return }
        applySavedCues(saved?.cues, duration: media.duration)
    }

    /// Replaces the tab's cue state with `saved`, or clears it, without saving it again.
    private func applySavedCues(_ saved: WebBrowserVideoStore.Cues?, duration: Double) {
        isRestoringCueState = true
        defer {
            isRestoringCueState = false
            hasUnsavedCueEdits = false
        }
        guard let saved else {
            clearCuePositions()
            return
        }
        cuePointSeconds = max(0, min(duration, saved.cuePointSeconds))
        hotCues = saved.hotCues
        markers = saved.markers
        setPlaybackRange(saved.playbackRange)
    }

    private func saveCueState() {
        guard !isRestoringCueState else { return }
        // During an ad the video's time and length are the ad's.
        guard detectedMedia?.isAdPlaying != true, let cueStore, let cueStoreKey, let cueIdentity else {
            hasUnsavedCueEdits = true
            return
        }
        cueStore.saveCues(
            WebBrowserVideoStore.Cues(
                duration: cueIdentity.duration,
                cuePointSeconds: cuePointSeconds,
                hotCues: hotCues,
                markers: markers,
                playbackRange: playbackRange
            ),
            forKey: cueStoreKey
        )
    }

    func shouldAcceptTelemetryRate(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        // The video then runs at a rate that is not the fader's.
        guard !isSpeedNudging, autoSyncRate == nil else { return false }
        return nowNs < lastRateEditUptimeNs || (nowNs - lastRateEditUptimeNs) >= Self.localEditGraceNs
    }

    func shouldAcceptTelemetryVolume(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        nowNs < lastVolumeEditUptimeNs || (nowNs - lastVolumeEditUptimeNs) >= Self.localEditGraceNs
    }

    /// Keeps the page's exact time, unless it predates the latest seek made here: the page echoes
    /// the serial of the last seek it ran (`seekSerial`). A seek the page never ran (no video, an
    /// old script, a reload) stops holding samples back after `clockSeekGraceNs`.
    func recordPlaybackClockSample(
        _ sample: WebBrowserPlaybackClockSample,
        seekSerial reportedSerial: Int?,
        mediaSrc: String,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        if let pending = pendingClockSeek {
            let echoed = reportedSerial.map { $0 >= pending.serial } ?? false
            guard echoed || !isClockSeekWaiting(nowNs: nowNs) else { return }
            pendingClockSeek = nil
        }
        playbackClockSource = mediaSrc
        playbackClockSample = sample
    }

    /// A seek made here still holds the exact time at its target: not yet echoed by the page, and
    /// not past `clockSeekGraceNs` (a seek the page never ran).
    private func isClockSeekWaiting(nowNs: UInt64) -> Bool {
        guard let pending = pendingClockSeek else { return false }
        return nowNs < pending.uptimeNs || nowNs - pending.uptimeNs < Self.clockSeekGraceNs
    }

    /// A video report without an exact time (a held video loading its source). From another
    /// source than the last exact time's, that time no longer describes the video, once no seek
    /// made here holds it. The same source reloading keeps it, though it may report 0 until it has
    /// its position back; stopped (loading a source stops it), it holds where it had run to.
    func noteReportWithoutExactTime(
        mediaSrc: String,
        isPlaying: Bool,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        guard playbackClockSample != nil else { return }
        if mediaSrc != playbackClockSource, !isClockSeekWaiting(nowNs: nowNs) {
            playbackClockSample = nil
            playbackClockSource = nil
        } else if !isPlaying {
            stopPlaybackClockSample()
        }
    }

    /// The video stopped without a new exact time: the last one, if it ran on, holds where it had
    /// run to.
    func stopPlaybackClockSample(atWallTime now: Double = Date().timeIntervalSince1970) {
        guard let last = playbackClockSample, last.isAdvancing else { return }
        playbackClockSample = WebBrowserPlaybackClockSample(
            mediaTime: last.mediaTime(atWallTime: now),
            wallTime: now,
            rate: last.rate,
            isAdvancing: false
        )
    }

    /// The page no longer shows that video (or none): its exact time and any seek still waiting
    /// for one belong to it. A new document's script also restarts its seek serial at 0.
    func clearPlaybackClockSample() {
        playbackClockSample = nil
        playbackClockSource = nil
        pendingClockSeek = nil
    }

    func resolvedTelemetryCurrentTime(_ reportedTime: Double, nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Double {
        guard let target = lastSeekTargetTime else { return reportedTime }
        if nowNs >= lastSeekUptimeNs && (nowNs - lastSeekUptimeNs) < Self.localEditGraceNs {
            if abs(reportedTime - target) <= 1.2 {
                lastSeekTargetTime = nil
                return reportedTime
            }
            return target
        }
        lastSeekTargetTime = nil
        return reportedTime
    }

    func syncVolumeFromTelemetry(_ reportedVolume: Double) {
        let clamped = max(0, min(1, reportedVolume))
        if clamped > 0.01 {
            lastNonZeroVolume = clamped
        }
        if abs(volume - clamped) > 0.01 {
            volume = clamped
        }
    }

    private func applyPlaybackRateToWebView(_ rate: Double) {
        pageController?.evaluateJavaScript("window.__vjdeckSetPlaybackRate && window.__vjdeckSetPlaybackRate(\(rate));")
    }

    func setCuePointHere() {
        guard detectedMedia?.isSeekable == true, let position = exactCurrentTime() else { return }
        cuePointSeconds = position
    }

    func setCuePoint(atNormalized normalized: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(1, normalized))
        cuePointSeconds = clamped * media.duration
    }

    /// DJ-style CUE press:
    /// - While playing: jumps back to `cuePointSeconds` and pauses.
    /// - While paused: updates cue point if moved away, then plays while held.
    func cuePress() {
        guard let media = detectedMedia, media.isSeekable else { return }
        isCueHeld = true
        let clampedCue = max(0, min(media.duration, cuePointSeconds))
        if media.isPlaying {
            isCuePreviewing = false
            cuePointSeconds = clampedCue
            pageController?.evaluateJavaScript("window.__vjdeckCueStop && window.__vjdeckCueStop(\(clampedCue));")
        } else {
            // If paused at a different position, save it as the new cue point (DJ CDJ behavior).
            if let position = exactCurrentTime(), abs(position - clampedCue) > 0.15 {
                cuePointSeconds = position
            }
            isCuePreviewing = true
            let cue = cuePointSeconds
            pageController?.evaluateJavaScript("window.__vjdeckCuePreview && window.__vjdeckCuePreview(\(cue));")
        }
    }

    func cueRelease() {
        guard isCueHeld else { return }
        isCueHeld = false
        if isCuePreviewing {
            isCuePreviewing = false
            let cue = cuePointSeconds
            pageController?.evaluateJavaScript("window.__vjdeckCueStop && window.__vjdeckCueStop(\(cue));")
        }
    }

    func cycleDetectedSource() {
        pageController?.evaluateJavaScript("window.__vjdeckSelectNextSource && window.__vjdeckSelectNextSource();")
    }

    func startDetectedSourcePreview(captureService: WebBrowserCaptureService? = nil) {
        isPreviewAtlasActive = true
        expectedPreviewAtlasPixelSize = .zero
        (captureService ?? .shared).setPreviewAtlasActive(true, for: id)
        pageController?.setPreviewAtlasAllowed(true)
        pageController?.evaluateJavaScript(
            "window.__vjdeckStartPreviewAtlas && window.__vjdeckStartPreviewAtlas();"
        )
    }

    func stopDetectedSourcePreview(captureService: WebBrowserCaptureService? = nil) {
        isPreviewAtlasActive = false
        expectedPreviewAtlasPixelSize = .zero
        if !detectedSources.isEmpty {
            detectedSources = []
        }
        (captureService ?? .shared).setPreviewAtlasActive(false, for: id)
        pageController?.setPreviewAtlasAllowed(false)
        pageController?.evaluateJavaScript(
            "window.__vjdeckStopPreviewAtlas && window.__vjdeckStopPreviewAtlas();"
        )
    }

    func updateExpectedPreviewAtlasPixelSize(_ size: CGSize) {
        expectedPreviewAtlasPixelSize = size
    }

    func requestDetectedSourceSnapshots() {
        guard isPreviewAtlasActive else { return }
        pageController?.evaluateJavaScript(
            "window.__vjdeckCaptureSourceSnapshots && window.__vjdeckCaptureSourceSnapshots();"
        )
    }

    func selectDetectedSource(id: Int) {
        pageController?.evaluateJavaScript(
            "window.__vjdeckSelectSource && window.__vjdeckSelectSource(\(id));"
        )
    }

    func pauseAllMedia() {
        activeNudgeRate = nil
        pageController?.evaluateJavaScript("window.__vjdeckPauseAll && window.__vjdeckPauseAll();")
    }

    func requestMirrorRefresh() {
        applySourceMode()
        applyDeckOutputState()
        pageController?.evaluateJavaScript("window.__vjdeckForceReport && window.__vjdeckForceReport();")
    }

    // MARK: - Waveform Analysis

    private static func strippedFragmentURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    private static func normalizedWaveformMediaSrc(_ mediaSrc: String) -> String {
        let trimmed = mediaSrc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return strippedFragmentURLString(url)
        }
        return trimmed
    }

    private static func waveformBaseKey(
        pageURL: URL,
        mediaSrc: String,
        activeSourceID: Int
    ) -> String {
        let strippedPageURL = strippedFragmentURLString(pageURL)
        let normalizedSrc = normalizedWaveformMediaSrc(mediaSrc)
        return "\(strippedPageURL)|\(normalizedSrc)|\(activeSourceID)"
    }

    private static func isSameWaveformVideo(
        baseKey: String,
        duration: Double,
        targetBaseKey: String?,
        targetDuration: Double
    ) -> Bool {
        guard let targetBaseKey, targetBaseKey == baseKey else { return false }
        return abs(duration - targetDuration) <= waveformDurationMatchTolerance
    }

    func recordObservedManifest(_ manifest: WebBrowserObservedManifest) {
        if let idx = observedManifests.firstIndex(where: { $0.url == manifest.url }) {
            observedManifests.remove(at: idx)
        }
        observedManifests.append(manifest)
        if observedManifests.count > Self.maxObservedManifests {
            observedManifests.removeFirst(observedManifests.count - Self.maxObservedManifests)
        }
        noteNewBrowserObservation()
    }

    func recordObservedPlayInfo(_ playInfo: WebBrowserObservedPlayInfo) {
        observedPlayInfos.removeAll {
            $0.sourceURL == playInfo.sourceURL && $0.pageURL == playInfo.pageURL && $0.body == playInfo.body
        }
        observedPlayInfos.append(playInfo)
        if observedPlayInfos.count > Self.maxObservedPlayInfos {
            observedPlayInfos.removeFirst(observedPlayInfos.count - Self.maxObservedPlayInfos)
        }
        // A preload of another video only counts once the tab gets there.
        if let currentURL, playInfo.match(for: currentURL) != nil {
            noteNewBrowserObservation()
        }
    }

    /// A new manifest or play-info lets a failed analysis run again, and restarts one that is
    /// running without any (the slow yt-dlp fallback) so it can use the browser path.
    private func noteNewBrowserObservation() {
        manifestVersion &+= 1
        if referenceAudio == nil && waveformTask == nil {
            lastAttemptedWaveformBaseKey = nil
            lastAttemptedWaveformDuration = 0
        } else if waveformTask != nil && activeRequestManifestVersion == 0 {
            cancelWaveformAnalysis()
        }
    }

    func clearObservedManifests() {
        observedManifests.removeAll()
        manifestVersion = 0
    }

    /// For a new document; SPA navigations keep the play-info (see `observedPlayInfos`).
    func clearObservedPlayInfos() {
        observedPlayInfos.removeAll()
    }

    /// The play-info that can describe the video at `pageURL` (the service ranks them).
    func applicablePlayInfos(for pageURL: URL) -> [WebBrowserObservedPlayInfo] {
        observedPlayInfos.filter { $0.match(for: pageURL) != nil }
    }

    func resetWaveformState() {
        waveformGeneration &+= 1
        waveformTask?.cancel()
        waveformTask = nil
        if waveformData != nil { waveformData = nil }
        if referenceAudio != nil { referenceAudio = nil }
        if isLoadingWaveform { isLoadingWaveform = false }
        #if DEBUG
        if waveformDebugSource != nil { waveformDebugSource = nil }
        #endif
        activeWaveformBaseKey = nil
        activeWaveformDuration = 0
        lastAttemptedWaveformBaseKey = nil
        lastAttemptedWaveformDuration = 0
        activeRequestManifestVersion = 0
    }

    func cancelWaveformAnalysis() {
        waveformGeneration &+= 1
        waveformTask?.cancel()
        waveformTask = nil
        if isLoadingWaveform { isLoadingWaveform = false }
        activeWaveformBaseKey = nil
        activeWaveformDuration = 0
        lastAttemptedWaveformBaseKey = nil
        lastAttemptedWaveformDuration = 0
        activeRequestManifestVersion = 0
    }

    func updateWaveformAnalysis(
        isRoutedToDeck: Bool,
        service: WebBrowserWaveformService = .shared
    ) {
        guard isRoutedToDeck else {
            if isLoadingWaveform || waveformTask != nil {
                cancelWaveformAnalysis()
            }
            // Only a routed Deck syncs to it, and the service cache keeps recent videos' audio.
            // Routing the tab again looks the video up anew.
            if referenceAudio != nil {
                referenceAudio = nil
                activeWaveformBaseKey = nil
                activeWaveformDuration = 0
                lastAttemptedWaveformBaseKey = nil
                lastAttemptedWaveformDuration = 0
            }
            return
        }

        // The outgoing video of an address change, paired with the new address: wait for the new one.
        if let media = detectedMedia, isOutgoingMedia(media, nowNs: DispatchTime.now().uptimeNanoseconds) {
            return
        }
        guard let media = detectedMedia,
              WebBrowserWaveformService.isEligible(
                duration: media.duration,
                isLive: media.isLiveStream,
                isAdPlaying: media.isAdPlaying,
                isVideo: media.sourceMode == .video
              ),
              let pageURL = currentURL ?? WebBrowserURLResolver.resolve(committedAddress) else {
            if waveformData != nil || isLoadingWaveform || waveformTask != nil {
                resetWaveformState()
            }
            return
        }

        let baseKey = Self.waveformBaseKey(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            activeSourceID: media.activeSourceID
        )

        if Self.isSameWaveformVideo(
            baseKey: baseKey,
            duration: media.duration,
            targetBaseKey: activeWaveformBaseKey,
            targetDuration: activeWaveformDuration
        ) && (referenceAudio != nil || waveformTask != nil) {
            return
        }
        if Self.isSameWaveformVideo(
            baseKey: baseKey,
            duration: media.duration,
            targetBaseKey: lastAttemptedWaveformBaseKey,
            targetDuration: lastAttemptedWaveformDuration
        ) {
            return
        }

        let cachedWaveform = service.cachedWaveform(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            duration: media.duration,
            activeSourceID: media.activeSourceID
        )
        if let cachedWaveform,
           let cachedAudio = service.cachedReferenceAudio(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc,
            duration: media.duration,
            activeSourceID: media.activeSourceID
           ) {
            waveformGeneration &+= 1
            waveformTask?.cancel()
            waveformTask = nil
            activeRequestManifestVersion = 0
            activeWaveformBaseKey = baseKey
            activeWaveformDuration = media.duration
            lastAttemptedWaveformBaseKey = baseKey
            lastAttemptedWaveformDuration = media.duration
            if isLoadingWaveform { isLoadingWaveform = false }
            waveformData = cachedWaveform
            referenceAudio = cachedAudio
            #if DEBUG
            waveformDebugSource = "WF: Cache"
            #endif
            return
        }

        waveformGeneration &+= 1
        let generation = waveformGeneration
        let launchDuration = media.duration
        let playInfos = applicablePlayInfos(for: pageURL)
        // Play-info fetched for this video on an earlier page has not bumped the version yet.
        if manifestVersion == 0 && !playInfos.isEmpty { manifestVersion = 1 }
        let launchManifestVersion = observedManifests.isEmpty && playInfos.isEmpty ? 0 : manifestVersion
        waveformTask?.cancel()
        waveformTask = nil
        if referenceAudio != nil { referenceAudio = nil }
        // A cached waveform whose audio was evicted shows at once while the audio is fetched again.
        let keepsCachedWaveform = cachedWaveform != nil
        if let cachedWaveform {
            waveformData = cachedWaveform
        } else if waveformData != nil {
            waveformData = nil
        }
        #if DEBUG
        waveformDebugSource = keepsCachedWaveform ? "WF: Cache" : nil
        #endif
        isLoadingWaveform = !keepsCachedWaveform
        activeWaveformBaseKey = baseKey
        activeWaveformDuration = launchDuration
        lastAttemptedWaveformBaseKey = baseKey
        lastAttemptedWaveformDuration = launchDuration
        activeRequestManifestVersion = launchManifestVersion

        let controller = pageController
        let fetcher: WebBrowserInMemoryFetcher? = controller.map { pageController in
            { [weak pageController] url, headers, maxBytes in
                guard let pageController else { return nil }
                return await pageController.fetchInMemory(
                    url: url,
                    pageOriginURL: pageURL,
                    headers: headers,
                    maxBytes: maxBytes
                )
            }
        }

        let request = WebBrowserWaveformRequest(
            pageURL: pageURL,
            mediaSrc: media.mediaSrc.isEmpty ? nil : media.mediaSrc,
            browserDuration: media.duration,
            observedManifests: observedManifests,
            observedPlayInfos: playInfos,
            fetcher: fetcher,
            activeSourceID: media.activeSourceID,
            sourceCount: media.sourceCount
        )

        waveformTask = Task.detached(priority: .utility) { [weak self] in
            // A waveform saved in an earlier session shows while the audio is fetched again.
            let showsStoredWaveform: Bool
            if !keepsCachedWaveform, let stored = service.storedWaveform(
                pageURL: pageURL,
                mediaSrc: request.mediaSrc,
                duration: launchDuration,
                activeSourceID: request.activeSourceID,
                sourceCount: request.sourceCount
            ) {
                showsStoredWaveform = await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled, self.waveformGeneration == generation else { return false }
                    self.waveformData = stored
                    self.isLoadingWaveform = false
                    #if DEBUG
                    self.waveformDebugSource = "WF: Disk"
                    #endif
                    return true
                }
            } else {
                showsStoredWaveform = false
            }
            let keepsShownWaveform = keepsCachedWaveform || showsStoredWaveform
            let result = await service.analyze(request)
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.waveformGeneration == generation,
                      Self.isSameWaveformVideo(
                        baseKey: baseKey,
                        duration: launchDuration,
                        targetBaseKey: self.activeWaveformBaseKey,
                        targetDuration: self.activeWaveformDuration
                      ) else {
                    return
                }
                self.isLoadingWaveform = false
                self.waveformTask = nil
                self.activeRequestManifestVersion = 0

                if result == nil && self.manifestVersion != launchManifestVersion {
                    self.activeWaveformBaseKey = nil
                    self.activeWaveformDuration = 0
                    self.lastAttemptedWaveformBaseKey = nil
                    self.lastAttemptedWaveformDuration = 0
                    if let currentMedia = self.detectedMedia,
                       let currentPageURL = self.currentURL ?? WebBrowserURLResolver.resolve(self.committedAddress) {
                        let currentBaseKey = Self.waveformBaseKey(
                            pageURL: currentPageURL,
                            mediaSrc: currentMedia.mediaSrc,
                            activeSourceID: currentMedia.activeSourceID
                        )
                        if Self.isSameWaveformVideo(
                            baseKey: currentBaseKey,
                            duration: currentMedia.duration,
                            targetBaseKey: baseKey,
                            targetDuration: launchDuration
                        ) {
                            self.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
                            return
                        }
                    }
                }

                if let result {
                    self.waveformData = result.waveform
                    self.referenceAudio = result.referenceAudio
                } else if !keepsShownWaveform && self.waveformData != nil {
                    self.waveformData = nil
                }
                #if DEBUG
                let logHost = pageURL.host ?? "web"
                if let result {
                    self.waveformDebugSource = String(
                        format: "WF: %@ (%.1fs)",
                        result.source.debugLabel,
                        result.elapsedSeconds
                    )
                    print("[BrowserWaveform] Loaded via \(result.source.debugLabel) in \(String(format: "%.2fs", result.elapsedSeconds)) for \(logHost)")
                } else if keepsShownWaveform {
                    self.waveformDebugSource = showsStoredWaveform ? "WF: Disk (no audio)" : "WF: Cache (no audio)"
                    print("[BrowserWaveform] Audio unavailable for cached waveform on \(logHost)")
                } else {
                    self.waveformDebugSource = "WF: Failed"
                    print("[BrowserWaveform] Unavailable for \(logHost)")
                }
                #endif
            }
        }
    }
}
