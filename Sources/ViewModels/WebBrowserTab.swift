import Combine
import CoreGraphics
import Foundation

struct WebBrowserDetectedMedia: Equatable {
    let sourceMode: WebBrowserSourceMode
    let sourceWidth: Int
    let sourceHeight: Int
    let isPlaying: Bool
    let isMuted: Bool
    let volume: Double
    let isLooping: Bool
    let playbackRate: Double
    let currentTime: Double
    let duration: Double
    let isLiveStream: Bool
    let isAdPlaying: Bool
    let sourceCount: Int
    let activeIndex: Int
    let isCORSBlocked: Bool
    var activeSourceID: Int = 0
    var mediaSrc: String = ""

    var resolutionLabel: String? {
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        return "\(sourceWidth)×\(sourceHeight)"
    }

    var isSeekable: Bool {
        sourceMode == .video && !isLiveStream && duration > 0
    }

    func withCurrentTime(_ newTime: Double) -> WebBrowserDetectedMedia {
        WebBrowserDetectedMedia(
            sourceMode: sourceMode,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            isPlaying: isPlaying,
            isMuted: isMuted,
            volume: volume,
            isLooping: isLooping,
            playbackRate: playbackRate,
            currentTime: newTime,
            duration: duration,
            isLiveStream: isLiveStream,
            isAdPlaying: isAdPlaying,
            sourceCount: sourceCount,
            activeIndex: activeIndex,
            isCORSBlocked: isCORSBlocked,
            activeSourceID: activeSourceID,
            mediaSrc: mediaSrc
        )
    }
}

struct WebBrowserDetectedSourceItem: Identifiable, Equatable {
    static let maxSources = 16
    static let maxAtlasCols = 4
    static let maxAtlasRows = 4
    static let tilePixelWidth = 264
    static let tilePixelHeight = 148

    let id: Int
    let index: Int
    let tileIndex: Int
    let atlasCols: Int
    let atlasRows: Int
    let sourceMode: WebBrowserSourceMode
    let width: Int
    let height: Int
    let isActive: Bool
    let isPlaying: Bool
    let isMuted: Bool
    let isAudible: Bool
    let isPiP: Bool
    let currentTime: Double
    let duration: Double
    let isLiveStream: Bool
    let isCORSBlocked: Bool
    let hasFrame: Bool

    var resolutionLabel: String? {
        guard width > 0, height > 0 else { return nil }
        return "\(width)×\(height)"
    }

