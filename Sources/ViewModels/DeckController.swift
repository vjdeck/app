import AppKit
import Combine

/// One deck's models and the wiring between them: MIDI actions and LED feedback, Auto Sync
/// following playback, the waveform's cached cues, the sync audio, and the deck's place in the
/// playlist. The deck window starts it when it opens and stops it when it closes.
@MainActor
final class DeckController: ObservableObject {
    let player: PlayerViewModel
    let waveform: WaveformViewModel
    let sync: SyncViewModel
    let midi: MIDIViewModel
    let holdState: DeckMIDIHoldState

    private var subscriptions: Set<AnyCancellable> = []
    private var observed: Observed?
    private var needsReconcile = false
    private(set) var isStarted = false
    /// From a mapped Open File's press until its panel has closed.
    private var isOpeningFile = false

    /// The values the deck reacts to when they change.
    private struct Observed: Equatable {
        var deck: Int
        var playbackState: PlaybackState
        var isLooping: Bool
        var isCueHeld: Bool
        var isMuted: Bool
        var isSyncActive: Bool
        var nudgeRate: Float?
        var baseRate: Float
        var hotCues: [Double?]
        var loadedVideoURL: URL?
        var browserSyncAudioURL: URL?
        var isVideoLoaded: Bool
        var fallbackAudioSourceURL: URL?
        var earlyAudioURL: URL?

        @MainActor
        init(player: PlayerViewModel, sync: SyncViewModel) {
            deck = player.syphonInstanceNumber
            playbackState = player.playbackState
            isLooping = player.isLooping
            isCueHeld = player.isCueHeld
            isMuted = player.isMuted
            isSyncActive = sync.isActive
            nudgeRate = player.activeNudgeRate
            baseRate = player.basePlaybackRate
            hotCues = player.hotCues
            loadedVideoURL = player.loadedVideoURL
            browserSyncAudioURL = player.webSound.syncAudioURL
            isVideoLoaded = player.isVideoLoaded
            fallbackAudioSourceURL = player.fallbackAudioSourceURL
            earlyAudioURL = player.earlyAudioURL
        }
    }

    /// Each model left out is made here; tests pass ones that touch no devices.
    init(player: PlayerViewModel? = nil, waveform: WaveformViewModel? = nil, sync: SyncViewModel? = nil,
         midi: MIDIViewModel? = nil, holdState: DeckMIDIHoldState? = nil) {
        self.player = player ?? PlayerViewModel()
        self.waveform = waveform ?? WaveformViewModel()
        self.sync = sync ?? SyncViewModel()
        self.midi = midi ?? MIDIViewModel(deck: 1)
        self.holdState = holdState ?? DeckMIDIHoldState()
    }

    // MARK: Lifecycle

