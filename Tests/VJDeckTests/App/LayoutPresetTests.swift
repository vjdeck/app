import AppKit
import XCTest

@MainActor
final class LayoutPresetTests: XCTestCase {
    private var url: URL!

    override func setUp() async throws {
        try await super.setUp()
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-LayoutPresetTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("layouts.json")
        resetStores()
    }

    override func tearDown() async throws {
        resetStores()
        UserDefaults.standard.removeObject(forKey: MIDIMappingStore.effectStorageKey)
        FXStorage.flush()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        try await super.tearDown()
    }

    private func resetStores() {
        MIDIMappingStore.removeDashboardsForTesting()
        for store in MIDIMappingStore.shared.values {
            store.clearPendingTargets()
            store.isMappingMode = false
            store.mappings = [:]
        }
        MIDIViewModel.activeMappingDeck = nil
    }

    private func note(_ action: MIDIAction, _ number: UInt8) -> MIDIMap {
        MIDIMap(action: action, channel: 0, noteOrCC: number, isCC: false, deviceID: 0, deviceName: "All")
    }

    private func reopened() -> LayoutPresetLibrary {
        FXStorage.flush()
        return LayoutPresetLibrary(url: url)
    }

    private let layout = WindowLayout(
        decks: [.init(number: 1, frame: NSRect(x: 10, y: 20, width: 578, height: 132), showsHotCues: true),
                .init(number: 3, frame: NSRect(x: 600, y: 20, width: 600, height: 200))],
        miniDecks: [.init(number: 103, frame: NSRect(x: 5, y: 6, width: 220, height: 170))],
        playlist: NSRect(x: 1, y: 2, width: 560, height: 500),
        masterOutput: NSRect(x: 3, y: 4, width: 960, height: 580),
        layers: nil,
        effects: NSRect(x: 7, y: 8, width: 440, height: 580),
        effectsTab: "deck2",
        webBrowser: nil
    )

    // MARK: - Library

    func testSavedPresetsComeBackInNameOrder() throws {
        let library = LayoutPresetLibrary(url: url)
        try library.save(named: " Show B ", windows: layout, mappings: [1: [note(.playPause, 36)]])
        try library.save(named: "show a", windows: WindowLayout(), mappings: [:])

        let loaded = reopened()
        XCTAssertEqual(loaded.presets.map(\.name), ["show a", "Show B"])
        let showB = try XCTUnwrap(loaded.presets.last)
        XCTAssertEqual(showB.windows, layout)
        XCTAssertEqual(showB.mappings[1]?.map(\.action), [.playPause])
        XCTAssertEqual(showB.mappings[1]?.first?.noteOrCC, 36)
    }

    func testNamesMustBeNewAndNotEmpty() throws {
        let library = LayoutPresetLibrary(url: url)
        let show = try library.save(named: "Show", windows: layout, mappings: [:])
        XCTAssertEqual(library.problem(with: "  "), .empty)
        XCTAssertEqual(library.problem(with: "SHOW "), .taken("Show"))
        XCTAssertNil(library.problem(with: "show", renaming: show.id), "A preset keeps its own name")
        XCTAssertThrowsError(try library.save(named: "show", windows: layout, mappings: [:]))
    }

    func testOverwriteRenameAndDeleteAreSaved() throws {
        let library = LayoutPresetLibrary(url: url)
        let show = try library.save(named: "Show", windows: layout, mappings: [:])
        let other = try library.save(named: "Other", windows: layout, mappings: [:])
        library.overwrite(show.id, windows: WindowLayout(decks: [.init(number: 2, frame: .zero)]), mappings: [2: [note(.cue, 40)]])
        try library.rename(show.id, to: "Late Show")
        library.delete(other.id)

        let loaded = reopened()
        XCTAssertEqual(loaded.presets.map(\.name), ["Late Show"])
        XCTAssertEqual(loaded.presets.first?.windows, WindowLayout(decks: [.init(number: 2, frame: .zero)]))
        XCTAssertEqual(loaded.presets.first?.mappings[2]?.map(\.action), [.cue])
    }

