import Combine
import QuartzCore
import XCTest

/// Dashboard controls on the app's own: play, hot cues, faders and effect presets (#132).
@MainActor
final class DashboardAppControlTests: DashboardTestCase {
    private var restoreMaster: () -> Void = {}
    private var cleanups: [() -> Void] = []
    private var handlers: [MIDIViewModel] = []

    override func setUp() async throws {
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        try await super.setUp()
    }

    override func tearDown() async throws {
        cleanups.reversed().forEach { $0() }
        cleanups = []
        handlers = []
        try await super.tearDown()
        restoreMaster()
    }

    /// A window with inputs of its own, whose controls are these values.
    @MainActor
    private final class Window {
        let midi: MIDIViewModel
        var values: [MIDIAction: Float]
        var log: [String] = []
        var times: [CFTimeInterval?] = []
        var isOpen = true

        init(_ surface: Int, _ values: [MIDIAction: Float] = [:]) {
            midi = MIDIViewModel(deck: surface, liveInputsEnabled: false)
            self.values = values
            midi.isInputActive = { [unowned self] in self.isOpen }
            midi.onValueRequested = { [unowned self] action, _ in self.values[action] }
            midi.onAction = { [unowned self] action in
                self.log.append(action.rawValue)
                self.times.append(self.midi.currentInputTime)
                if action.linkKind == .onOff, let value = self.values[action] { self.values[action] = 1 - value }
                self.midi.valueChanges.send()
            }
            midi.onActionRelease = { [unowned self] action in self.log.append("\(action.rawValue) up") }
            midi.onCCValue = { [unowned self] action, value in
                self.values[action] = value
                self.midi.valueChanges.send()
            }
        }
    }

    private func open(_ surface: Int, _ values: [MIDIAction: Float] = [:]) -> Window {
        let window = Window(surface, values)
        app.add(window.midi)
        return window
    }

    private func link(_ surface: Int, _ action: MIDIAction, _ from: Float = 0, _ to: Float = 1) -> DashboardLink {
        DashboardLink(target: .app(.init(surface: surface, action: action)), from: from, to: to)
    }

    private func tap(_ button: UUID) {
        model.press(button, from: .pointer)
        model.release(button, from: .pointer)
    }

    // MARK: What can be linked

    func testEveryWindowsControlsAreThere() {
        func titles(_ surface: Int, _ kind: DashboardControl.Kind) -> [String] {
            AppControlTarget.all(on: surface).filter { kind.canLink(.app($0)) }.map(\.action.rawValue)
        }
        for deck in 1...4 {
            XCTAssertEqual(titles(deck, .knob), ["Volume", "Rate Fader"])
            XCTAssertEqual(titles(deck, .button).count, MIDIAction.Category.transport.actions.count - 3,
                           "all but the jog wheels and Open File")
        }
        XCTAssertEqual(titles(101, .fader), ["Rate Fader", "Volume", "Layer Opacity"])
        XCTAssertEqual(titles(MIDIMappingStore.masterDeck, .knob), ["Crossfade", "Opacity"])
        for surface in MappingSurface.all where surface.category != nil { XCTAssertFalse(titles(surface.id, .button).isEmpty, "\(surface.id)") }
        XCTAssertEqual(AppControlTarget.all(on: MIDIMappingStore.dashboardDeck), [])
        XCTAssertFalse(DashboardControl.Kind.knob.canLink(.preset(.init(scope: .master, id: UUID()))))
        XCTAssertTrue(DashboardControl.Kind.button.canLink(.preset(.init(scope: .master, id: UUID()))))
    }

    // MARK: Faders

    /// One knob on a deck's volume, another's the other way, and an effect.
    func testOneKnobMovesFadersOfSeveralWindows() throws {
        setChain([FXInstance(.blur)])
        let one = open(1, [.volume: 1]), two = open(2, [.volume: 1])
        let knob = add(.knob, [link(1, .volume), link(2, .volume, 1, 0.2), DashboardLink(target: radius(), from: 0, to: 0.1)])
        model.turn(knob, to: 0.25)
        XCTAssertEqual(one.values[.volume], 0.25)
        XCTAssertEqual(try XCTUnwrap(two.values[.volume]), 0.8, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.025, accuracy: 1e-6)
    }

