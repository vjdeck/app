import Combine
import Foundation

/// The mappable controls of the app's windows, worked from elsewhere: by the Dashboard (#132). A
/// press or a value goes to the window's own input handler, so it does what a mapped one does.
@MainActor
final class AppControls {
    static let shared = AppControls()

    /// Sent when what a control is at, or whether it is there, may be different.
    let changes = PassthroughSubject<Void, Never>()

    private struct Entry {
        weak var handler: MIDIViewModel?
        let subscriptions: [AnyCancellable]
    }
    private var entries: [Entry] = []

    private struct Hold {
        /// The value from before the first press.
        var before: Float
        /// The buttons that are down, the last one pressed at the end, and what each holds it at.
        var buttons: [(id: UUID, value: Float)]
        /// Held volume: whether it was muted. A volume above 0 unmutes a web tab.
        var wasMuted = false
    }
    private var holds: [AppControlTarget: Hold] = [:]

    private struct Press: Hashable {
        let target: AppControlTarget
        let button: UUID
    }
    /// The presses of Cue, Slow, Fast and Hot Cue Shift that go on, with the window that each went to:
    /// it gets the release too, closed or not.
    private var presses: [Press: MIDIViewModel] = [:]

    /// Call once the handler's callbacks are set. It counts for as long as it has them.
    func add(_ handler: MIDIViewModel) {
        entries.removeAll { $0.handler == nil || $0.handler === handler }
        entries.append(Entry(handler: handler, subscriptions: [
            handler.valueChanges.sink { [changes] in changes.send() },
            handler.holdsEnd.sink { [weak self, weak handler] putsBack in
                if let handler { self?.endHolds(on: handler.store.deck, puttingBack: putsBack) }
            },
        ]))
        changes.send()
    }

    /// Nil while the window is not open.
    private func handler(_ surface: Int) -> MIDIViewModel? {
        entries.last { entry in
            guard let handler = entry.handler else { return false }
            return handler.store.deck == surface && handler.onAction != nil && handler.isInputActive()
        }?.handler
    }

    // MARK: What is there

    /// Why the control does nothing now; nil when it is there.
    func absence(of target: AppControlTarget) -> String? {
        guard let handler = handler(target.surface) else { return "Not open now" }
        let value = handler.onValueRequested?(target.action, false)
        switch target.action.linkKind {
        case .fader, .onOff: return value == nil ? "Not available now" : nil
        // A press sets an empty one.
        case .press where target.action.hotCueIndex != nil: return value == 0 ? "Empty now" : nil
        case .press, .held, nil: return nil
        }
    }

    /// A fader's position, 0–1, or whether something is on, 1 or 0. `afterWait`: once a press that
    /// waits for a beat has come. Nil for what has neither, or is not there.
    func value(of target: AppControlTarget, afterWait: Bool = false) -> Float? {
        guard target.action.hotCueIndex == nil else { return nil }
        return handler(target.surface)?.onValueRequested?(target.action, afterWait)
    }

    // MARK: Working them

    /// `time`: when the input arrived, for what goes by it, such as Tap Tempo.
    func press(_ target: AppControlTarget, from button: UUID, at time: CFTimeInterval? = nil) {
        guard let handler = handler(target.surface) else { return }
        if target.action.linkKind == .held { presses[Press(target: target, button: button)] = handler }
        handler.perform(target.action, from: button, at: time)
    }

    /// Ends the button's part in a Cue, Slow, Fast or Hot Cue Shift.
    func release(_ target: AppControlTarget, from button: UUID) {
        presses.removeValue(forKey: Press(target: target, button: button))?.endPress(target.action, from: button)
    }

    /// Moves a fader, or presses a button that is not as `value` says.
    func set(_ value: Float, of target: AppControlTarget, from button: UUID, at time: CFTimeInterval? = nil) {
        switch target.action.linkKind {
        case .fader:
            handler(target.surface)?.onCCValue?(target.action, value)
        case .onOff:
            // What cannot be turned on yet gets the press too: the browser then loads its page.
            guard (self.value(of: target, afterWait: true) ?? 0 > 0) != (value > 0) else { return }
            press(target, from: button, at: time)
        case .held, .press, nil:
            return
        }
    }

