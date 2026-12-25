import AppKit
import Combine
import XCTest

/// The Dual Deck window: Master Output's decks A and B in one window, with the views of their own.
@MainActor
final class DualDeckTests: XCTestCase {
    /// A deck window's content, as `DeckWindowRootView` lends it.
    private final class Deck: NSView, DualDeckGuest {
        let player: PlayerViewModel
        let midi: MIDIViewModel
        let parts: DeckParts
        private(set) var opened: [URL] = []
        var hiddenWindow: NSWindow?
        var isUnused = false

        init(number: Int) {
            player = PlayerViewModel()
            player.syphonInstanceNumber = number
            midi = MIDIViewModel(deck: number, liveInputsEnabled: false)
            let sync = SyncViewModel()
            let none = Just<WaveformData?>(nil).eraseToAnyPublisher()
            parts = DeckParts(
                videoOverlay: DeckVideoOverlayView(player: player, midi: midi),
                titleRow: DeckTitleRowView(player: player, servers: Just([]).eraseToAnyPublisher(), updater: .shared),
                scene: NSView(),
                waveformStrip: DeckWaveformStripView(player: player, midi: midi, waveform: none),
                overviewBar: DeckOverviewBarView(player: player, sync: sync, waveform: none),
                statusLine: DeckStatusLineView(player: player, sync: sync),
                controlsRow: DeckControlsRowView(player: player, midi: midi, sync: sync,
                                                 revealProgress: Just(0).eraseToAnyPublisher()),
                rateFader: DeckRateFaderView(player: player, midi: midi, settings: .shared)
            )
            super.init(frame: NSRect(x: 0, y: 0, width: 578, height: 160))
            views.forEach(addSubview)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        private var views: [NSView] {
            [parts.videoOverlay, parts.titleRow, parts.scene, parts.overviewBar, parts.statusLine, parts.controlsRow, parts.rateFader]
        }

        func lendParts(to host: NSView) {
            parts.setInDualDeck(true)
            views.forEach(host.addSubview)
        }

        func takeBackParts() {
            parts.setInDualDeck(false)
            views.forEach(addSubview)
        }

        func openDropped(_ url: URL) { opened.append(url) }

        /// Where all of its views are; nil when they are apart.
        var place: NSView? {
            let places = Set(views.map { $0.superview.map(ObjectIdentifier.init) })
            return places.count == 1 ? views[0].superview : nil
        }

        /// As a closing deck: it gives back its number, which other tests' decks take.
        func stop() {
            parts.videoOverlay.stop()
            player.cleanup()
            hiddenWindow = nil
        }

        /// As `DeckWindowRootView`: the deck stops with its window.
        private(set) var isStopped = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            isStopped = window == nil
            if window == nil { hiddenWindow = nil }
        }
    }

