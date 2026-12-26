import Foundation

/// A control of one of the app's windows, such as Deck 2's Volume. It is named as an input mapping
/// names it: by the number of the window's mapping store and the action.
struct AppControlTarget: Hashable, Codable, Sendable {
    /// `MIDIMappingStore.deck`.
    let surface: Int
    let action: MIDIAction

    /// The actions of a window's controls that can be linked, in the order Settings lists them.
    static func all(on surface: Int) -> [AppControlTarget] {
        let category: MIDIAction.Category? = (1...4).contains(surface) ? .transport
            : MiniDeckNumbers.isMini(surface) ? .miniDeck
            : MappingSurface.all.first { $0.id == surface }?.category
        return (category?.actions ?? []).filter { $0.linkKind != nil }.map { AppControlTarget(surface: surface, action: $0) }
    }

    var surfaceTitle: String {
        MappingSurface.all.first { $0.id == surface }.map { String(localized: $0.title) } ?? MiniDeckNumbers.title(for: surface)
    }
}

extension MIDIAction {
    enum LinkKind: Sendable {
        /// Goes from 0 to 1.
        case fader
        /// Is on or off.
        case onOff
        /// Does something for as long as it is held, whatever the button's mode.
        case held
        /// Does something with each press.
        case press
    }

    /// What it is to a Dashboard control. Nil for jog wheels, and for Open File, whose panel would
    /// take the release.
    var linkKind: LinkKind? {
        switch self {
        case .volume, .playbackRate, .layerOpacity, .masterCrossfade, .masterOpacity:
            return .fader
        case .playPause, .loopToggle, .muteToggle, .autoSync, .layerVisible, .masterToggle, .cueArmed:
            return .onOff
        case .cue, .nudgeSlow, .nudgeFast, .hotCueShift:
            return .held
        case .hotCue1, .hotCue2, .hotCue3, .hotCue4, .hotCue5, .hotCue6, .hotCue7, .hotCue8,
             .stop, .playbackRateReset, .seekBackward, .seekForward, .restart,
             .playlistNext, .playlistPrev, .playlistLoadDeck1, .playlistLoadDeck2, .playlistLoadDeck3, .playlistLoadDeck4,
             .masterCrossfadeA, .masterCrossfadeB,
             .clockTap, .clockHalf, .clockDouble, .clockDown, .clockUp, .clockResync, .clockQuantize, .cueGo:
            return .press
        case .jogWheel, .jogRing, .openFile:
            return nil
        }
    }
}

/// What a link of a Dashboard control reaches.
enum DashboardTarget: Hashable, Sendable {
    case effect(FXMappingTarget)
    case app(AppControlTarget)
    /// Loads a preset into a chain.
    case preset(FXPresetTarget)

    /// How it takes a value; nil for what only takes a press (`isPress`), and for what this build
    /// does not have.
    var role: FXControlRole? {
        switch self {
        case .effect(let target): return target.role
        case .app(let target):
            switch target.action.linkKind {
            case .fader: return .range(0...1, whole: false)
            case .onOff: return .onOff
            case .held, .press, nil: return nil
            }
        case .preset: return nil
        }
    }

    /// Takes a press and has no value to go to.
    var isPress: Bool {
        switch self {
        case .effect: return false
        case .app(let target): return target.action.linkKind == .press || target.action.linkKind == .held
        case .preset: return true
        }
    }

    var isPreset: Bool {
        if case .preset = self { return true }
        return false
    }

    /// Goes on for as long as the button is down.
    var isHeld: Bool {
        if case .app(let target) = self { return target.action.linkKind == .held }
        return false
    }

    /// Held, it changes what the deck's hot cues do.
    var isHotCueShift: Bool {
        if case .app(let target) = self { return target.action == .hotCueShift }
        return false
    }

    /// The values it goes through: a slider's range, 0 and 1 for On/Off and checkboxes, a dropdown's
    /// option indices, 0 to 1 for the app's faders. Nil for what has none.
    var bounds: ClosedRange<Float>? {
        switch role {
        case .range(let range, _): return range
        case .onOff: return 0...1
        case .choice(let options): return options.isEmpty ? nil : 0...Float(options.count - 1)
        case nil: return nil
        }
    }

    /// How far apart two values can be and still be the same: a float that went through the chain is
    /// not always the one that was set, and a rate fader stays at 1× around its middle, on the Web
    /// Browser with steps besides.
    var tolerance: Float {
        if case .app(let target) = self, target.action == .playbackRate {
            return target.surface == MIDIMappingStore.browserDeck ? 0.036 : DeckPlaybackRate.centreDetent * 1.01
        }
        return (bounds.map { $0.upperBound - $0.lowerBound } ?? 1) * 0.001
    }

    // MARK: Names

    /// "Deck 1 · Blur 2 · Radius", "Deck 2 · Volume" or "Master · Preset · Wash".
    var title: String { "\(groupTitle) · \(controlTitle)" }

    /// What the control is part of.
    var groupTitle: String {
        switch self {
        case .effect(let target): return "\(target.scope.title) · \(target.effectTitle)"
        case .app(let target): return target.surfaceTitle
        case .preset(let target): return "\(target.scope.title) · Preset"
        }
    }

    var controlTitle: String {
        switch self {
        case .effect(let target): return target.controlTitle
        case .app(let target): return target.action.rawValue
        case .preset(let target): return target.name
        }
    }

    /// What a control linked to it goes by without a name: "Radius", or for On/Off and Mix, which
    /// every effect has, "Blur" and "Blur Mix".
    var shortTitle: String {
        switch self {
        case .effect(let target):
            switch target.control {
            case .on: return target.effectTitle
            case .mix: return "\(target.effectTitle) \(target.controlTitle)"
            case .parameter, .axis: return target.controlTitle
            }
        case .app(let target):
            switch target.action {
            case .masterToggle: return "Master"
            case .playbackRate: return "Rate"
            case .layerVisible: return "Layer"
            default: return target.action.rawValue
            }
        case .preset(let target): return target.name
        }
    }

    /// "4.0%", "On", "Screen" or "1.05×", as its own window shows the value.
    @MainActor
    func text(for value: Float) -> String {
        switch self {
        case .effect(let target):
            return target.text(for: value)
        case .app(let target):
            if case .onOff = role { return value > 0 ? "On" : "Off" }
            guard target.action == .playbackRate else { return FXParameter.ValueFormat.percent.text(value) }
            let settings = AppSettings.shared
            let rate = target.surface == MIDIMappingStore.browserDeck ? WebBrowserTab.snappedRate(forNormalizedFader: Double(value))
                : Double(DeckPlaybackRate.rate(forNormalizedPosition: value, in: MiniDeckNumbers.isMini(target.surface)
                    ? settings.miniDeckPlaybackRateRange : settings.playbackRateRange))
            return String(format: "%.2f×", rate)
        case .preset:
            return ""
        }
    }
}

extension FXScope {
    /// The number of its window's mapping store.
    var surface: Int {
        switch self {
        case .deck(let number): return number
        case .master: return MIDIMappingStore.masterDeck
        }
    }
}