    /// A later build's preset, or a mapping this build lacks, must not cost the rest.
    func testUnreadablePresetsAreKeptAndUnknownMappingsSkipped() throws {
        let library = LayoutPresetLibrary(url: url)
        let show = try library.save(named: "Show", windows: layout, mappings: [1: [note(.playPause, 36)]])
        FXStorage.flush()
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        var mappings = try XCTUnwrap(records[0]["mappings"] as? [String: [[String: Any]]])
        var unknown = try XCTUnwrap(mappings["1"]?.first)
        unknown["action"] = "Some Later Action"
        mappings["1"]?.append(unknown)
        records[0]["mappings"] = mappings
        records.append(["formatVersion": LayoutPreset.formatVersion + 1, "id": UUID().uuidString, "name": "Later"])
        try JSONSerialization.data(withJSONObject: records).write(to: url)

        let loaded = LayoutPresetLibrary(url: url)
        XCTAssertEqual(loaded.presets.map(\.id), [show.id])
        XCTAssertEqual(loaded.presets.first?.mappings[1]?.map(\.action), [.playPause])
        try loaded.save(named: "Another", windows: layout, mappings: [:])
        FXStorage.flush()
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(written.compactMap { $0["name"] as? String }.sorted(), ["Another", "Later", "Show"])

        // The skipped mapping survives saving another preset and a rename; an overwrite replaces it.
        func showMappings() throws -> [[String: Any]] {
            FXStorage.flush()
            let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
            let show = try XCTUnwrap(records.first { ($0["id"] as? String) == show.id.uuidString })
            return try XCTUnwrap((show["mappings"] as? [String: [[String: Any]]])?["1"])
        }
        XCTAssertEqual(try showMappings().compactMap { $0["action"] as? String },
                       [MIDIAction.playPause.rawValue, "Some Later Action"])
        try loaded.rename(show.id, to: "Late Show")
        XCTAssertEqual(try showMappings().count, 2)
        XCTAssertEqual(LayoutPresetLibrary(url: url).preset(id: show.id)?.name, "Late Show")
        loaded.overwrite(show.id, windows: layout, mappings: [1: [note(.cue, 40)]])
        XCTAssertEqual(try showMappings().compactMap { $0["action"] as? String }, [MIDIAction.cue.rawValue])
    }

    func testALayoutWithoutWindowsIsEmpty() {
        XCTAssertTrue(WindowLayout().isEmpty)
        XCTAssertFalse(layout.isEmpty)
        XCTAssertFalse(WindowLayout(webBrowser: .zero).isEmpty)
        XCTAssertFalse(WindowLayout(miniDecks: [.init(number: 101, frame: .zero)]).isEmpty)
        for window in Self.singleWindows {
            var layout = WindowLayout()
            layout[keyPath: window.frame] = .zero
            XCTAssertFalse(layout.isEmpty, window.key)
        }
        XCTAssertTrue(WindowLayout(effectsTab: "deck2").isEmpty, "A tab without its window is no window")
    }

    /// Every single window by its key in saved layouts. Written out: users' layouts have them.
    private static let singleWindows: [(key: String, frame: WritableKeyPath<WindowLayout, NSRect?>)] = [
        ("playlist", \.playlist), ("masterOutput", \.masterOutput), ("layers", \.layers), ("effects", \.effects),
        ("webBrowser", \.webBrowser), ("bpmClock", \.bpmClock), ("timecode", \.timecode), ("cueList", \.cueList),
        ("dualDeck", \.dualDeck),
        ("dashboard", \.dashboard),
    ]