    /// Against the deck's own controller: it takes the values, and the knob follows it.
    func testAKnobFollowsADecksFader() throws {
        let deck = DeckController(midi: MIDIViewModel(deck: 1, liveInputsEnabled: false))
        deck.start()
        cleanups.append { deck.stop() }
        // The number it got may be another.
        let surface = deck.player.syphonInstanceNumber
        app.add(deck.midi)
        for target in AppControlTarget.all(on: surface) where target.action.linkKind != .press {
            // Nothing is loaded.
            let isIdle = target.action == .playPause || target.action == .autoSync
            XCTAssertEqual(app.value(of: target) == nil, isIdle, target.action.rawValue)
            XCTAssertEqual(app.absence(of: target), isIdle ? "Not available now" : nil, target.action.rawValue)
        }
        let knob = try XCTUnwrap(model.add(.knob, linking: .app(.init(surface: surface, action: .volume))))
        XCTAssertEqual(try control(knob).links, [link(surface, .volume)], "its whole way, not from where it is")
        XCTAssertEqual(try control(knob).title, "Volume")
        model.turn(knob, to: 0.4)
        XCTAssertEqual(deck.player.volume, 0.4)
        var changes = 0
        let subscription = model.valueChanges.sink { changes += 1 }
        defer { subscription.cancel() }
        deck.player.volume = 0.7
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(model.shownValue(of: try control(knob)), 0.7)

        let hotCue = DashboardTarget.app(.init(surface: surface, action: .hotCue2))
        XCTAssertEqual(model.reach.absence(of: hotCue), "Empty now")
        // Its window closes.
        changes = 0
        deck.stop()
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(model.reach.absence(of: hotCue), "Not open now")
        model.turn(knob, to: 0.1)
        XCTAssertEqual(deck.player.volume, 0.7)
        XCTAssertEqual(model.shownValue(of: try control(knob)), 0.1)
    }

    /// The rate stays at 1× around the fader's middle. Slow turns get past it.
    func testAnEncoderPassesTheRatesCentre() throws {
        let deck = DeckController(midi: MIDIViewModel(deck: 1, liveInputsEnabled: false))
        deck.start()
        cleanups.append { deck.stop() }
        let surface = deck.player.syphonInstanceNumber
        app.add(deck.midi)
        let browser = open(MIDIMappingStore.browserDeck, [.playbackRate: 0])
        // As its slider does it.
        browser.midi.onCCValue = { [unowned browser] action, value in
            browser.values[action] = Float(WebBrowserTab.normalizedFader(forRate: WebBrowserTab.snappedRate(forNormalizedFader: Double(value))))
        }
        for surface in [surface, MIDIMappingStore.browserDeck] {
            let target = AppControlTarget(surface: surface, action: .playbackRate)
            let knob = add(.knob, [link(surface, .playbackRate)])
            model.turn(knob, to: 0)
            for _ in 0..<127 { model.step(knob, by: 1) }
            XCTAssertEqual(try XCTUnwrap(app.value(of: target)), 1, accuracy: 1e-3)
            for _ in 0..<127 { model.step(knob, by: -1) }
            XCTAssertEqual(try XCTUnwrap(app.value(of: target)), 0, accuracy: 1e-3)
        }
    }

    // MARK: On and off

    /// "Play All": whatever they did before, all of them play, and then all of them do not.
    func testAButtonBringsSeveralToTheSameState() throws {
        let one = open(1, [.playPause: 1]), two = open(2, [.playPause: 0, .muteToggle: 0])
        let button = add(.button, [link(1, .playPause), link(2, .playPause), link(2, .muteToggle, 1, 0)])
        XCTAssertFalse(model.isOn(try control(button)))
        tap(button)
        XCTAssertEqual([one.values[.playPause], two.values[.playPause], two.values[.muteToggle]], [1, 1, 0])
        XCTAssertEqual(one.log, [], "it played")
        XCTAssertTrue(model.isOn(try control(button)))
        tap(button)
        XCTAssertEqual([one.values[.playPause], two.values[.playPause], two.values[.muteToggle]], [0, 0, 1])
        XCTAssertFalse(model.isOn(try control(button)))
        // Held, each goes back to what it was.
        one.values[.playPause] = 1
        model.setMode(.hold, of: button)
        model.press(button, from: .pointer)
        XCTAssertEqual([one.values[.playPause], two.values[.playPause], two.values[.muteToggle]], [1, 1, 0])
        model.release(button, from: .pointer)
        XCTAssertEqual([one.values[.playPause], two.values[.playPause], two.values[.muteToggle]], [1, 0, 1])
    }

    /// A deck with nothing to play is not in the way of the others.
    func testAnEmptyDeckDoesNotCount() throws {
        let one = open(1, [.playPause: 0]), empty = open(3)
        let button = add(.button, [link(1, .playPause), link(3, .playPause)])
        tap(button)
        XCTAssertEqual(one.values[.playPause], 1)
        XCTAssertTrue(model.isOn(try control(button)))
        tap(button)
        XCTAssertEqual(one.values[.playPause], 0)
        XCTAssertNil(empty.values[.playPause])
    }