    /// Registers the deck and wires its MIDI and models together.
    func start() {
        guard !isStarted else { return }
        isStarted = true

        PlaylistViewModel.shared.registerDeck(player.syphonInstanceNumber, viewModel: player)
        player.setFXSourceNumber(player.syphonInstanceNumber)
        midi.onAction = { [weak self] in self?.perform($0) }
        midi.onCCValue = { [weak self] in self?.setValue($1, for: $0) }
        midi.onRelativeCCValue = { [weak self] action, delta, mode in
            guard let self, action.isRelative else { return }
            self.holdState.applyJogWheel(action: action, delta: delta, mode: mode, on: self.player)
        }
        midi.onActionRelease = { [weak self] in self?.release($0) }
        midi.onFeedbackSyncRequested = { [weak self] in self?.syncMIDIStateFeedback() }
        midi.onValueRequested = { [weak self] action, _ in self?.value(of: action) }
        midi.onSwitchHeld = { [weak self] in self?.player.setHeldSwitch($0, to: $1) ?? false }
        midi.updateDeck(player.syphonInstanceNumber)
        syncMIDIStateFeedback()
        AppControls.shared.add(midi)

        observed = Observed(player: player, sync: sync)
        let changes: [AnyPublisher<Void, Never>] = [
            player.$syphonInstanceNumber.map { _ in () }.eraseToAnyPublisher(),
            player.$playbackState.map { _ in () }.eraseToAnyPublisher(),
            player.$isLooping.map { _ in () }.eraseToAnyPublisher(),
            player.$isCueHeld.map { _ in () }.eraseToAnyPublisher(),
            player.$isMuted.map { _ in () }.eraseToAnyPublisher(),
            sync.$state.map { _ in () }.eraseToAnyPublisher(),
            player.$activeNudgeRate.map { _ in () }.eraseToAnyPublisher(),
            player.$basePlaybackRate.map { _ in () }.eraseToAnyPublisher(),
            player.$hotCues.map { _ in () }.eraseToAnyPublisher(),
            player.$loadedVideoURL.map { _ in () }.eraseToAnyPublisher(),
            player.webSound.$syncAudioURL.map { _ in () }.eraseToAnyPublisher(),
            player.$isVideoLoaded.map { _ in () }.eraseToAnyPublisher(),
            player.$fallbackAudioSourceURL.map { _ in () }.eraseToAnyPublisher(),
            player.$earlyAudioURL.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.setNeedsReconcile() }
            .store(in: &subscriptions)
        // The grid the deck shows, for the BPM Clock: the routed tab's while one plays here.
        Publishers.CombineLatest3(player.$browserInputActive, player.webSound.$waveformData, waveform.$waveformData)
            .map { browserActive, browserData, fileData in (browserActive ? browserData : fileData)?.beatGrid }
            .removeDuplicates(by: ===)
            .sink { [weak player] in player?.shownBeatGrid = $0 }
            .store(in: &subscriptions)
        // And its sound's levels, for effects that react to it (#131).
        Publishers.CombineLatest3(player.$browserInputActive, player.webSound.$referenceAudio, waveform.$waveformData)
            .map { browserActive, browserAudio, fileData in
                DeckSound(browserActive ? browserAudio?.levels : fileData?.detail)
            }
            .removeDuplicates { $0.isSame(as: $1) }
            .sink { [weak player] in player?.shownSound = $0 }
            .store(in: &subscriptions)
        // Where the faders stand and what can be used, besides what has an LED.
        let values: [AnyPublisher<Void, Never>] = [
            player.$volume.map { _ in () }.eraseToAnyPublisher(),
            player.$basePlaybackRate.map { _ in () }.eraseToAnyPublisher(),
            AppSettings.shared.$playbackRateRangePercent.map { _ in () }.eraseToAnyPublisher(),
            player.$isStillImage.map { _ in () }.eraseToAnyPublisher(),
            player.$isVideoLoaded.map { _ in () }.eraseToAnyPublisher(),
            player.$browserVideoLinked.map { _ in () }.eraseToAnyPublisher(),
            player.$browserVideoSeekable.map { _ in () }.eraseToAnyPublisher(),
            player.$syphonInputActive.map { _ in () }.eraseToAnyPublisher(),
            player.$cuePlayLocked.map { _ in () }.eraseToAnyPublisher(),
            midi.$isHotCueShiftHeld.map { _ in () }.eraseToAnyPublisher(),
            player.webSound.$syncAudioURL.map { _ in () }.eraseToAnyPublisher(),
            sync.$referenceAudio.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(values)
            .sink { [weak midi] in midi?.valueChanges.send() }
            .store(in: &subscriptions)
        AppSettings.shared.$normalizeAudio.dropFirst()
            .sink { [weak self] in self?.player.setNormalize($0) }
            .store(in: &subscriptions)
        AppSettings.shared.$masterTempo.dropFirst()
            .sink { [weak self] in self?.player.setMasterTempo($0) }
            .store(in: &subscriptions)
    }

    /// Lets go of everything the deck holds; the window is closing.
    func stop() {
        guard isStarted else { return }
        isStarted = false
        subscriptions.removeAll()
        observed = nil
        midi.cancelMapping()
        holdState.cancel(on: player)
        midi.onAction = nil
        midi.onActionRelease = nil
        midi.onCCValue = nil
        midi.onRelativeCCValue = nil
        midi.onFeedbackSyncRequested = nil
        midi.onValueRequested = nil
        midi.onSwitchHeld = nil
        midi.valueChanges.send()
        PlaylistViewModel.shared.unregisterDeck(player.syphonInstanceNumber)
        player.setFXSourceNumber(nil)
        sync.stopSync()
        // The levels and beat analyses would otherwise run on, and decode again, for no deck.
        waveform.clear()
        player.shownBeatGrid = nil
        player.shownSound = .none
        player.cleanup()
    }

    // MARK: MIDI

    func perform(_ action: MIDIAction) {
        switch action {
        case .hotCue1, .hotCue2, .hotCue3, .hotCue4,
             .hotCue5, .hotCue6, .hotCue7, .hotCue8:
            if let index = action.hotCueIndex {
                player.triggerHotCue(at: index, removing: midi.isHotCueShiftHeld)
                // A jump does not change hotCues. Still synchronize the
                // LED now that this press has resolved its MIDI route.
                midi.updateFeedback(action: action, isOn: player.hotCues[index] != nil)
            }
        case .hotCueShift:
            break // MIDIViewModel tracks this momentary modifier.
        case .playPause:
            if player.isCueHeld { player.cueLockPlay() } else { player.togglePlayPause() }
        case .cue: player.cuePress()
        case .stop: player.stop()
        case .loopToggle:
            if !player.isStillImage { player.isLooping.toggle() }
        case .muteToggle:
            if !player.isStillImage { player.isMuted.toggle() }
        case .openFile:
            // Not from the main queue, where MIDI and OSC come in: they would wait for the panel to
            // close. So a second press can come while it is open, and must not open another. A press
            // while a menu is open waits for that to close.
            guard !isOpeningFile, NSApp?.modalWindow == nil else { return }
            isOpeningFile = true
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    defer { self.isOpeningFile = false }
                    if self.isStarted { self.player.openFile() }
                }
            }
        case .autoSync:
            guard DeckAutoSync.canToggle(player: player, sync: sync) else { return }
            DeckAutoSync.toggle(player: player, sync: sync)
        case .nudgeSlow:
            holdState.pressNudge(.nudgeSlow, on: player)
        case .jogWheel, .jogRing:
            break // Handled by onRelativeCCValue
        case .nudgeFast:
            holdState.pressNudge(.nudgeFast, on: player)
        case .playbackRateReset:
            player.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
        case .volume, .playbackRate:
            break // Handled by onCCValue
        case .playlistNext, .playlistPrev,
             .playlistLoadDeck1, .playlistLoadDeck2,
             .playlistLoadDeck3, .playlistLoadDeck4,
             .masterCrossfade, .masterCrossfadeA, .masterCrossfadeB,
             .masterOpacity, .masterToggle,
             .seekBackward, .seekForward, .restart, .layerOpacity, .layerVisible,
             .clockTap, .clockHalf, .clockDouble, .clockDown, .clockUp, .clockResync,
             .clockQuantize, .cueArmed, .cueGo:
            break // Handled by respective controllers
        }
    }

    func setValue(_ value: Float, for action: MIDIAction) {
        switch action {
        case .volume where !player.isStillImage:
            player.volume = value
        case .playbackRate:
            player.setBasePlaybackRate(
                DeckPlaybackRate.rate(forNormalizedPosition: value, in: player.rateRange)
            )
        default:
            break
        }
    }

    func release(_ action: MIDIAction) {
        if action == .nudgeSlow || action == .nudgeFast {
            holdState.releaseNudge(action, on: player)
        } else if action == .cue {
            player.cueRelease()
        }
    }

    /// Where a fader stands, 0–1, whether something is on, or whether a hot cue is set. Nil for what
    /// the deck cannot do now, as Play without a video.
    func value(of action: MIDIAction) -> Float? {
        if let index = action.hotCueIndex { return player.hotCues[index] == nil ? 0 : 1 }
        switch action {
        case .volume: return player.isStillImage ? nil : player.volume
        case .playbackRate: return DeckPlaybackRate.normalizedPosition(for: player.basePlaybackRate, in: player.rateRange)
        case .playPause: return player.canPlay ? (player.showsPlaying ? 1 : 0) : nil
        case .cue: return player.isCueHeld ? 1 : 0
        case .loopToggle: return player.isStillImage ? nil : player.isLooping ? 1 : 0
        case .muteToggle: return player.isStillImage ? nil : player.isMuted ? 1 : 0
        case .autoSync: return DeckAutoSync.canToggle(player: player, sync: sync) ? (sync.isActive ? 1 : 0) : nil
        case .hotCueShift: return midi.isHotCueShiftHeld ? 1 : 0
        case .nudgeSlow: return player.activeNudgeRate.map { $0 < 1 } == true ? 1 : 0
        case .nudgeFast: return player.activeNudgeRate.map { $0 > 1 } == true ? 1 : 0
        default: return nil
        }
    }

    private func syncMIDIStateFeedback() {
        midi.updateFeedback(action: .playPause, isOn: player.playbackState == .playing)
        midi.updateFeedback(action: .cue, isOn: player.isCueHeld)
        midi.updateFeedback(action: .loopToggle, isOn: player.isLooping)
        midi.updateFeedback(action: .muteToggle, isOn: player.isMuted)
        midi.updateFeedback(action: .autoSync, isOn: sync.isActive)
        midi.updateHotCueFeedback(player.hotCues)
        midi.updateFeedback(action: .nudgeSlow, isOn: player.activeNudgeRate.map { $0 < 1.0 } ?? false)
        midi.updateFeedback(action: .nudgeFast, isOn: player.activeNudgeRate.map { $0 > 1.0 } ?? false)
    }

    // MARK: Changes

    /// `@Published` sends before the value is stored, and several values often change together;
    /// the deck reacts once, on the next turn, to what changed, as SwiftUI's `onChange` did.
    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.needsReconcile = false
            self.reconcile()
        }
    }

    func reconcile() {
        needsReconcile = false
        guard let old = observed else { return }
        let new = Observed(player: player, sync: sync)
        guard new != old else { return }
        observed = new

        if new.deck != old.deck {
            midi.updateDeck(new.deck)
            PlaylistViewModel.shared.registerDeck(new.deck, viewModel: player)
            player.setFXSourceNumber(new.deck)
            syncMIDIStateFeedback()
        }
        if new.playbackState != old.playbackState {
            midi.updateFeedback(action: .playPause, isOn: new.playbackState == .playing)
            if new.playbackState != .playing && sync.isActive {
                sync.stopSync()
            }
        }
        if new.isLooping != old.isLooping {
            midi.updateFeedback(action: .loopToggle, isOn: new.isLooping)
        }
        if new.isCueHeld != old.isCueHeld {
            midi.updateFeedback(action: .cue, isOn: new.isCueHeld)
        }
        if new.isMuted != old.isMuted {
            midi.updateFeedback(action: .muteToggle, isOn: new.isMuted)
        }
        if new.isSyncActive != old.isSyncActive {
            midi.updateFeedback(action: .autoSync, isOn: new.isSyncActive)
            if new.isSyncActive {
                player.beginSyncRateControl()
            } else {
                player.endSyncRateControl()
            }
        }
        if new.nudgeRate != old.nudgeRate {
            let oldSlow = old.nudgeRate.map { $0 < 1.0 } ?? false
            let newSlow = new.nudgeRate.map { $0 < 1.0 } ?? false
            if oldSlow != newSlow {
                midi.updateFeedback(action: .nudgeSlow, isOn: newSlow)
            }
            let oldFast = old.nudgeRate.map { $0 > 1.0 } ?? false
            let newFast = new.nudgeRate.map { $0 > 1.0 } ?? false
            if oldFast != newFast {
                midi.updateFeedback(action: .nudgeFast, isOn: newFast)
            }
        }
        if new.baseRate != old.baseRate {
            syncMIDIStateFeedback()
        }
        if new.hotCues != old.hotCues {
            midi.updateHotCueFeedback(new.hotCues)
        }
        if new.loadedVideoURL != old.loadedVideoURL {
            sync.stopSync()
            if new.loadedVideoURL == nil {
                resetFileSyncAudio()
            } else if !player.isStillImage, let file = player.markerSourceURL {
                // Before the sound is there: the video can be played already.
                waveform.restoreSaved(player.savedWaveform, for: file)
            }
        }
        if new.browserSyncAudioURL != old.browserSyncAudioURL {
            // Another video in the routed tab, or the tab is gone.
            sync.stopSync()
            if let url = new.browserSyncAudioURL {
                sync.prepareAudio(url: url)
            } else if player.earlyAudioURL == nil, player.fallbackAudioSourceURL == nil {
                sync.resetPreparedAudio()
            }
        }
        if new.isVideoLoaded != old.isVideoLoaded, !new.isVideoLoaded {
            waveform.clear()
        }
        // The file's audio went away: another load began, or the deck was ejected. Its waveform and
        // tempo go too, even when that file never finished loading (so `isVideoLoaded` never fell).
        if (old.earlyAudioURL ?? old.fallbackAudioSourceURL) != nil,
           (new.earlyAudioURL ?? new.fallbackAudioSourceURL) == nil {
            waveform.clear()
        }
        if new.fallbackAudioSourceURL != old.fallbackAudioSourceURL {
            if let url = new.fallbackAudioSourceURL {
                if player.earlyAudioURL == nil {
                    prepareSyncAudio(url)
                }
            } else {
                resetFileSyncAudio()
            }
        }
        if new.earlyAudioURL != old.earlyAudioURL {
            if let url = new.earlyAudioURL {
                prepareSyncAudio(url)
            } else {
                resetFileSyncAudio()
            }
        }
    }

    /// Loads the waveform and Auto Sync's reference from a file's audio.
    private func prepareSyncAudio(_ url: URL) {
        waveform.loadWaveform(from: url, cacheKey: player.markerSourceURL ?? url)
        sync.prepareAudio(url: url)
    }

    /// A file's audio went away. A routed web video's stays prepared.
    private func resetFileSyncAudio() {
        guard player.webSound.syncAudioURL == nil else { return }
        sync.resetPreparedAudio()
    }
}
