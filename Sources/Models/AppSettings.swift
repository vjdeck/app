import Combine
import SwiftUI

struct AppSettingsSnapshot: Sendable {
    let normalizeAudio: Bool
    let masterTempo: Bool
    let selectedOutputDevice: AudioDeviceSelection
    let frameCacheMB: Int
    let timelinePreviewCacheMB: Int
}

func defaultTimelinePreviewCacheMB(forFrameCacheMB frameCacheMB: Int) -> Int {
    return max(500, min(4000, frameCacheMB * 4))
}

enum DeckPlaybackRate {
    static let defaultRate: Float = 1.00

    /// Fader ranges offered in Settings, in percent either side of 1×.
    static let rangeOptions: [Int] = [6, 10, 16, 25, 50, 100]
    static let defaultRangePercent = 10
    static let rangeDefaultsKey = "playbackRateRangePercent"
    /// The fader never goes below 0.5× (the Slow setting's floor); ±100% runs 0.5×–2×.
    static let lowestRate: Float = 0.5

    struct Range: Equatable, Sendable {
        let percent: Int
        let minimum: Float
        let maximum: Float

        init(percent: Int) {
            let percent = DeckPlaybackRate.normalizedRangePercent(percent)
            self.percent = percent
            let span = Float(percent) / 100
            minimum = max(DeckPlaybackRate.lowestRate, DeckPlaybackRate.defaultRate - span)
            maximum = DeckPlaybackRate.defaultRate + span
        }

        static let standard = Range(percent: DeckPlaybackRate.defaultRangePercent)
    }

    static func normalizedRangePercent(_ percent: Int) -> Int {
        rangeOptions.contains(percent) ? percent : defaultRangePercent
    }

    /// "±10%", or "+100% / −50%" when the slow end stops at `lowestRate`.
    static func reachLabel(for range: Range) -> String {
        let fast = Int(((range.maximum - defaultRate) * 100).rounded())
        let slow = Int(((defaultRate - range.minimum) * 100).rounded())
        return fast == slow ? "±\(fast)%" : "+\(fast)% / −\(slow)%"
    }

    static func clamped(_ rate: Float, in range: Range) -> Float {
        min(range.maximum, max(range.minimum, rate))
    }

    /// Positions this close to the centre play at 1×. A 7-bit MIDI fader's centre
    /// detent sends 63 or 64 (never exactly 0.5), which at ±100% would be +0.8%.
    static let centreDetent: Float = 1 / 127

    /// The fader's centre is always 1×; each half spans its own side, so a range
    /// that is cut off at 0.5× still keeps 0% in the middle.
    static func rate(forNormalizedPosition position: Float, in range: Range) -> Float {
        let position = min(1, max(0, position))
        if abs(position - 0.5) <= centreDetent { return defaultRate }
        if position <= 0.5 {
            return range.minimum + position * 2 * (defaultRate - range.minimum)
        }
        return defaultRate + (position - 0.5) * 2 * (range.maximum - defaultRate)
    }

    static func normalizedPosition(for rate: Float, in range: Range) -> Float {
        let rate = clamped(rate, in: range)
        if rate <= defaultRate {
            return 0.5 * (rate - range.minimum) / (defaultRate - range.minimum)
        }
        return 0.5 + 0.5 * (rate - defaultRate) / (range.maximum - defaultRate)
    }

    /// Auto Sync owns the actual rate while active. The operator's fader value
    /// remains stored and becomes effective again when sync releases control.
    static func resolvedRate(base: Float, autoSyncRate: Float?, in range: Range) -> Float {
        guard let autoSyncRate,
              autoSyncRate.isFinite,
              autoSyncRate > 0 else {
            return clamped(base, in: range)
        }
        return autoSyncRate
    }
}