    /// While Cue previews, Play is not on yet: a press makes it stay.
    func testPlayDuringACuePreviewStays() async throws {
        let deck = DeckController(midi: MIDIViewModel(deck: 1, liveInputsEnabled: false))
        deck.start()
        cleanups.append { deck.stop() }
        let player = deck.player, play = AppControlTarget(surface: player.syphonInstanceNumber, action: .playPause)
        app.add(deck.midi)
        var changes = 0
        let subscription = app.changes.sink { changes += 1 }
        defer { subscription.cancel() }
        XCTAssertNil(app.value(of: play))
        XCTAssertTrue(player.loadVideo(url: TestPaths.fixture("core-red-silent.mp4"), displayTitle: "Red"))
        let deadline = Date().addingTimeInterval(5)
        while !player.isVideoLoaded, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(app.value(of: play), 0)
        player.restoreCuePoint(0)
        let cue = add(.button, [link(play.surface, .cue)]), button = add(.button, [link(play.surface, .playPause)])
        model.press(cue, from: .pointer)
        XCTAssertTrue(player.isCuePreviewing)
        XCTAssertFalse(model.isOn(try control(button)))
        tap(button)
        XCTAssertTrue(model.isOn(try control(button)))
        model.release(cue, from: .pointer)
        XCTAssertEqual(player.playbackState, .playing, "it does not go back to the cue point")
        tap(button)
        XCTAssertEqual(app.value(of: play), 0)

        // Held, Play is let go before Cue: the preview is one again.
        _ = player.seek(toNormalized: 0)
        while player.normalizedPosition > 1e-3, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        model.setMode(.hold, of: button)
        model.press(cue, from: .pointer)
        tap(button)
        XCTAssertTrue(player.isCuePreviewing)
        XCTAssertEqual(player.playbackState, .playing)
        model.release(cue, from: .pointer)
        XCTAssertEqual(player.playbackState, .paused)
    }

    /// A cut, such as Volume to 0 for as long as it is held.
    func testAHeldFaderGoesBack() throws {
        let deck = open(1, [.volume: 0.8])
        let cut = add(.button, [link(1, .volume, 1, 0)], mode: .hold), low = add(.button, [link(1, .volume, 1, 0.3)], mode: .hold)
        model.press(cut, from: .pointer)
        XCTAssertEqual(deck.values[.volume], 0)
        model.press(low, from: .pointer)
        XCTAssertEqual(deck.values[.volume], 0.3)
        model.release(low, from: .pointer)
        XCTAssertEqual(deck.values[.volume], 0)
        model.release(cut, from: .pointer)
        XCTAssertEqual(deck.values[.volume], 0.8)
    }

    /// The real Master, wired as its window wires it.
    private func openMaster(_ quantizer: BeatQuantizer) -> MasterOutputViewModel {
        let master = MasterOutputViewModel(quantizer: quantizer)
        let midi = MIDIViewModel(deck: MIDIMappingStore.masterDeck, liveInputsEnabled: false)
        midi.onValueRequested = { [unowned master] in master.value(of: $0, afterWait: $1) }
        midi.onAction = { [unowned master] action in
            switch action {
            case .masterToggle: master.pressMasterToggle()
            case .masterCrossfadeA: master.pressCrossfade(to: 0)
            case .masterCrossfadeB: master.pressCrossfade(to: 1)
            default: break
            }
        }
        midi.onCCValue = { [unowned master] action, value in
            if action == .masterOpacity { master.masterOpacity = value } else if action == .masterCrossfade { master.crossfade = value }
        }
        let subscription = master.valueChanges.sink { [weak midi] in midi?.valueChanges.send() }
        cleanups.append { subscription.cancel() }
        handlers.append(midi)
        app.add(midi)
        return master
    }

    private func makeQuantizer() throws -> (BeatQuantizer, start: CFTimeInterval) {
        let suite = "DashboardAppControlTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        let clock = BeatClock()
        let start = CACurrentMediaTime()
        clock.setSource(.free(BeatTimeline(bpm: 60, anchorTime: start, beatAtAnchor: 0.5)))
        return (BeatQuantizer(clock: clock, defaults: defaults), start)
    }