    private var restoreMaster: (() -> Void)?
    private var savedDefaults: [(String, Any?)] = []
    private var master: MasterOutputViewModel!
    private var masterMIDI: MIDIViewModel!
    private var decks: [Int: Deck] = [:]
    private var windows: [NSWindow] = []
    private var openedDecks: [Int] = []
    private var moreActions = DeckTitleRowView.Actions()

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        for key in ["masterOutputDeckA", "masterOutputDeckB", WaveformZoom.defaultsKey,
                    DualDeckWindowController.stateKey, DualDeckWindowController.lastFrameKey] {
            savedDefaults.append((key, UserDefaults.standard.object(forKey: key)))
        }
        for number in 1...3 { decks[number] = Deck(number: number) }
        PlaylistViewModel.shared.activeDecks = decks.mapValues(\.player)
        master = MasterOutputViewModel()
        master.setDeckA(1)
        master.setDeckB(2)
        masterMIDI = MIDIViewModel(deck: 5, liveInputsEnabled: false)
    }

    override func tearDown() async throws {
        AppTermination.hasBegun = false
        for window in windows {
            window.delegate = nil
            window.close()
        }
        windows = []
        decks.values.forEach { $0.stop() }
        decks = [:]
        master = nil
        masterMIDI = nil
        let settled = expectation(description: "window saves")
        DispatchQueue.main.asyncAfter(deadline: .now() + WindowStateRecorder.settleDelay + 0.1) { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 5)
        restoreMaster?()
        restoreMaster = nil
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        savedDefaults = []
        try await super.tearDown()
    }

    private func makeView() -> DualDeckWindowView {
        DualDeckWindowView(master: master, masterMIDI: masterMIDI, deckNumbers: 1...4, deck: { [weak self] in self?.decks[$0] },
                           openDeck: { [weak self] in self?.openHiddenDeck($0) },
                           updater: .shared, moreActions: moreActions)
    }

    /// As `AppDelegate`: nothing but the deck has its window.
    private func openHiddenDeck(_ number: Int) {
        master.forgetSavedSide(ofDeck: number)
        openedDecks.append(number)
        let deck = Deck(number: number)
        deck.isUnused = true
        deck.hiddenWindow = makeDeckWindow(deck)
        decks[number] = deck
        PlaylistViewModel.shared.activeDecks[number] = deck.player
    }

    private func makeDeckWindow(_ deck: Deck) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 578, height: 160), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = deck
        return window
    }

    /// A view in a window that is not on screen.
    private func makeShownView(size: NSSize = DualDeckLayout.defaultSize) -> DualDeckWindowView {
        let view = makeView()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        windows.append(window)
        view.setActive(true)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func nextTurn() {
        let turn = expectation(description: "next main-queue turn")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 5)
    }

    // MARK: Decks

    func testShowsTheViewsOfMasterOutputsDecksAndGivesThemBack() throws {
        let one = try XCTUnwrap(decks[1]), two = try XCTUnwrap(decks[2])
        let view = makeShownView()
        XCTAssertTrue(view.guest(on: .a) === one)
        XCTAssertTrue(view.guest(on: .b) === two)
        for deck in [one, two] {
            XCTAssertTrue(deck.place === view)
            XCTAssertTrue(deck.parts.titleRow.closeButton.isHidden)
            XCTAssertTrue(deck.parts.controlsRow.hotCueButton.isHidden)
            XCTAssertTrue(deck.parts.statusLine.timeLabel.isHidden)
            XCTAssertTrue(deck.parts.waveformStrip.zoomInButton.isHidden)
        }
        XCTAssertNotNil(view.hotCues(for: .a))

        view.setActive(false)
        for deck in [one, two] {
            XCTAssertTrue(deck.place === deck)
            XCTAssertFalse(deck.parts.titleRow.closeButton.isHidden)
            XCTAssertFalse(deck.parts.controlsRow.hotCueButton.isHidden)
            XCTAssertFalse(deck.parts.statusLine.timeLabel.isHidden)
        }
        XCTAssertNil(view.guest(on: .a))
        XCTAssertNil(view.hotCues(for: .a))
    }

    func testFollowsMasterOutputsPickersAndSetsThem() throws {
        let view = makeShownView()
        var arrived: [Int] = [], left: [Int] = []
        view.onDecksChange = { a, l in
            arrived += a.map(\.player.syphonInstanceNumber)
            left += l.map(\.player.syphonInstanceNumber)
        }
        master.setDeckA(3)
        nextTurn()
        XCTAssertTrue(view.guest(on: .a) === decks[3])
        XCTAssertEqual(view.popUp(for: .a).selectedTag(), 3)
        XCTAssertEqual(arrived, [3])
        XCTAssertEqual(left, [1])
        XCTAssertTrue(decks[1]?.place === decks[1])

        let popUp = view.popUp(for: .b)
        XCTAssertEqual(popUp.itemTitles, ["None", "Deck 1", "Deck 2", "Deck 3", "Deck 4"])
        XCTAssertEqual(popUp.itemArray.filter { !$0.isEnabled }.map(\.tag), [3], "On A")
        XCTAssertEqual(view.popUp(for: .a).itemArray.filter { !$0.isEnabled }.map(\.tag), [2], "On B")
        popUp.selectItem(withTag: 3)
        popUp.sendAction(popUp.action, to: popUp.target)
        XCTAssertEqual(master.deckB, 2)
        XCTAssertEqual(popUp.selectedTag(), 2, "Back to its deck")
        popUp.selectItem(withTag: 1)
        popUp.sendAction(popUp.action, to: popUp.target)
        XCTAssertEqual(master.deckB, 1)
        nextTurn()
        XCTAssertTrue(view.guest(on: .b) === decks[1])
        XCTAssertEqual(left, [1, 2])
    }

    func testDecksChangingSidesStayInTheWindow() {
        let view = makeShownView()
        var changes = 0
        view.onDecksChange = { _, _ in changes += 1 }
        master.setDeckA(2)
        master.setDeckB(1)
        nextTurn()
        XCTAssertTrue(view.guest(on: .a) === decks[2])
        XCTAssertTrue(view.guest(on: .b) === decks[1])
        XCTAssertTrue(decks[1]?.place === view)
        XCTAssertTrue(decks[2]?.place === view)
        XCTAssertEqual(changes, 0, "Neither window shows for a moment")
    }

    func testASideWithoutADeckSaysWhy() {
        let view = makeShownView()
        XCTAssertEqual(view.emptyText(on: .b), "")
        master.setDeckB(nil)
        nextTurn()
        XCTAssertNil(view.guest(on: .b))
        XCTAssertTrue(decks[2]?.place === decks[2])
        XCTAssertEqual(view.emptyText(on: .b), "No deck. Choose one for B above.")
        master.setDeckB(1)
        nextTurn()
        XCTAssertTrue(view.guest(on: .a) === decks[1])
        XCTAssertNil(view.guest(on: .b), "A deck's views are in one place only")
        XCTAssertEqual(view.emptyText(on: .b), "Deck 1 is on A. Choose another deck for B above.")
    }

    func testADeckReopenedUnderItsNumberTakesTheOldOnesPlace() {
        let view = makeShownView()
        let old = decks[1]
        let new = Deck(number: 1)
        decks[1] = new
        master.setDeckA(nil)
        master.setDeckA(1)
        nextTurn()
        XCTAssertTrue(view.guest(on: .a) === new)
        XCTAssertTrue(old?.place === old)
        old?.stop()
    }

    func testOneZoomForBothWaveforms() throws {
        let one = try XCTUnwrap(decks[1]).parts.waveformStrip, two = try XCTUnwrap(decks[2]).parts.waveformStrip
        one.show(seconds: 4)
        two.show(seconds: 16)
        let view = makeShownView()
        XCTAssertEqual(two.visibleSeconds, one.visibleSeconds)
        view.zoomInButton.onPress()
        XCTAssertLessThan(one.visibleSeconds, 4)
        XCTAssertEqual(two.visibleSeconds, one.visibleSeconds)
    }

    func testACenteredPlayheadIsInTheMiddleOfTheWindow() throws {
        let settings = AppSettings.shared, saved = settings.waveformPlayheadPosition
        defer { settings.waveformPlayheadPosition = saved }
        let view = makeShownView(), deck = try XCTUnwrap(decks[1])
        let strip = deck.parts.waveformStrip
        strip.frame.size = deck.parts.scene.frame.size
        func playheadX() -> CGFloat {
            strip.needsLayout = true
            strip.layoutSubtreeIfNeeded()
            return strip.playheadLayer.frame.midX
        }
        let middle = view.bounds.midX - deck.parts.scene.frame.minX
        settings.waveformPlayheadPosition = .center
        XCTAssertEqual(playheadX(), middle, accuracy: 0.51)
        settings.waveformPlayheadPosition = .left
        let left = playheadX()

        // The halves that nudge meet there too.
        deck.player.playbackState = .playing
        defer { deck.player.playbackState = .idle }
        strip.beginDrag(atX: middle + 2)
        XCTAssertEqual(strip.currentRate, settings.fastRate)
        strip.continueDrag(toX: middle - 2)
        XCTAssertEqual(strip.currentRate, settings.slowRate)
        strip.finishInteraction()

        view.setActive(false)
        XCTAssertEqual(playheadX(), left, "Toward the left it is where it was")
        settings.waveformPlayheadPosition = .center
        XCTAssertEqual(playheadX(), strip.bounds.midX, accuracy: 0.51, "The strip's own middle in the deck's window")
    }

    func testAStillImageHasNoNumbers() async throws {
        let view = makeShownView()
        let numbers = try XCTUnwrap(view.numbers(for: .a))
        XCTAssertFalse(numbers.isHidden)
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("dual-deck-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: image) }
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 9, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: image)
        let shown = expectation(description: "still image")
        let subscription = decks[1]?.player.$isStillImage.first { $0 }.sink { _ in shown.fulfill() }
        XCTAssertEqual(decks[1]?.player.loadVideo(url: image, displayTitle: "Still"), true)
        await fulfillment(of: [shown], timeout: 10)
        subscription?.cancel()
        XCTAssertTrue(numbers.isHidden)
        XCTAssertEqual(view.numbers(for: .b)?.isHidden, false)
    }

    func testTheTemposFaceEachOtherAndHaveTheTempoButtons() throws {
        let record = BeatGridRecord(analyzer: "Fake", system: "Test", bpm: 120,
                                    beats: Array(stride(from: 0.0, through: 4.0, by: 0.5)), bars: [0, 2])
        let player = try XCTUnwrap(decks[3]).player
        let fader = DeckRateFaderView(player: player, midi: masterMIDI, settings: .shared,
                                      beatGrid: Just(BeatGrid(record)).eraseToAnyPublisher(), showsTempo: true)
        fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 142)
        var steps: [Bool] = []
        fader.onStepTempo = { steps.append($0) }
        nextTurn()
        fader.layoutSubtreeIfNeeded()
        let trackTop = fader.track.frame.minY
        fader.showsTempoLine = false
        fader.layoutSubtreeIfNeeded()
        XCTAssertTrue(fader.bpmLabel.isHidden)
        XCTAssertFalse(fader.percentLabel.isHidden)
        XCTAssertLessThan(fader.track.frame.minY, trackTop, "The track takes the tempo's line")

        for isMirrored in [false, true] {
            let numbers = DualDeckNumbersView(player: player, rateFader: fader, isMirrored: isMirrored)
            numbers.frame = NSRect(x: 0, y: 0, width: DualDeckLayout.columnMinimumWidth, height: DualDeckLayout.numbersHeight)
            numbers.layoutSubtreeIfNeeded()
            XCTAssertEqual(numbers.tempoLabel.stringValue, "120.0")
            XCTAssertEqual(numbers.tempoLabel.frame.minX < numbers.timeLabel.frame.minX, isMirrored)
            XCTAssertTrue(numbers.halveTempoButton.isHidden)

            numbers.tempoHoverArea.setHovering(true)
            numbers.layoutSubtreeIfNeeded()
            XCTAssertFalse(numbers.halveTempoButton.isHidden)
            for button in [numbers.halveTempoButton, numbers.doubleTempoButton] {
                XCTAssertTrue(numbers.tempoHoverArea.bounds.contains(button.frame))
                let shape = button.convert(button.shapeRect, to: numbers)
                XCTAssertFalse(shape.intersects(numbers.tempoLabel.frame.insetBy(dx: 2, dy: 0)))
                XCTAssertTrue(numbers.hitTest(NSPoint(x: shape.midX, y: shape.midY)) === button)
            }
            steps = []
            numbers.halveTempoButton.performClick(nil)
            numbers.doubleTempoButton.performClick(nil)
            XCTAssertEqual(steps, [false, true])
            numbers.tempoHoverArea.setHovering(false)
            XCTAssertTrue(numbers.doubleTempoButton.isHidden)
        }
        fader.showsTempoLine = true
        XCTAssertFalse(fader.bpmLabel.isHidden)
    }

    // MARK: Layout

    func testNothingOverlapsOrLeavesTheWindow() {
        for size in [DualDeckLayout.minimumSize, DualDeckLayout.defaultSize, NSSize(width: 1000, height: 700),
                     NSSize(width: 1900, height: 330), NSSize(width: 1900, height: 900)] {
            let layout = DualDeckLayout(size: size, scale: 2)
            let folded = [layout.a, layout.b].flatMap { [$0.rateFader, $0.controlsRow, $0.video] }
            XCTAssertTrue(folded.allSatisfy { $0.maxY <= size.height - DualDeckLayout.padding + 0.5 }, "\(size)")
            let unfolded = size.height + HotCuePresentation.expandedHeight
            let inside = NSRect(x: 0, y: DualDeckLayout.top, width: size.width, height: unfolded - DualDeckLayout.top)
                .insetBy(dx: DualDeckLayout.padding - 1, dy: 0)
            let sides = [layout.a, layout.b].flatMap {
                [$0.tag, $0.strip, $0.rateFader, $0.titleRow, $0.numbers, $0.overviewBar, $0.controlsRow, $0.hotCues, $0.video]
            }
            let rects = sides + [layout.crossfader]
            for (i, rect) in rects.enumerated() {
                XCTAssertTrue(inside.contains(rect), "\(size): \(i) \(rect)")
                for other in rects[(i + 1)...] {
                    let overlap = rect.intersection(other)
                    XCTAssertTrue(overlap.isEmpty || overlap.width < 0.6 || overlap.height < 0.6, "\(size): \(rect) \(other)")
                }
            }
            // The rate fader is between the tempo, at the column's inner end, and the video.
            XCTAssertEqual(layout.a.rateFader.minX - layout.a.numbers.maxX, DualDeckLayout.spacing, accuracy: 0.51)
            XCTAssertEqual(layout.b.numbers.minX - layout.b.rateFader.maxX, DualDeckLayout.spacing, accuracy: 0.51)
            XCTAssertLessThan(layout.a.rateFader.maxX, layout.a.video.minX)
            XCTAssertGreaterThan(layout.b.rateFader.minX, layout.b.video.maxX)
            XCTAssertEqual(layout.a.strip.minX, layout.b.strip.minX, "One playhead line through both")
            XCTAssertEqual(layout.a.strip.width, layout.b.strip.width)
            XCTAssertEqual(layout.a.video.width / layout.a.video.height, 16 / 9, accuracy: 0.03)
            XCTAssertEqual(layout.a.video.minX, size.width - layout.b.video.maxX, accuracy: 0.51)
            XCTAssertGreaterThanOrEqual(layout.a.status.width, 90, "Room for a playback range")
            XCTAssertEqual(layout.a.status.minX - layout.a.numbers.minX, DualDeckNumbersView.timeWidth, accuracy: 0.51)
            XCTAssertEqual(layout.b.numbers.maxX - layout.b.status.maxX, DualDeckNumbersView.timeWidth, accuracy: 0.51)
        }
    }

    func testControlsFitTheNarrowestColumn() throws {
        let view = makeShownView(size: DualDeckLayout.minimumSize)
        view.setRowShown(true, animated: false)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.crossfader.frame.width, 50)
        let row = try XCTUnwrap(decks[1]).parts.controlsRow
        row.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(row.lockButton.frame.maxX, row.bounds.width + 1)
        XCTAssertGreaterThan(row.syncButton.frame.minX, row.loopButton.frame.maxX)
        let pads = try XCTUnwrap(view.hotCues(for: .a))
        pads.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(pads.pads[0].shapeRect.width, 20)
    }

    func testHotCuesAndCrossfaderUnfoldUnderTheRest() throws {
        let view = makeShownView()
        let window = try XCTUnwrap(view.window)
        // Clear of the screen's bottom, where it would grow upwards.
        window.setFrameOrigin(NSPoint(x: 100, y: 300))
        let start = window.frame
        let videos = try [1, 2].map { try XCTUnwrap(decks[$0]).parts.videoOverlay }
        let videoFrames = videos.map(\.frame)
        XCTAssertTrue(view.row.isHidden, "Folded at first")
        XCTAssertFalse(view.popUp(for: .a).isHiddenOrHasHiddenAncestor, "The pickers are always there")
        XCTAssertLessThan(view.popUp(for: .a).frame.maxY, DualDeckLayout.top)

        view.setRowShown(true, animated: false)
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.row.isHidden)
        XCTAssertTrue(view.rowButton.isExpanded)
        XCTAssertEqual(window.frame.height, start.height + HotCuePresentation.expandedHeight)
        XCTAssertEqual(window.frame.maxY, start.maxY, "Downwards")
        XCTAssertEqual(window.minSize.height, DualDeckLayout.minimumSize.height + HotCuePresentation.expandedHeight)
        XCTAssertEqual(videos.map(\.frame), videoFrames, "Nothing above it moves")
        let pads = try XCTUnwrap(view.hotCues(for: .b))
        XCTAssertTrue(view.row.bounds.contains(pads.frame))
        XCTAssertTrue(view.row.bounds.contains(view.crossfader.frame.insetBy(dx: 0, dy: -1)), "With its mapping outline")
        XCTAssertGreaterThanOrEqual(view.row.frame.minY, videoFrames[0].maxY)

        let two = try XCTUnwrap(decks[2])
        two.midi.setLocalHotCueShiftHeld(true)
        view.crossfader.drag(to: NSPoint(x: view.crossfader.bounds.midX, y: 10))
        XCTAssertTrue(masterMIDI.isLocallyEditing(.masterCrossfade))
        view.setRowShown(false, animated: false)
        XCTAssertFalse(masterMIDI.isLocallyEditing(.masterCrossfade), "Mapped inputs move it again")
        XCTAssertFalse(two.midi.isHotCueShiftHeld, "Only the row shows SHIFT")
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.row.isHidden)
        XCTAssertEqual(window.frame, start)
        XCTAssertEqual(window.minSize, DualDeckLayout.minimumSize)
    }

    func testTheWindowIsKeptAndOpensFolded() throws {
        let controller = DualDeckWindowController(content: { self.makeView() })
        controller.showWindow()
        let window = try XCTUnwrap(controller.openWindow)
        windows.append(window)
        let view = try XCTUnwrap(window.contentView as? DualDeckWindowView)
        let start = window.frame
        view.setRowShown(true, animated: false)
        XCTAssertGreaterThan(window.frame.height, start.height)
        XCTAssertEqual(controller.layoutFrame, start)
        controller.saveState()
        XCTAssertEqual(SavedWindowFrame.load(forKey: DualDeckWindowController.stateKey), start)

        // Closing while it still unfolds, too.
        view.setRowShown(false, animated: false)
        view.setRowShown(true)
        nextTurn()
        window.close()
        XCTAssertFalse(view.row.isExpanded)
        controller.showWindow()
        XCTAssertEqual(window.frame, start)
        XCTAssertEqual(window.minSize, DualDeckLayout.minimumSize)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.row.isHidden)
    }

    func testEachPlaceBelongsToItsDeck() {
        let view = makeShownView()
        let layout = DualDeckLayout(size: view.bounds.size, scale: view.window?.backingScaleFactor ?? 2)
        XCTAssertEqual(view.side(at: NSPoint(x: layout.a.strip.maxX - 1, y: layout.a.strip.midY)), .a)
        XCTAssertEqual(view.side(at: NSPoint(x: layout.b.strip.minX + 1, y: layout.b.strip.midY)), .b)
        XCTAssertEqual(view.side(at: NSPoint(x: layout.a.video.midX, y: layout.a.video.midY)), .a)
        XCTAssertEqual(view.side(at: NSPoint(x: layout.b.titleRow.midX, y: layout.b.titleRow.midY)), .b)
    }

    // MARK: Input mapping

    func testOneButtonMapsBothDecksAndTheCrossfader() throws {
        let one = try XCTUnwrap(decks[1]), two = try XCTUnwrap(decks[2]), three = try XCTUnwrap(decks[3])
        let view = makeShownView()
        let midis = [masterMIDI!, one.midi, two.midi]
        defer { (midis + [three.midi]).forEach { $0.cancelMapping() } }
        XCTAssertTrue(one.parts.controlsRow.mappingButton.isHidden)
        XCTAssertTrue(two.parts.controlsRow.mappingButton.isHidden)
        XCTAssertGreaterThan(view.mappingButton.frame.minX, view.zoomInButton.frame.minX, "Last in the title bar")
        XCTAssertLessThanOrEqual(view.mappingButton.frame.maxX, view.bounds.width)

        view.mappingButton.performClick(nil)
        XCTAssertTrue(view.mappingButton.isActive)
        XCTAssertEqual(midis.map(\.isMappingMode), [true, true, true])

        // One control waits at a time, and the others stay ready to be clicked.
        one.midi.selectActionForMapping(.playPause)
        XCTAssertEqual(one.midi.store.pendingAction, .playPause)
        two.midi.selectActionForMapping(.cue)
        masterMIDI.selectActionForMapping(.masterCrossfade)
        XCTAssertEqual(midis.map(\.store.pendingAction), [.masterCrossfade, nil, nil])
        XCTAssertEqual(MIDIViewModel.activeMappingDeck, masterMIDI.store.deck)
        nextTurn()
        XCTAssertEqual(midis.map(\.isMappingMode), [true, true, true])

        // The deck that comes in can be mapped, and the one that left has ended.
        master.setDeckB(3)
        nextTurn()
        XCTAssertTrue(view.guest(on: .b) === three)
        XCTAssertTrue(three.midi.isMappingMode)
        XCTAssertTrue(view.mappingButton.isActive)
        XCTAssertFalse(two.midi.isMappingMode)
        XCTAssertFalse(two.parts.controlsRow.mappingButton.isHidden, "Its own window has its own")

        view.mappingButton.performClick(nil)
        XCTAssertFalse(view.mappingButton.isActive)
        XCTAssertEqual([masterMIDI!, one.midi, three.midi].map(\.isMappingMode), [false, false, false])
    }

    func testOneMoreMenuForTheWindow() throws {
        var effectsOpened = 0
        moreActions.showEffects = { effectsOpened += 1 }
        let view = makeShownView(size: DualDeckLayout.minimumSize)
        let row = try XCTUnwrap(decks[1]).parts.titleRow
        row.layoutSubtreeIfNeeded()
        XCTAssertTrue(row.moreButton.isHidden, "The window has one for both decks")
        let last = row.webBrowserButton.isHidden ? row.inputButton : row.webBrowserButton
        XCTAssertEqual(last.frame.maxX, row.bounds.width, accuracy: 6, "The others take its room")

        let buttons = [view.rowButton, view.zoomOutButton, view.zoomInButton, view.moreButton, view.mappingButton]
        for (button, next) in zip(buttons, buttons.dropFirst()) {
            XCTAssertLessThan(button.frame.midX, next.frame.midX, "Input mapping stays last")
        }
        XCTAssertGreaterThan(view.rowButton.frame.minX, view.popUp(for: .b).frame.maxX)
        let effects = try XCTUnwrap(view.moreButton.menuForPopUp().items.first { $0.title == "Effects" })
        _ = (effects.target as? NSObject)?.perform(effects.action)
        XCTAssertEqual(effectsOpened, 1)
        master.setFXDisabled(true)
        XCTAssertFalse(view.moreButton.menuForPopUp().items.contains { $0.title == "Effects" })

        view.setActive(false)
        XCTAssertFalse(row.moreButton.isHidden, "Back in the deck's own window")
    }

    func testMappingEndsForAllAtOnce() throws {
        let one = try XCTUnwrap(decks[1]), two = try XCTUnwrap(decks[2]), three = try XCTUnwrap(decks[3])
        let view = makeShownView()
        let midis = [masterMIDI!, one.midi, two.midi]
        defer { (midis + [three.midi]).forEach { $0.cancelMapping() } }

        // Another window's button takes mapping mode over.
        view.mappingButton.performClick(nil)
        three.midi.toggleMappingMode()
        nextTurn()
        XCTAssertFalse(view.mappingButton.isActive)
        XCTAssertEqual(midis.map(\.isMappingMode), [false, false, false])
        XCTAssertTrue(three.midi.isMappingMode)

        // Master Output's own ends it here too.
        view.mappingButton.performClick(nil)
        XCTAssertFalse(three.midi.isMappingMode)
        masterMIDI.toggleMappingMode()
        nextTurn()
        XCTAssertFalse(view.mappingButton.isActive)
        XCTAssertEqual(midis.map(\.isMappingMode), [false, false, false])

        // Closing the window ends it. A deck's own button is then for that deck alone.
        view.mappingButton.performClick(nil)
        view.setActive(false)
        XCTAssertFalse(view.mappingButton.isActive)
        XCTAssertEqual(midis.map(\.isMappingMode), [false, false, false])
        one.midi.toggleMappingMode()
        two.midi.toggleMappingMode()
        XCTAssertFalse(one.midi.isMappingMode)
        XCTAssertTrue(two.midi.isMappingMode)
    }

    func testADeckBeingMappedInItsOwnWindowEndsThatAsItComesIn() throws {
        let one = try XCTUnwrap(decks[1])
        defer { one.midi.cancelMapping() }
        one.midi.toggleMappingMode()
        one.midi.selectActionForMapping(.playPause)
        let view = makeShownView()
        XCTAssertTrue(view.guest(on: .a) === one)
        XCTAssertFalse(view.mappingButton.isActive)
        XCTAssertFalse(one.midi.isMappingMode)
        XCTAssertNil(one.midi.store.pendingAction)
    }

    func testMappingEndsWithAWindowThatHasNoDecks() {
        master.setDeckA(nil)
        master.setDeckB(nil)
        let view = makeShownView()
        defer { masterMIDI.cancelMapping() }
        view.mappingButton.performClick(nil)
        masterMIDI.selectActionForMapping(.masterCrossfade)
        XCTAssertNotNil(masterMIDI.store.pendingAction)
        view.setActive(false)
        XCTAssertFalse(view.mappingButton.isActive)
        XCTAssertFalse(masterMIDI.isMappingMode)
        XCTAssertNil(masterMIDI.store.pendingAction)
        XCTAssertNil(MIDIViewModel.activeMappingDeck)
    }

    // MARK: Opening decks

    func testADecksWindowDoesNotOpenRightOverAnothers() {
        let given = NSRect(x: 100, y: 200, width: 578, height: 132)
        let grown = SavedWindowFrame.grown(given, toAtLeast: NSSize(width: 578, height: 164))
        XCTAssertNotEqual(grown.origin, given.origin)
        XCTAssertEqual(SavedWindowFrame.cascaded(given, past: []), given)
        XCTAssertEqual(SavedWindowFrame.cascaded(given, past: [grown]), given.offsetBy(dx: 30, dy: -30))
        XCTAssertEqual(SavedWindowFrame.cascaded(given, past: [grown.offsetBy(dx: 30, dy: -30), grown]),
                       given.offsetBy(dx: 60, dy: -60))
    }

    func testChoosingADeckThatIsNotOpenOpensItInTheWindow() throws {
        for number in 1...3 { decks.removeValue(forKey: number)?.stop() }
        PlaylistViewModel.shared.activeDecks = [:]
        nextTurn()
        let controller = DualDeckWindowController(content: { self.makeView() })
        controller.showWindow()
        let window = try XCTUnwrap(controller.openWindow)
        windows.append(window)
        let view = try XCTUnwrap(window.contentView as? DualDeckWindowView)
        XCTAssertNil(view.guest(on: .a))
        XCTAssertEqual(view.popUp(for: .a).itemTitles, ["None", "Deck 1", "Deck 2", "Deck 3", "Deck 4"], "Open or not")
        func choose(_ number: Int, on side: DualDeckWindowView.Side) {
            autoreleasepool {
                let popUp = view.popUp(for: side)
                popUp.selectItem(withTag: number)
                popUp.sendAction(popUp.action, to: popUp.target)
            }
        }

        choose(3, on: .a)
        XCTAssertEqual(openedDecks, [3])
        XCTAssertEqual(master.deckA, 3)
        let three = try XCTUnwrap(decks[3])
        XCTAssertTrue(view.guest(on: .a) === three, "At once")
        XCTAssertEqual(three.window?.isVisible, false)
        nextTurn()
        XCTAssertFalse(three.isStopped)

        // Changed for another with nothing on it: its window never shows.
        choose(4, on: .a)
        XCTAssertEqual(openedDecks, [3, 4])
        XCTAssertNotEqual(three.window?.isVisible, true)
        XCTAssertNil(three.hiddenWindow)
        XCTAssertTrue(view.guest(on: .a) === decks[4])

        // With something on it, its window shows.
        decks[4]?.isUnused = false
        choose(1, on: .a)
        XCTAssertEqual(decks[4]?.window?.isVisible, true)
        try windows.append(XCTUnwrap(decks[4]?.window))
        XCTAssertEqual(openedDecks, [3, 4, 1])

        // An open one only comes in, and closing the window shows even an unused deck's.
        choose(4, on: .b)
        XCTAssertEqual(openedDecks, [3, 4, 1])
        XCTAssertEqual(decks[4]?.window?.isVisible, false)
        window.close()
        XCTAssertEqual(decks[1]?.window?.isVisible, true)
        XCTAssertEqual(decks[4]?.window?.isVisible, true)
        try windows.append(XCTUnwrap(decks[1]?.window))
    }

    func testADeckOpenedForASideDoesNotTakeItsSavedOne() {
        PlaylistViewModel.shared.activeDecks = [:]
        for number in 1...3 { decks.removeValue(forKey: number)?.stop() }
        UserDefaults.standard.set(0, forKey: "masterOutputDeckA")
        UserDefaults.standard.set(3, forKey: "masterOutputDeckB")
        master = MasterOutputViewModel()
        let view = makeShownView()
        let popUp = view.popUp(for: .a)
        autoreleasepool {
            popUp.selectItem(withTag: 3)
            popUp.sendAction(popUp.action, to: popUp.target)
        }
        nextTurn()
        XCTAssertEqual(master.deckA, 3)
        XCTAssertNil(master.deckB)
    }

    func testAnEmptySideGetsAnOpenDeckOrANewOne() {
        func deck(_ other: Int?, _ open: [Int], canTake: @escaping (Int) -> Bool = { _ in true }) -> Int? {
            DualDeckWindowController.deckForEmptySide(other: other, open: open, all: 1...4, canTake: canTake)
        }
        XCTAssertEqual(deck(nil, []), 1)
        XCTAssertEqual(deck(1, [1]), 2)
        XCTAssertEqual(deck(2, [2]), 1)
        XCTAssertEqual(deck(1, [1, 3]), 3, "An open deck before a new one")
        XCTAssertEqual(deck(1, [1, 2, 3], canTake: { $0 == 3 }), 3)
        XCTAssertNil(deck(1, [1, 2], canTake: { _ in false }), "It would show on Master Output: for the user to choose")
        XCTAssertEqual(deck(1, [1], canTake: { $0 != 2 }), 3, "A new deck 2 would show its Title effect")
    }

    /// AppKit lets go of a window that is not on screen, which stopped the deck in it.
    func testADeckKeepsItsWindowWhileItIsHidden() async throws {
        weak var own: NSWindow?
        autoreleasepool {
            let window = makeDeckWindow(decks[1]!)
            window.orderFront(nil)
            own = window
        }
        let controller = DualDeckWindowController(content: { self.makeView() })
        autoreleasepool { controller.showWindow() }
        try windows.append(XCTUnwrap(controller.openWindow))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNotNil(own)
        XCTAssertEqual(own?.isVisible, false)
        XCTAssertEqual(decks[1]?.isStopped, false)
        controller.openWindow?.close()
        XCTAssertEqual(own?.isVisible, true)
        XCTAssertNil(decks[1]?.hiddenWindow)
        try windows.append(XCTUnwrap(own))
    }

    // MARK: Window

    func testAMinimizedDeckWindowLeavesTheDock() async throws {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 578, height: 160),
                              styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = decks[1]
        windows.append(window)
        window.orderFront(nil)
        window.miniaturize(nil)
        for _ in 0..<50 where !window.isMiniaturized { try await Task.sleep(for: .milliseconds(100)) }
        try XCTSkipUnless(window.isMiniaturized, "This system does not minimize a test's window")
        let controller = DualDeckWindowController(content: { self.makeView() })
        controller.showWindow()
        try windows.append(XCTUnwrap(controller.openWindow))
        XCTAssertFalse(window.isMiniaturized)
        XCTAssertFalse(window.isVisible)
        controller.openWindow?.close()
        XCTAssertTrue(window.isVisible)
    }

    func testOpeningHidesTheDecksWindowsAndClosingShowsThem() throws {
        for number in 1...3 {
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 578, height: 160), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = decks[number]
            window.orderFront(nil)
            windows.append(window)
        }
        func shown() -> [Int] { (1...3).filter { decks[$0]?.window?.isVisible == true } }
        var filled = 0
        let controller = DualDeckWindowController(content: { self.makeView() }, fillSides: { filled += 1 })
        controller.showWindow()
        let window = try XCTUnwrap(controller.openWindow)
        windows.append(window)
        XCTAssertEqual(filled, 1)
        XCTAssertEqual(shown(), [3])
        master.setDeckA(3)
        nextTurn()
        XCTAssertEqual(shown(), [1])
        controller.showWindow()
        XCTAssertEqual(filled, 1, "Open already")
        window.close()
        XCTAssertEqual(shown(), [1, 2, 3])

        // At launch it comes back with the decks as they were, and quitting shows no deck window.
        controller.restoreWindow(at: nil)
        XCTAssertEqual(filled, 1)
        XCTAssertEqual(shown(), [1])
        AppTermination.begin()
        window.close()
        XCTAssertEqual(shown(), [1])
    }
}