    /// Keeps the control at `value` until `endHold` from the same button.
    func hold(_ target: AppControlTarget, at value: Float, from button: UUID) {
        let held = Self.held(target)
        guard let now = self.value(of: held, afterWait: true),
              holds[held]?.buttons.contains(where: { $0.id == button }) != true else { return }
        // On at any opacity is on.
        let opacity = held == target || value == 0 ? 0 : self.value(of: held) ?? 0
        let value = opacity > 0 ? opacity : value
        var new = Hold(before: now, buttons: [])
        // One of the two held may have changed the other already.
        if target.action == .volume {
            let mute = AppControlTarget(surface: target.surface, action: .muteToggle)
            new.wasMuted = (holds[mute]?.before ?? self.value(of: mute)) == 1
        } else if target.action == .muteToggle,
                  holds[AppControlTarget(surface: target.surface, action: .volume)]?.wasMuted == true {
            new.before = 1
        }
        holds[held, default: new].buttons.append((button, value))
        setNow(value, of: held, from: button)
    }

    /// Back to what the button pressed before it holds, or with the last release to the value from
    /// before the first press.
    func endHold(_ target: AppControlTarget, from button: UUID) {
        let target = Self.held(target)
        guard var hold = holds[target], let index = hold.buttons.firstIndex(where: { $0.id == button }) else { return }
        hold.buttons.remove(at: index)
        holds[target] = hold.buttons.isEmpty ? nil : hold
        if hold.buttons.isEmpty {
            putBack(hold, of: target, from: button)
        } else if index == hold.buttons.count, let value = hold.buttons.last?.value {
            setNow(value, of: target, from: button)
        }
    }

    private func putBack(_ hold: Hold, of target: AppControlTarget, from button: UUID) {
        setNow(hold.before, of: target, from: button)
        if hold.wasMuted, hold.before > 0 { _ = handler(target.surface)?.onSwitchHeld?(.muteToggle, true) }
    }

    /// The window is about to control something else, or what it did is gone. The buttons still down
    /// hold nothing there any more.
    private func endHolds(on surface: Int, puttingBack putsBack: Bool) {
        for (target, hold) in holds where target.surface == surface {
            holds[target] = nil
            if putsBack, let button = hold.buttons.last?.id { putBack(hold, of: target, from: button) }
        }
    }

    /// Master's On/Off turns its opacity to 0 and to 100%: held, it goes back to what it was.
    private static func held(_ target: AppControlTarget) -> AppControlTarget {
        target.action == .masterToggle ? AppControlTarget(surface: target.surface, action: .masterOpacity) : target
    }

    /// Not at the next beat: the hand plays it, press and release.
    private func setNow(_ value: Float, of target: AppControlTarget, from button: UUID) {
        if target.action.linkKind == .onOff, handler(target.surface)?.onSwitchHeld?(target.action, value > 0) == true { return }
        set(value, of: target, from: button)
    }
}

extension PlayerViewModel {
    /// Whether Play does something: there is a file, an image that turns, or a video on the routed tab.
    var canPlay: Bool { isStillImage || hasPlayableTimeline }

    /// Whether Play/Pause shows as on. A cue preview plays only until its release.
    var showsPlaying: Bool { playbackState == .playing && !isCuePreviewing }

    /// `MIDIViewModel.onSwitchHeld` of a deck. The page of a routed web tab tells some time later that
    /// it plays, and a file at once.
    func setHeldSwitch(_ action: MIDIAction, to isOn: Bool) -> Bool {
        guard browserInputActive else {
            // With Cue down, Play makes its preview stay, and let go it is a preview again.
            guard action == .playPause, isCueHeld else { return false }
            isOn ? cueLockPlay() : cueUnlockPlay()
            return true
        }
        switch action {
        case .playPause: isOn ? play() : pause()
        case .muteToggle: isMuted = isOn
        default: return false
        }
        return true
    }
}