    func testMastersOnOffHoldsItsOpacity() throws {
        let (quantizer, start) = try makeQuantizer()
        let master = openMaster(quantizer)
        master.masterOpacity = 0.6
        let black = add(.button, [link(5, .masterToggle, 1, 0)], mode: .hold)
        model.press(black, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0)
        model.release(black, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0.6, "its button alone would make it 100%")
        // On already, it stays at what it is.
        let on = add(.button, [link(5, .masterToggle)], mode: .hold)
        model.press(on, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0.6)
        model.release(on, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0.6)

        // Toggled it waits for the beat; held it does not.
        quantizer.setMode(.bar)
        model.press(black, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0)
        model.release(black, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0.6)
        model.setMode(.toggle, of: black)
        tap(black)
        XCTAssertEqual(master.masterOpacity, 0.6)
        XCTAssertNotNil(quantizer.moment)
        tap(black)
        XCTAssertNil(quantizer.moment, "taken back")
        tap(black)
        quantizer.runIfDue(at: start + 10)
        XCTAssertEqual(master.masterOpacity, 0)
        XCTAssertTrue(model.isOn(try control(black)))
    }

    /// Off waits for the bar when a blackout is held and let go: Master goes off all the same.
    func testAHoldOnMasterKeepsWhatWaits() throws {
        let (quantizer, _) = try makeQuantizer()
        let master = openMaster(quantizer)
        quantizer.setMode(.bar)
        let black = add(.button, [link(5, .masterOpacity, 1, 0)], mode: .hold), on = add(.button, [link(5, .masterToggle)], mode: .hold)
        master.masterOpacity = 0.6
        master.pressMasterToggle()
        model.press(on, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0.6)
        model.press(black, from: .pointer)
        model.release(black, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0.6)
        model.release(on, from: .pointer)
        XCTAssertEqual(master.masterOpacity, 0)
        master.pressMasterToggle()
        tap(black)
        XCTAssertEqual(master.masterOpacity, 1)
        // And → B.
        let cut = add(.button, [link(5, .masterCrossfade, 1, 0)], mode: .hold)
        master.crossfade = 0
        master.pressCrossfade(to: 1)
        model.press(cut, from: .pointer)
        XCTAssertEqual(master.crossfade, 0)
        model.release(cut, from: .pointer)
        XCTAssertEqual(master.crossfade, 1)
    }

    func testTheCrossfadersButtonsAreLitOnTheWay() throws {
        let (quantizer, _) = try makeQuantizer()
        let master = openMaster(quantizer)
        let toB = add(.button, [link(5, .masterCrossfadeB)]), knob = add(.knob, [link(5, .masterCrossfade)])
        master.crossfade = 0.25
        XCTAssertEqual(model.shownValue(of: try control(knob)), 0.25)
        master.fadeBeats = 4
        tap(toB)
        XCTAssertTrue(model.isOn(try control(toB)))
        model.turn(knob, to: 0.5)
        XCTAssertFalse(model.isOn(try control(toB)), "a hand on the fader ends the fade")
        XCTAssertEqual(master.crossfade, 0.5)
    }