    func testSavedLayoutsKeepTheirKeys() throws {
        var layout = WindowLayout(decks: [.init(number: 2, frame: NSRect(x: 1, y: 2, width: 3, height: 4))],
                                  miniDecks: [.init(number: 104, frame: NSRect(x: 5, y: 6, width: 7, height: 8))],
                                  effectsTab: "deck2")
        var json: [String: Any] = [
            "decks": [["number": 2, "frame": [[1, 2], [3, 4]]] as [String: Any]],
            "miniDecks": [["number": 104, "frame": [[5, 6], [7, 8]]] as [String: Any]],
            "effectsTab": "deck2",
        ]
        for (i, window) in Self.singleWindows.enumerated() {
            layout[keyPath: window.frame] = NSRect(x: i, y: 10, width: 300, height: 200)
            json[window.key] = [[i, 10], [300, 200]]
        }
        layout.isDualDeckMinimal = true
        json["isDualDeckMinimal"] = true
        layout.showsDualDeckRow = true
        json["showsDualDeckRow"] = true
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(layout))
        XCTAssertEqual(encoded as? NSDictionary, json as NSDictionary)
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertEqual(try JSONDecoder().decode(WindowLayout.self, from: data), layout)

        // A layout saved before a window existed leaves it closed.
        let older = try JSONDecoder().decode(WindowLayout.self, from: Data(#"{"decks":[],"miniDecks":[]}"#.utf8))
        XCTAssertEqual(older, WindowLayout())
    }

    func testDecksSavedForLaunchComeBackWithTheirNumbersAndHotCues() {
        let frames: [[Double]] = [[1, 2, 600, 200], [3, 4, 700, 300], [5, 6, 800, 400]]
        let rects = [NSRect(x: 1, y: 2, width: 600, height: 200), NSRect(x: 3, y: 4, width: 700, height: 300),
                     NSRect(x: 5, y: 6, width: 800, height: 400)]
        let decks = WindowLayout.Deck.saved(frames: frames, numbers: [2, 0, 4], hotCuesShown: [false, true, false])
        XCTAssertEqual(decks.map(\.frame), rects)
        XCTAssertEqual(decks.map(\.number), [2, nil, 4])
        XCTAssertEqual(decks.map(\.showsHotCues), [false, true, false])

        // From 2.0.5, or left over from other decks: folded.
        for shown in [[], [true], [true, true, true, true]] {
            let older = WindowLayout.Deck.saved(frames: frames, numbers: [], hotCuesShown: shown)
            XCTAssertEqual(older.map(\.frame), rects)
            XCTAssertEqual(older.map(\.number), [nil, nil, nil])
            XCTAssertEqual(older.map(\.showsHotCues), [false, false, false])
        }
        // A frame that cannot be read takes only its own deck with it.
        let broken = WindowLayout.Deck.saved(frames: [[1], frames[1]], numbers: [1, 3], hotCuesShown: [false, true])
        XCTAssertEqual(broken, [.init(number: 3, frame: rects[1], showsHotCues: true)])
        XCTAssertTrue(WindowLayout.Deck.saved(frames: [], numbers: [], hotCuesShown: []).isEmpty)
    }

    // MARK: - Mappings

    func testReplacingMappingsReplacesEveryStore() {
        let deck1 = MIDIMappingStore.forDeck(1)
        let deck2 = MIDIMappingStore.forDeck(2)
        deck1.setMapping(note(.playPause, 36))
        deck2.setMapping(note(.cue, 37))
        let blur = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .on)
        MIDIMappingStore.effects.setMapping(MIDIMap(target: .effect(blur), keyboardInput: KeyboardInput(
            keyCode: 11, characters: "b", modifiers: 0)))
        let saved = MIDIMappingStore.allMappings()
        XCTAssertEqual(Set(saved.keys), [1, 2, MIDIMappingStore.effectsDeck])

        deck1.setMapping(note(.stop, 50))
        MIDIMappingStore.forDeck(3).setMapping(note(.cue, 51))
        MIDIMappingStore.effects.mappings = [:]
        deck2.isMappingMode = true
        deck2.pendingAction = .playPause

        MIDIMappingStore.replaceAllMappings(with: saved) { _ in true }
        XCTAssertEqual(deck1.mappings(for: .playPause).map(\.noteOrCC), [36])
        XCTAssertFalse(deck1.hasMapping(for: .stop))
        XCTAssertEqual(deck2.mappings(for: .cue).map(\.noteOrCC), [37])
        XCTAssertTrue(MIDIMappingStore.forDeck(3).mappings.isEmpty, "A store the preset lacks ends up empty")
        XCTAssertTrue(MIDIMappingStore.effects.hasMapping(for: .effect(blur)))
        XCTAssertFalse(deck2.isMappingMode)
        XCTAssertNil(deck2.pendingAction)

        // The stores saved what they hold, as they do for every change.
        deck1.reloadForTesting()
        XCTAssertEqual(deck1.mappings(for: .playPause).map(\.noteOrCC), [36])
        XCTAssertFalse(deck1.hasMapping(for: .stop))
    }