/// Global settings shared across all windows
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var syphonBaseName: String = {
        UserDefaults.standard.string(forKey: "syphonBaseName") ?? "VJDeck"
    }() {
        didSet { UserDefaults.standard.set(syphonBaseName, forKey: "syphonBaseName") }
    }
    @Published var latencyOffset: Double = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "latencyOffset") != nil ? ud.double(forKey: "latencyOffset") : -0.12
    }() {
        didSet { UserDefaults.standard.set(latencyOffset, forKey: "latencyOffset") }
    }

    /// The microphone Auto Sync listens to. Capture fails with an error
    /// while this device is not connected instead of using another one.
    @Published var selectedInputDevice: AudioDeviceSelection {
        didSet {
            audioDeviceStore.save(selectedInputDevice, forKey: AudioDeviceSettingsStore.inputKey)
        }
    }

    /// The decks' default output. While this device is not connected decks
    /// play to the system default, and they switch back when it reconnects.
    @Published var selectedOutputDevice: AudioDeviceSelection {
        didSet {
            audioDeviceStore.save(selectedOutputDevice, forKey: AudioDeviceSettingsStore.outputKey)
            NotificationCenter.default.post(name: .audioOutputDeviceChanged, object: nil)
        }
    }

    @Published var normalizeAudio: Bool = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "normalizeAudio") != nil ? ud.bool(forKey: "normalizeAudio") : true
    }() {
        didSet { UserDefaults.standard.set(normalizeAudio, forKey: "normalizeAudio") }
    }

    @Published var waveformColorStyle: WaveformColorStyle = {
        WaveformColorStyle.stored()
    }() {
        didSet { UserDefaults.standard.set(waveformColorStyle.rawValue, forKey: WaveformColorStyle.defaultsKey) }
    }

    @Published var waveformPlayheadPosition: WaveformPlayheadPosition = {
        WaveformPlayheadPosition.stored()
    }() {
        didSet {
            UserDefaults.standard.set(waveformPlayheadPosition.rawValue, forKey: WaveformPlayheadPosition.defaultsKey)
        }
    }

    @Published var masterTempo: Bool = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "masterTempo") != nil ? ud.bool(forKey: "masterTempo") : true
    }() {
        didSet { UserDefaults.standard.set(masterTempo, forKey: "masterTempo") }
    }

    @Published var slowRate: Float = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "slowRate") != nil ? ud.float(forKey: "slowRate") : 0.8
    }() {
        didSet { UserDefaults.standard.set(slowRate, forKey: "slowRate") }
    }
    @Published var fastRate: Float = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "fastRate") != nil ? ud.float(forKey: "fastRate") : 1.2
    }() {
        didSet { UserDefaults.standard.set(fastRate, forKey: "fastRate") }
    }
    /// How far the Deck rate fader reaches either side of 1×, in percent.
    @Published var playbackRateRangePercent: Int = {
        DeckPlaybackRate.normalizedRangePercent(
            UserDefaults.standard.object(forKey: DeckPlaybackRate.rangeDefaultsKey) as? Int
                ?? DeckPlaybackRate.defaultRangePercent
        )
    }() {
        didSet {
            UserDefaults.standard.set(playbackRateRangePercent, forKey: DeckPlaybackRate.rangeDefaultsKey)
        }
    }

    var playbackRateRange: DeckPlaybackRate.Range {
        DeckPlaybackRate.Range(percent: playbackRateRangePercent)
    }

    @Published var markerMagnetic: Bool = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "markerMagnetic") != nil ? ud.bool(forKey: "markerMagnetic") : true
    }() {
        didSet { UserDefaults.standard.set(markerMagnetic, forKey: "markerMagnetic") }
    }

    /// Memory budget for frame cache in MB (forward queue + backward cache combined)
    @Published var frameCacheMB: Int = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "frameCacheMB") != nil ? ud.integer(forKey: "frameCacheMB") : 500
    }() {
        didSet { UserDefaults.standard.set(frameCacheMB, forKey: "frameCacheMB") }
    }

    /// Memory budget for full-track mini-waveform preview frames in MB.
    @Published var timelinePreviewCacheMB: Int = {
        let ud = UserDefaults.standard
        if ud.object(forKey: "timelinePreviewCacheMB") != nil {
            return ud.integer(forKey: "timelinePreviewCacheMB")
        }
        let frameBudget = ud.object(forKey: "frameCacheMB") != nil ? ud.integer(forKey: "frameCacheMB") : 500
        return defaultTimelinePreviewCacheMB(forFrameCacheMB: frameBudget)
    }() {
        didSet { UserDefaults.standard.set(timelinePreviewCacheMB, forKey: "timelinePreviewCacheMB") }
    }

    /// On-disk budget for downloaded web videos. Zero means unlimited.
    @Published var webVideoCacheLimitGB: Int = {
        let defaults = UserDefaults.standard
        let stored = defaults.object(forKey: WebVideoCachePolicy.userDefaultsKey) == nil
            ? WebVideoCachePolicy.defaultLimitGB
            : defaults.integer(forKey: WebVideoCachePolicy.userDefaultsKey)
        return WebVideoCachePolicy.normalizedLimitGB(stored)
    }() {
        didSet {
            UserDefaults.standard.set(
                WebVideoCachePolicy.normalizedLimitGB(webVideoCacheLimitGB),
                forKey: WebVideoCachePolicy.userDefaultsKey
            )
        }
    }

    // MARK: - Web Browser

    /// The page a new Web Browser tab opens.
    @Published var webBrowserHomePage: String = {
        WebBrowserURLResolver.homeURL.absoluteString
    }() {
        didSet {
            UserDefaults.standard.set(webBrowserHomePage, forKey: WebBrowserURLResolver.homePageDefaultsKey)
        }
    }

    /// Whether the Web Browser records visits. Turning it off keeps the history already saved.
    @Published var webBrowserHistoryEnabled: Bool = {
        UserDefaults.standard.object(forKey: "webBrowserHistoryEnabled") as? Bool ?? true
    }() {
        didSet { UserDefaults.standard.set(webBrowserHistoryEnabled, forKey: "webBrowserHistoryEnabled") }
    }

    /// How long Web Browser history is kept. A shorter choice deletes older visits at once.
    @Published var webBrowserHistoryRetention: WebBrowserHistoryRetention = .stored() {
        didSet {
            guard webBrowserHistoryRetention != oldValue else { return }
            UserDefaults.standard.set(webBrowserHistoryRetention.rawValue, forKey: WebBrowserHistoryRetention.defaultsKey)
            WebBrowserHistoryStore.applySharedRetention(
                days: webBrowserHistoryRetention.days,
                deletingExpired: webBrowserHistoryRetention.keepsLess(than: oldValue)
            )
        }
    }

    // MARK: - Master Output

    /// Master output height: 1080, 720, or 480
    @Published var masterResolution: Int = {
        let ud = UserDefaults.standard
        let v = ud.integer(forKey: "masterResolution")
        return v > 0 ? v : 1080
    }() {
        didSet { UserDefaults.standard.set(masterResolution, forKey: "masterResolution") }
    }

    /// Master output frame rate: 24, 30, or 60
    @Published var masterFrameRate: Int = {
        let ud = UserDefaults.standard
        let v = ud.integer(forKey: "masterFrameRate")
        return v > 0 ? v : 60
    }() {
        didSet { UserDefaults.standard.set(masterFrameRate, forKey: "masterFrameRate") }
    }

    /// Master output width derived from 16:9 aspect ratio
    var masterWidth: Int { masterResolution * 16 / 9 }

    // MARK: - OSC

    /// Off by default so the app does not open a network port until asked.
    @Published var oscEnabled: Bool = {
        UserDefaults.standard.bool(forKey: "oscEnabled")
    }() {
        didSet { UserDefaults.standard.set(oscEnabled, forKey: "oscEnabled") }
    }

    /// UDP port that receives OSC from control surfaces.
    @Published var oscPort: Int = {
        let ud = UserDefaults.standard
        return ud.object(forKey: "oscPort") != nil ? ud.integer(forKey: "oscPort") : OSCService.defaultPort
    }() {
        didSet { UserDefaults.standard.set(oscPort, forKey: "oscPort") }
    }

    /// Comma-separated IP addresses allowed to send OSC. Empty accepts any sender.
    @Published var oscAllowedSenders: String = {
        UserDefaults.standard.string(forKey: "oscAllowedSenders") ?? ""
    }() {
        didSet { UserDefaults.standard.set(oscAllowedSenders, forKey: "oscAllowedSenders") }
    }

    var snapshot: AppSettingsSnapshot {
        AppSettingsSnapshot(
            normalizeAudio: normalizeAudio,
            masterTempo: masterTempo,
            selectedOutputDevice: selectedOutputDevice,
            frameCacheMB: frameCacheMB,
            timelinePreviewCacheMB: timelinePreviewCacheMB
        )
    }

    private let audioDeviceStore = AudioDeviceSettingsStore(defaults: .standard)
    private var deviceNamesObserver: AnyCancellable?

    private init() {
        // Includes the one-time conversion of the numeric device IDs earlier
        // versions saved, which reads Core Audio only on the first launch
        // after updating.
        let selections = AudioDeviceSettingsStore(defaults: .standard).loadSelections(
            migratingWith: AudioDeviceDirectory.system.device(withID:)
        )
        selectedInputDevice = selections.input
        selectedOutputDevice = selections.output

        deviceNamesObserver = AudioDeviceMonitor.shared.$snapshot
            .compactMap { $0 }
            .sink { [weak self] snapshot in
                self?.refreshDeviceNames(in: snapshot.devices)
            }
    }

    /// Saves the current name of a selected device that was renamed, so the
    /// "Not Connected" row and errors show it. Selections compare by UID, so
    /// capture keeps running and decks keep their routing.
    private func refreshDeviceNames(in devices: [AudioDeviceInfo]) {
        if let renamed = selectedInputDevice.renamed(in: devices) {
            selectedInputDevice = renamed
        }
        if let renamed = selectedOutputDevice.renamed(in: devices) {
            selectedOutputDevice = renamed
        }
    }
}