    var atlasUVRect: CGRect {
        let cols = max(1, min(Self.maxAtlasCols, atlasCols))
        let rows = max(1, min(Self.maxAtlasRows, atlasRows))
        let clampedTile = max(0, min(tileIndex, cols * rows - 1))
        let col = clampedTile % cols
        let row = clampedTile / cols
        return CGRect(
            x: CGFloat(col) / CGFloat(cols),
            y: CGFloat(row) / CGFloat(rows),
            width: 1.0 / CGFloat(cols),
            height: 1.0 / CGFloat(rows)
        )
    }
}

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
    @Published var cuePointSeconds: Double = 0
    @Published var isCueHeld = false
    @Published var sourceMode: WebBrowserSourceMode = .video
    /// Hot cues, markers and playback range a Deck routed to this tab sets on its video
    /// (normalized 0–1). Kept on the tab so every Deck showing it shares them; cleared when the
    /// tab moves to another video.
    @Published var hotCues: [Double?] = HotCueSlots.empty
    @Published var markers: [Double] = []
    @Published private(set) var playbackRange: PlaybackRange?
    /// In-memory-only waveform analyzed for <=10-minute routed web videos (never persisted to disk).
    @Published var waveformData: WaveformData? {
        didSet {
            if oldValue != nil || waveformData != nil {
                waveformRevision &+= 1
            }
        }
    }
    @Published private(set) var waveformRevision: Int = 0
    @Published var isLoadingWaveform: Bool = false
    #if DEBUG
    @Published var waveformDebugSource: String?
    #endif

    private var isCuePreviewing = false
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
    private var lastRateEditUptimeNs: UInt64 = 0
    private var lastVolumeEditUptimeNs: UInt64 = 0
    private var lastCaptureGeometry: (width: Int, height: Int, hasSource: Bool, corsBlocked: Bool)?
    private(set) var observedManifests: [WebBrowserObservedManifest] = []
    private var manifestVersion: Int = 0
    private var activeRequestManifestVersion: Int = 0
    private var waveformTask: Task<Void, Never>?
    private var waveformGeneration: Int = 0
    private var activeWaveformBaseKey: String?
    private var activeWaveformDuration: Double = 0
    private var lastAttemptedWaveformBaseKey: String?
    private var lastAttemptedWaveformDuration: Double = 0

    private static let maxObservedManifests = 16
    private static let waveformDurationMatchTolerance: Double = 2.0

    private static let localEditGraceNs: UInt64 = 350_000_000

    weak var pageController: (any WebBrowserPageController)?

    var hasVideo: Bool {
        detectedMedia?.sourceMode == .video
    }

    /// The live rate currently applied to the video (temporary hold nudge if active, otherwise sustained fader rate).
    var effectivePlaybackRate: Double {
        activeNudgeRate ?? playbackRate
    }

    var isSpeedNudging: Bool {
        activeNudgeRate != nil
    }

    init(
        id: UUID = UUID(),
        initialURLString: String = WebBrowserURLResolver.defaultHomeURL.absoluteString,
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
        detectedMedia = media.withCurrentTime(clamped)
        pageController?.evaluateJavaScript("window.__vjdeckSeek && window.__vjdeckSeek(\(clamped));")
    }

    func seek(toNormalized normalized: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(1, normalized))
        seek(to: clamped * media.duration)
    }

    func seekBy(_ deltaSeconds: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let target = max(0, min(media.duration, media.currentTime + deltaSeconds))
        seek(to: target)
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

    func setPlaybackRate(_ rate: Double) {
        let clamped = max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        guard abs(clamped - playbackRate) >= 0.001 else { return }
        playbackRate = clamped
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        guard activeNudgeRate == nil else { return }
        applyPlaybackRateToWebView(clamped)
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
        applyPlaybackRateToWebView(playbackRate)
    }

    func clearActiveSpeedNudge() {
        activeNudgeRate = nil
    }

    /// The tab moved to another video: its cue, hot cues, markers and range belonged to the old one.
    func resetCueState() {
        cuePointSeconds = 0
        isCueHeld = false
        isCuePreviewing = false
        lastSeekTargetTime = nil
        lastSeekUptimeNs = 0
        if hotCues.contains(where: { $0 != nil }) { hotCues = HotCueSlots.empty }
        if !markers.isEmpty { markers = [] }
        // A same-document (SPA) navigation keeps the page script, so clear its range too.
        setPlaybackRange(nil)
    }

    func shouldAcceptTelemetryRate(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        guard !isSpeedNudging else { return false }
        return nowNs < lastRateEditUptimeNs || (nowNs - lastRateEditUptimeNs) >= Self.localEditGraceNs
    }

    func shouldAcceptTelemetryVolume(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        nowNs < lastVolumeEditUptimeNs || (nowNs - lastVolumeEditUptimeNs) >= Self.localEditGraceNs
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
        guard let media = detectedMedia, media.isSeekable else { return }
        cuePointSeconds = max(0, min(media.duration, media.currentTime))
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
            if abs(media.currentTime - clampedCue) > 0.15 {
                cuePointSeconds = max(0, min(media.duration, media.currentTime))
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
        pageController?.evaluateJavaScript("window.__vjdeckForceReport && window.__vjdeckForceReport();")
    }

    // MARK: - In-Memory Waveform Analysis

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
        manifestVersion &+= 1
        if waveformData == nil && !isLoadingWaveform {
            lastAttemptedWaveformBaseKey = nil
            lastAttemptedWaveformDuration = 0
        } else if isLoadingWaveform && activeRequestManifestVersion == 0 {
            cancelWaveformAnalysis()
        }
    }

    func clearObservedManifests() {
        observedManifests.removeAll()
        manifestVersion = 0
    }

    func resetWaveformState() {
        waveformGeneration &+= 1
        waveformTask?.cancel()
        waveformTask = nil
        if waveformData != nil { waveformData = nil }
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
        ) && (waveformData != nil || isLoadingWaveform) {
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

        if let cached = service.cachedWaveform(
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
            waveformData = cached
            #if DEBUG
            waveformDebugSource = "WF: Cache"
            #endif
            return
        }

        waveformGeneration &+= 1
        let generation = waveformGeneration
        let launchDuration = media.duration
        let launchManifestVersion = observedManifests.isEmpty ? 0 : manifestVersion
        waveformTask?.cancel()
        waveformTask = nil
        if waveformData != nil { waveformData = nil }
        #if DEBUG
        if waveformDebugSource != nil { waveformDebugSource = nil }
        #endif
        isLoadingWaveform = true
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
            fetcher: fetcher,
            activeSourceID: media.activeSourceID
        )

        waveformTask = Task.detached(priority: .utility) { [weak self] in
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

                if let nextWaveform = result?.waveform {
                    self.waveformData = nextWaveform
                } else if self.waveformData != nil {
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
                } else {
                    self.waveformDebugSource = "WF: Failed"
                    print("[BrowserWaveform] Unavailable for \(logHost)")
                }
                #endif
            }
        }
    }
}