    /// A mini deck's layer: On/Off waits for the beat, held it does not.
    func testAMiniDecksLayer() throws {
        PlaylistViewModel.shared.activeDecks = [:]
        let (quantizer, start) = try makeQuantizer()
        let master = MasterOutputViewModel(quantizer: quantizer)
        master.setLayersModeEnabled(true)
        master.activate()
        let number = try XCTUnwrap(MiniDeckRegistry.shared.reserveNumber())
        let mini = MiniDeckController(number: number, player: PlayerViewModel(miniDeckNumber: number),
                                      midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        mini.master = master
        mini.start()
        cleanups.append { mini.stop() }
        app.add(mini.midi)
        for target in AppControlTarget.all(on: number) where target.action.linkKind != .press {
            XCTAssertEqual(app.value(of: target) == nil, target.action == .playPause, target.action.rawValue)
        }
        let knob = add(.knob, [link(number, .layerOpacity)])
        model.turn(knob, to: 0.5)
        XCTAssertEqual(mini.layer?.opacity, 0.5)
        mini.setLayerOpacity(0.8)
        XCTAssertEqual(model.shownValue(of: try control(knob)), 0.8)

        let hide = add(.button, [link(number, .layerVisible, 1, 0)], mode: .hold)
        quantizer.setMode(.bar)
        model.press(hide, from: .pointer)
        XCTAssertEqual(mini.layer?.enabled, false)
        XCTAssertNil(quantizer.moment)
        model.release(hide, from: .pointer)
        XCTAssertEqual(mini.layer?.enabled, true)
        model.setMode(.toggle, of: hide)
        tap(hide)
        XCTAssertEqual(mini.layer?.enabled, true)
        // Held while a press waits, it comes in its place, and the release goes to what was to come.
        model.setMode(.hold, of: hide)
        model.press(hide, from: .pointer)
        XCTAssertEqual(mini.layer?.enabled, false)
        XCTAssertNil(quantizer.moment)
        model.release(hide, from: .pointer)
        XCTAssertEqual(mini.layer?.enabled, false)
        master.setLayerEnabled(id: try XCTUnwrap(mini.layer?.id), enabled: true)
        model.setMode(.toggle, of: hide)
        tap(hide)
        quantizer.runIfDue(at: start + 10)
        XCTAssertEqual(mini.layer?.enabled, false)
        mini.stop()
        XCTAssertEqual(model.reach.absence(of: .app(.init(surface: number, action: .layerVisible))), "Not open now")
    }

    // MARK: Presses

    /// Cue, Slow and Fast go on while the button is down, in either mode.
    func testHeldActionsEndWithTheRelease() throws {
        let deck = open(1)
        for mode in [FXSwitchMode.toggle, .hold] {
            deck.log = []
            let button = add(.button, [link(1, .cue), link(1, .nudgeFast)], mode: mode)
            try map(button, note: 36)
            model.press(button, from: .pointer)
            note(36, on: true)
            XCTAssertEqual(deck.log, ["Cue", "Fast"], "a second input holds the same press")
            XCTAssertTrue(model.isOn(try control(button)))
            model.release(button, from: .pointer)
            XCTAssertEqual(deck.log.count, 2)
            note(36, on: false)
            XCTAssertEqual(deck.log, ["Cue", "Fast", "Cue up", "Fast up"])
            XCTAssertFalse(model.isOn(try control(button)))
            // Deleted while it is down.
            model.press(button, from: .pointer)
            model.setEditing(true)
            model.select([button])
            model.deleteSelection()
            XCTAssertEqual(deck.log.suffix(2), ["Cue up", "Fast up"])
            model.setEditing(false)
        }
    }

    /// Of several buttons and of the window's own mapped inputs the last one up ends it.
    func testHoldersShareOneCue() throws {
        let one = open(1), two = open(2)
        let both = add(.button, [link(1, .cue), link(2, .cue)]), single = add(.button, [link(1, .cue)])
        model.press(both, from: .pointer)
        tap(single)
        XCTAssertEqual(one.log, ["Cue"])
        XCTAssertTrue(MIDIMappingStore.forDeck(1).setMapping(MIDIMap(target: .action(.cue), channel: 0, noteOrCC: 40, isCC: false,
                                                                     deviceID: 0, deviceName: "All")))
        func pad(_ isOn: Bool) {
            one.midi.processMIDIForTesting(MIDIMessageWithSource(status: isOn ? 0x90 : 0x80, data1: 40, data2: isOn ? 100 : 0,
                                                                 sourceID: 42, sourceName: "Test"))
        }
        pad(true)
        model.release(both, from: .pointer)
        XCTAssertEqual([one.log, two.log], [["Cue"], ["Cue", "Cue up"]])
        model.press(single, from: .pointer)
        pad(false)
        XCTAssertEqual(one.log, ["Cue"])
        model.release(single, from: .pointer)
        XCTAssertEqual(one.log, ["Cue", "Cue up"])

        // Its window closes while it is held, and opens again.
        model.press(single, from: .pointer)
        one.isOpen = false
        model.release(single, from: .pointer)
        one.isOpen = true
        XCTAssertEqual(one.log.suffix(2), ["Cue", "Cue up"])
        pad(true)
        XCTAssertEqual(one.log.last, "Cue", "nothing holds it any more")
        pad(false)
        // Choosing an input for it ends it, as it ends the mapped ones.
        model.press(single, from: .pointer)
        one.midi.toggleMappingMode()
        XCTAssertEqual(one.log.last, "Cue up")
        let count = one.log.count
        model.release(single, from: .pointer)
        XCTAssertEqual(one.log.count, count)
        one.midi.toggleMappingMode()
    }

    /// A deck with four hot cues, 1–4, and its own controller.
    private func openDeckWithHotCues() async throws -> DeckController {
        let deck = DeckController(midi: MIDIViewModel(deck: 1, liveInputsEnabled: false))
        deck.start()
        cleanups.append { deck.stop() }
        app.add(deck.midi)
        // A copy: hot cues are saved by the file's path.
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let video = url.deletingLastPathComponent().appendingPathComponent("hot-cues.mp4")
        try FileManager.default.copyItem(at: TestPaths.fixture("core-red-silent.mp4"), to: video)
        XCTAssertTrue(deck.player.loadVideo(url: video, displayTitle: "Red"))
        let deadline = Date().addingTimeInterval(5)
        while !deck.player.isVideoLoaded, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        for index in 0..<4 { deck.player.triggerHotCue(at: index) }
        XCTAssertEqual(setHotCues(of: deck), [0, 1, 2, 3])
        return deck
    }

    private func setHotCues(of deck: DeckController) -> [Int] {
        deck.player.hotCues.indices.filter { deck.player.hotCues[$0] != nil }
    }

    /// Hot Cue Shift clears the hot cues that are pressed while it is down, in either mode, and shows
    /// on the deck.
    func testShiftClearsHotCuesWhileItIsHeld() async throws {
        let deck = try await openDeckWithHotCues(), surface = deck.player.syphonInstanceNumber
        let shift = add(.button, [link(surface, .hotCueShift)]), one = add(.button, [link(surface, .hotCue1)])
        for (index, mode) in [FXSwitchMode.toggle, .hold].enumerated() {
            model.setMode(mode, of: shift)
            model.press(shift, from: .pointer)
            XCTAssertTrue(deck.midi.isHotCueShiftHeld)
            XCTAssertTrue(model.isOn(try control(shift)))
            tap(one)
            XCTAssertNil(deck.player.hotCues[0])
            // By the deck's own mapping too.
            deck.midi.onAction?(MIDIAction.hotCueActions[index + 1])
            XCTAssertNil(deck.player.hotCues[index + 1])
            model.release(shift, from: .pointer)
            XCTAssertFalse(deck.midi.isHotCueShiftHeld)
            XCTAssertFalse(model.isOn(try control(shift)))
            tap(one)
            XCTAssertNotNil(deck.player.hotCues[0], "without it a press sets the empty one")
        }
        // Held at the deck, it shows here.
        var changes = 0
        let subscription = model.valueChanges.sink { changes += 1 }
        defer { subscription.cancel() }
        deck.midi.setLocalHotCueShiftHeld(true)
        XCTAssertGreaterThan(changes, 0)
        XCTAssertTrue(model.isOn(try control(shift)))
        // The last one up ends it.
        model.press(shift, from: .pointer)
        deck.midi.setLocalHotCueShiftHeld(false)
        XCTAssertTrue(deck.midi.isHotCueShiftHeld)
        model.release(shift, from: .pointer)
        XCTAssertFalse(deck.midi.isHotCueShiftHeld)
    }

    /// Hot Cue Shift on a hot cue's button makes it one that clears, linked before the hot cue or after it.
    func testShiftOnAHotCuesButtonClearsIt() async throws {
        let deck = try await openDeckWithHotCues(), surface = deck.player.syphonInstanceNumber
        tap(add(.button, [link(surface, .hotCue1), link(surface, .hotCueShift)]))
        XCTAssertEqual(setHotCues(of: deck), [1, 2, 3])
        tap(add(.button, [link(surface, .hotCueShift), link(surface, .hotCue2)]))
        XCTAssertEqual(setHotCues(of: deck), [2, 3])
        // OSC that sends no release.
        let button = add(.button, [link(surface, .hotCue3), link(surface, .hotCueShift)])
        midi.onDashboard?(try control(button).mappingTarget, .tap, .osc)
        XCTAssertEqual(setHotCues(of: deck), [3])
        XCTAssertFalse(deck.midi.isHotCueShiftHeld)
    }

    /// As with the mapped inputs, it does not outlast a change of the deck's mappings or mapping mode.
    func testShiftEndsWithTheDecksMappings() throws {
        let deck = open(1)
        let shift = add(.button, [link(1, .hotCueShift)])
        let changes: [() -> Void] = [
            { deck.midi.store.mappings = [:] },
            { deck.midi.toggleMappingMode() },
            { deck.midi.toggleMappingMode() },
        ]
        for change in changes {
            deck.log = []
            model.press(shift, from: .pointer)
            XCTAssertTrue(deck.midi.isHotCueShiftHeld)
            change()
            XCTAssertFalse(deck.midi.isHotCueShiftHeld)
            model.release(shift, from: .pointer)
            XCTAssertEqual(deck.log, ["Hot Cue Shift", "Hot Cue Shift up"])
        }
    }

    func testAPressDoesItEachTime() throws {
        setChain([FXInstance(.blur, enabled: false)])
        let deck = open(1, [.hotCue1: 1, .hotCue2: 0]), on = target("blur", .on)
        let button = add(.button, [link(1, .hotCue1), link(1, .restart), DashboardLink(target: on, from: 0, to: 1)])
        tap(button)
        XCTAssertEqual(value(on), 1)
        XCTAssertTrue(model.isOn(try control(button)), "it shows the effect")
        tap(button)
        XCTAssertEqual(value(on), 0)
        XCTAssertEqual(deck.log, ["Hot Cue 1", "Restart", "Hot Cue 1", "Restart"])

        XCTAssertNil(model.reach.absence(of: .app(.init(surface: 1, action: .hotCue1))))
        XCTAssertEqual(model.reach.absence(of: .app(.init(surface: 1, action: .hotCue2))), "Empty now")
        let empty = add(.button, [link(1, .hotCue2)])
        XCTAssertFalse(model.isOn(try control(empty)))
        model.press(empty, from: .pointer)
        XCTAssertEqual(deck.log.last, "Hot Cue 2", "a press sets it")
        XCTAssertTrue(model.isOn(try control(empty)), "while it is down")
        model.release(empty, from: .pointer)
        XCTAssertFalse(model.isOn(try control(empty)))
    }

    /// OSC without a release, and what a press goes by: the time its input came.
    func testInputsPressWithTheirTime() throws {
        let clock = open(MIDIMappingStore.clockDeck), deck = open(1)
        let button = add(.button, [link(MIDIMappingStore.clockDeck, .clockTap), link(1, .cue)])
        try map(button, note: 36)
        note(36, on: true)
        note(36, on: false)
        XCTAssertEqual(clock.log, ["Tap Tempo"])
        XCTAssertNotNil(try XCTUnwrap(clock.times.first))
        XCTAssertNil(clock.midi.currentInputTime)
        tap(button)
        XCTAssertNil(try XCTUnwrap(clock.times.last), "a click counts from now")
        XCTAssertEqual(deck.log, ["Cue", "Cue up", "Cue", "Cue up"])
        midi.onDashboard?(try control(button).mappingTarget, .tap, .osc)
        XCTAssertEqual(clock.log.count, 3)
        XCTAssertEqual(deck.log.suffix(2), ["Cue", "Cue up"])
        // An OSC button that sends only its presses does not stay lit.
        let restart = add(.button, [link(1, .restart)])
        for count in 1...2 {
            midi.onDashboard?(try control(restart).mappingTarget, .press(.toggle), .osc)
            XCTAssertEqual(deck.log.filter { $0 == "Restart" }.count, count)
            XCTAssertFalse(model.isOn(try control(restart)))
        }
    }

    // MARK: Windows that come and go

    func testAClosedWindowsControlsWait() throws {
        let volume = AppControlTarget(surface: MIDIMappingStore.browserDeck, action: .volume)
        let knob = add(.knob, [link(volume.surface, .volume)]), button = add(.button, [link(volume.surface, .playPause)])
        XCTAssertEqual(model.reach.absence(of: .app(volume)), "Not open now")
        model.turn(knob, to: 0.5)
        tap(button)
        XCTAssertFalse(model.isOn(try control(button)))

        var changes = 0
        let subscription = model.valueChanges.sink { changes += 1 }
        defer { subscription.cancel() }
        var window: Window? = open(volume.surface, [.volume: 0.2])
        XCTAssertGreaterThan(changes, 0)
        XCTAssertNil(model.reach.absence(of: .app(volume)))
        XCTAssertEqual(model.shownValue(of: try control(knob)), 0.2)
        XCTAssertEqual(model.reach.absence(of: .app(.init(surface: volume.surface, action: .playPause))), "Not available now",
                       "a page without a video")
        tap(button)
        XCTAssertEqual(window?.log, ["Play/Pause"], "the browser loads its page then")
        XCTAssertFalse(model.isOn(try control(button)))
        window?.isOpen = false
        XCTAssertEqual(model.reach.absence(of: .app(volume)), "Not open now")
        window = nil
        XCTAssertNil(app.value(of: volume))
    }

    // MARK: Presets

    private func makeLibrary(_ quantizer: BeatQuantizer? = nil) throws -> FXPresetLibrary {
        let library = FXPresetLibrary(directory: url.deletingLastPathComponent().appendingPathComponent("Effect Presets", isDirectory: true))
        engine = FXMappingEngine(master: MasterOutputViewModel(quantizer: quantizer), liveInputsEnabled: false, presets: library,
                                 autosave: FXChainAutosave(url: url.deletingLastPathComponent().appendingPathComponent("chains.json"), delay: 60))
        engine.updateDecks([1: players[0], 2: players[1]])
        makeDashboards()
        return library
    }

    func testAButtonLoadsPresets() throws {
        let library = try makeLibrary()
        let wash = try library.save(named: "Wash", chain: FXChain([FXInstance(.blur)]))
        let drop = try library.save(named: "Drop", chain: FXChain([FXInstance(.invert), FXInstance(.glow)]))
        func preset(_ preset: FXPreset, _ scope: FXScope) -> DashboardTarget { .preset(.init(scope: scope, id: preset.id)) }
        let button = add(.button, [DashboardLink(target: preset(wash, .deck(1))), DashboardLink(target: preset(drop, .deck(2)))])
        XCTAssertFalse(model.isOn(try control(button)))
        tap(button)
        XCTAssertEqual(players.map { $0.fxChain.effects.map(\.kindID) }, [["blur"], ["invert", "glow"]])
        XCTAssertTrue(model.isOn(try control(button)), "while they are the chains' presets")
        engine.pressPreset(drop.id, into: .deck(1))
        XCTAssertFalse(model.isOn(try control(button)))

        XCTAssertNil(model.reach.absence(of: preset(wash, .deck(1))))
        var changes = 0
        let subscription = model.changes.sink { changes += 1 }
        defer { subscription.cancel() }
        try library.rename(wash.id, to: "Rinse")
        XCTAssertEqual(changes, 1, "the button goes by its name")
        XCTAssertEqual(model.reach.absence(of: preset(wash, .deck(3))), "Not open now")
        library.delete(wash.id)
        XCTAssertEqual(model.reach.absence(of: preset(wash, .deck(1))), "The preset is gone")
        tap(button)
        XCTAssertEqual(players[0].fxChain.effects.map(\.kindID), ["invert", "glow"])
    }

    /// The preset comes first, and the values are for its effects.
    func testAPresetWithAnEffectOfItsOwn() throws {
        let library = try makeLibrary()
        let wash = try library.save(named: "Wash", chain: FXChain([FXInstance(.blur, enabled: false)]))
        let on = target("blur", .on)
        let links = [DashboardLink(target: on, from: 0, to: 1), DashboardLink(target: .preset(.init(scope: .deck(1), id: wash.id)))]
        let button = add(.button, links)
        tap(button)
        XCTAssertEqual(value(on), 1)
        tap(button)
        XCTAssertEqual(value(on), 0)
        model.setMode(.hold, of: button)
        model.press(button, from: .pointer)
        XCTAssertEqual(value(on), 1)
        model.release(button, from: .pointer)
        XCTAssertEqual(value(on), 0)
    }

    func testAPresetWaitsForTheBeatWithQuantize() throws {
        let (quantizer, start) = try makeQuantizer()
        let library = try makeLibrary(quantizer)
        let wash = try library.save(named: "Wash", chain: FXChain([FXInstance(.blur)]))
        let button = add(.button, [DashboardLink(target: .preset(.init(scope: .deck(1), id: wash.id)))])
        quantizer.setMode(.bar)
        tap(button)
        XCTAssertTrue(players[0].fxChain.effects.isEmpty)
        XCTAssertTrue(model.isOn(try control(button)), "it turns until then")
        tap(button)
        XCTAssertNil(quantizer.moment, "pressed again, it does not come")
        XCTAssertFalse(model.isOn(try control(button)))
        tap(button)
        quantizer.runIfDue(at: start + 10)
        XCTAssertEqual(players[0].fxChain.effects.map(\.kindID), ["blur"])
        XCTAssertTrue(model.isOn(try control(button)))
    }

    // MARK: Editing

    func testUndoingAFadersEndMovesItBack() throws {
        let deck = open(1, [.volume: 1])
        let knob = add(.knob, [link(1, .volume)])
        model.turn(knob, to: 1)
        model.setEditing(true)
        model.select([knob])
        let volume = DashboardTarget.app(.init(surface: 1, action: .volume))
        model.setLink(volume, of: knob, to: 0.5)
        XCTAssertEqual(deck.values[.volume], 0.5, "it goes along")
        model.undoManager.undo()
        XCTAssertEqual(deck.values[.volume], 1)
        XCTAssertEqual(try control(knob).links, [link(1, .volume)])
        // Linking a press does nothing yet.
        let button = try XCTUnwrap(model.add(.button, linking: .app(.init(surface: 1, action: .restart))))
        model.toggleLink(to: .app(.init(surface: 1, action: .playPause)), of: button)
        model.toggleLink(to: volume, of: button)
        XCTAssertEqual(deck.log, [])
        XCTAssertEqual(try control(button).title, "Restart")
        model.undoManager.undo()
        model.undoManager.undo()
        XCTAssertEqual(try control(button).links.map(\.target), [.app(.init(surface: 1, action: .restart))])
        XCTAssertEqual(deck.log, [])
    }
}