    /// A handler that stays open turns off the LEDs of inputs that changed, keeps the learned
    /// route of an unchanged All Devices input, and never sends a fader a value.
    func testLEDsFollowTheLayoutsInputs() {
        let midi = MIDIViewModel(deck: 1, liveInputsEnabled: false)
        defer { midi.cancelMapping() }
        midi.store.setMapping(note(.playPause, 36))
        midi.store.setMapping(note(.loopToggle, 37))
        midi.store.setMapping(MIDIMap(action: .volume, channel: 0, noteOrCC: 7, isCC: true, deviceID: 0, deviceName: "All"))
        var sent: [MIDIMessageWithSource] = []
        midi.feedbackSenderForTesting = { sent.append($0); return true }
        // A press from the controller teaches the All Devices mappings where their LEDs are.
        for number: UInt8 in [36, 37] {
            midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x90, data1: number, data2: 127,
                                                             sourceID: 42, sourceName: "Controller"))
            midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x80, data1: number, data2: 0,
                                                             sourceID: 42, sourceName: "Controller"))
        }
        var syncs = 0
        midi.onFeedbackSyncRequested = { syncs += 1 }
        let before = midi.stateFeedbackInputs()
        XCTAssertNil(before[.volume], "Faders show no state")
        sent.removeAll()

        MIDIMappingStore.replaceAllMappings(with: [1: [note(.playPause, 36), note(.loopToggle, 40)]]) { _ in true }
        midi.releaseReplacedInputs(from: before)
        XCTAssertEqual(syncs, 0, "The LEDs light only once every handler has turned its old inputs off")
        midi.requestFeedbackSync()
        XCTAssertEqual(syncs, 1)
        XCTAssertEqual(sent.map(\.data1), [37], "Only the input that changed goes off")
        XCTAssertEqual(sent.first?.data2, 0)
        XCTAssertEqual(sent.first?.sourceID, 42)

        sent.removeAll()
        midi.updateFeedback(action: .playPause, isOn: true)
        XCTAssertEqual(sent.map(\.sourceID), [42], "An unchanged input keeps reaching its controller")
    }

    /// A route learned for a mapping that was deleted before the load does not carry over to the
    /// layout's new All Devices input for that action.
    func testNewInputDoesNotReuseADeletedMappingsRoute() {
        let midi = MIDIViewModel(deck: 1, liveInputsEnabled: false)
        defer { midi.cancelMapping() }
        midi.store.setMapping(note(.playPause, 36))
        var sent: [MIDIMessageWithSource] = []
        midi.feedbackSenderForTesting = { sent.append($0); return true }
        midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x90, data1: 36, data2: 127,
                                                         sourceID: 42, sourceName: "Controller"))
        midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x80, data1: 36, data2: 0,
                                                         sourceID: 42, sourceName: "Controller"))
        midi.store.removeMapping(for: .playPause, kind: .midi)
        let before = midi.stateFeedbackInputs()
        XCTAssertNil(before[.playPause])

        MIDIMappingStore.replaceAllMappings(with: [1: [note(.playPause, 40)]]) { _ in true }
        midi.releaseReplacedInputs(from: before)
        sent.removeAll()
        midi.updateFeedback(action: .playPause, isOn: true)
        XCTAssertFalse(sent.contains { $0.sourceID == 42 }, "The new input has not told where its controller is")
    }

    /// An input that moves from one handler to another: the old owner's off goes before the new
    /// owner's LED, so the LED ends up showing the new owner's state.
    func testInputMovingBetweenHandlersEndsLit() {
        let browser = MIDIViewModel(deck: MIDIMappingStore.browserDeck, liveInputsEnabled: false)
        let master = MIDIViewModel(deck: MIDIMappingStore.masterDeck, liveInputsEnabled: false)
        defer { browser.cancelMapping(); master.cancelMapping() }
        let input = { (action: MIDIAction) in
            MIDIMap(action: action, channel: 0, noteOrCC: 36, isCC: false, deviceID: 42, deviceName: "Controller")
        }
        browser.store.setMapping(input(.playPause))
        var sent: [UInt8] = []
        browser.feedbackSenderForTesting = { sent.append($0.data2); return true }
        master.feedbackSenderForTesting = { sent.append($0.data2); return true }
        master.onFeedbackSyncRequested = { master.updateFeedback(action: .masterToggle, isOn: true) }
        let handlers = [master, browser]
        let before = handlers.map { $0.stateFeedbackInputs() }

        MIDIMappingStore.replaceAllMappings(
            with: [MIDIMappingStore.masterDeck: [input(.masterToggle)]]
        ) { _ in true }
        for (handler, inputs) in zip(handlers, before) { handler.releaseReplacedInputs(from: inputs) }
        for handler in handlers { handler.requestFeedbackSync() }
        XCTAssertEqual(sent.last, 127)
    }

    func testClosingDeckTurnsOffOnlyStateLEDs() {
        let midi = MIDIViewModel(deck: 1, liveInputsEnabled: false)
        defer { midi.cancelMapping() }
        midi.store.setMapping(MIDIMap(action: .playPause, channel: 0, noteOrCC: 36, isCC: false, deviceID: 42, deviceName: "Controller"))
        midi.store.setMapping(MIDIMap(action: .volume, channel: 0, noteOrCC: 7, isCC: true, deviceID: 42, deviceName: "Controller"))
        var sent: [MIDIMessageWithSource] = []
        midi.feedbackSenderForTesting = { sent.append($0); return true }
        midi.turnOffStateFeedback()
        XCTAssertEqual(sent.map(\.data1), [36])
        XCTAssertEqual(sent.map(\.data2), [0])
    }

    func testInputsLoadingAGonePresetAreLeftOut() {
        let kept = UUID()
        let gone = UUID()
        let maps = [kept, gone].enumerated().map { i, id in
            MIDIMap(target: .preset(FXPresetTarget(scope: .master, id: id)), channel: 0, noteOrCC: UInt8(60 + i),
                    isCC: false, deviceID: 0, deviceName: "All")
        }
        MIDIMappingStore.replaceAllMappings(with: [MIDIMappingStore.effectsDeck: maps]) { $0 == kept }
        XCTAssertTrue(MIDIMappingStore.effects.hasMapping(for: .preset(FXPresetTarget(scope: .master, id: kept))))
        XCTAssertFalse(MIDIMappingStore.effects.hasMapping(for: .preset(FXPresetTarget(scope: .master, id: gone))))
    }

    func testInputsOfAGoneDashboardControlAreLeftOut() {
        let kept = DashboardMappingTarget(id: UUID(), isButton: false)
        let gone = DashboardMappingTarget(id: UUID(), isButton: false)
        let maps = [kept, gone].enumerated().map { i, control in
            MIDIMap(target: .dashboard(control), channel: 0, noteOrCC: UInt8(60 + i), isCC: true, deviceID: 0, deviceName: "All")
        }
        MIDIMappingStore.addDashboards([MIDIMappingStore.dashboardDeck])
        MIDIMappingStore.replaceAllMappings(with: [MIDIMappingStore.dashboardDeck: maps], hasControl: { $0 == kept.id },
                                            hasPreset: { _ in true })
        XCTAssertEqual(MIDIMappingStore.forDeck(MIDIMappingStore.dashboardDeck).mappings.keys.compactMap(\.dashboard), [kept])
    }
}
