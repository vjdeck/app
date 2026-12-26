import AppKit
import Combine
import XCTest

/// The AppKit deck controls: the transport row, title row, rate fader and video overlay.
@MainActor
final class DeckControlViewTests: XCTestCase {
    private var players: [PlayerViewModel] = []
    private var temporaryFiles: [URL] = []

    override func tearDown() {
        players.forEach { $0.cleanup() }
        players = []
        temporaryFiles.forEach { try? FileManager.default.removeItem(at: $0) }
        temporaryFiles = []
        super.tearDown()
    }

    private func makePlayer() -> PlayerViewModel {
        let player = PlayerViewModel()
        players.append(player)
        return player
    }

    private func makeMIDI() -> MIDIViewModel {
        MIDIViewModel(deck: 1, liveInputsEnabled: false)
    }

    /// Never touches a microphone.
    private final class IdleOrchestrator: AudioSyncOrchestrating {
        var latencyCompensation: Double = 0
        func prepareVideoAudio(url: URL) async -> Bool { false }
        func resetPreparedVideoAudio() {}
        func setInputDevice(_ selection: AudioDeviceSelection) {}
        func startListening() async throws -> AsyncStream<AudioSyncEvent> { AsyncStream { $0.finish() } }
        func updateLocalTrackingEstimate(_ estimate: AudioSyncClockEstimate?) {}
        func activitySnapshot() -> AudioSyncActivitySnapshot? { nil }
        func reportRuntimeFailure(_ message: String) {}
        func stopListening() {}
    }

    private func makeSync() -> SyncViewModel {
        SyncViewModel(orchestrator: IdleOrchestrator(), inputDevice: Empty().eraseToAnyPublisher())
    }

    private func makeRow(_ player: PlayerViewModel, midi: MIDIViewModel? = nil,
                         reveal: AnyPublisher<CGFloat, Never> = Just(0).eraseToAnyPublisher()) -> DeckControlsRowView {
        let row = DeckControlsRowView(player: player, midi: midi ?? makeMIDI(), sync: makeSync(), revealProgress: reveal)
        row.frame = NSRect(x: 0, y: 0, width: 300, height: DeckControlsRowView.height)
        row.layoutSubtreeIfNeeded()
        return row
    }

    private func nextTurn() {
        let turn = expectation(description: "next main-queue turn")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 1)
    }

    private func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(_ condition: () -> Bool, _ message: String) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !condition() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), message)
    }

    private func loadFixture(_ player: PlayerViewModel) async throws {
        XCTAssertTrue(player.loadVideo(url: TestPaths.fixture("core-red-silent.mp4"), displayTitle: "Red"))
        try await waitUntil({ player.isVideoLoaded && player.durationSeconds > 0 }, "fixture did not load")
    }

    private func temporaryURL(_ ext: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vjdeck-controls-\(UUID().uuidString).\(ext)")
        temporaryFiles.append(url)
        return url
    }

    private func writePNG() throws -> URL {
        let url = temporaryURL("png")
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    private func writePDF(pages: Int) throws -> URL {
        let url = temporaryURL("pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.setFillColor(NSColor.red.cgColor)
            context.fill(box)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    private func mouseEvent(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    // MARK: Input mapping button

    func testInputMappingButtonTogglesAndFollowsMappingMode() {
        let midi = MIDIViewModel(deck: 3, liveInputsEnabled: false)
        let button = InputMappingButton(midi: midi)
        var toggles = 0
        button.onToggle = { toggles += 1 }
        defer { if midi.isMappingMode { midi.toggleMappingMode() } }

        XCTAssertEqual(button.symbolName, "link")
        XCTAssertEqual(button.borderWidth, 0, "borderless: input mapping can't itself be mapped")
        XCTAssertEqual(button.toolTip, InputMappingButton.defaultHelp)
        XCTAssertFalse(button.isActive)

        button.performClick(nil)
        XCTAssertTrue(midi.isMappingMode)
        XCTAssertTrue(button.isActive, "lit at once, not on the next turn")
        XCTAssertEqual(button.contentTintColor, .systemOrange)
        XCTAssertEqual(toggles, 1, "runs after the toggle")

        // Mapping mode ended elsewhere, e.g. by another window's button.
        midi.toggleMappingMode()
        XCTAssertFalse(button.isActive)

        // A deck number change replaces the store: the button follows the new one.
        midi.toggleMappingMode()
        midi.updateDeck(4)
        XCTAssertFalse(button.isActive)
        midi.toggleMappingMode()
        XCTAssertTrue(button.isActive)
    }

    // MARK: Controls row

    func testControlsRowClosesUpWithoutTheFXButtonWhileFXIsDisabled() {
        let player = makePlayer()
        let row = makeRow(player)
        XCTAssertFalse(row.effectsButton.isHidden)
        player.setFXDisabled(true)
        nextTurn()
        row.layoutSubtreeIfNeeded()
        XCTAssertTrue(row.effectsButton.isHidden)
        XCTAssertEqual(shape(row.mappingButton).maxX, 300)
        XCTAssertEqual(shape(row.syncButton).maxX, shape(row.lockButton).minX - 4)
        player.setFXDisabled(false)
        nextTurn()
        row.layoutSubtreeIfNeeded()
        XCTAssertFalse(row.effectsButton.isHidden)
        XCTAssertEqual(shape(row.syncButton).maxX, shape(row.effectsButton).minX - 4)
    }

    func testControlsRowFollowsLoopAndLockAndKeepsTheTrailingButtonsAtTheEdge() {
        let player = makePlayer()
        let row = makeRow(player)

        // Auto Sync, then the buttons that can't be mapped side by side, input mapping last.
        XCTAssertEqual(shape(row.mappingButton).maxX, 300)
        XCTAssertEqual(shape(row.lockButton).maxX, shape(row.mappingButton).minX - ToolbarButtonLook.spacing)
        XCTAssertEqual(shape(row.effectsButton).maxX, shape(row.lockButton).minX - ToolbarButtonLook.spacing)
        XCTAssertEqual(shape(row.syncButton).maxX, shape(row.effectsButton).minX - 4)
        for button in [row.effectsButton, row.lockButton, row.mappingButton] {
            XCTAssertEqual(shape(button).size, ToolbarControlButton.size)
            XCTAssertEqual(button.borderWidth, 0)
            XCTAssertEqual(button.fillColor, .clear, "borderless at rest")
        }
        XCTAssertEqual(shape(row.playButton), NSRect(x: 0, y: 0, width: 32, height: 26))
        XCTAssertEqual(shape(row.cueButton).minX, 36)
        XCTAssertEqual(shape(row.hotCueButton).size, NSSize(width: 18, height: 26))
        XCTAssertEqual(row.hotCueButton.borderWidth, 0, "the hot cue disclosure can't be mapped")
        XCTAssertEqual(row.hotCueButton.fillColor, .clear)
        XCTAssertTrue(row.resetButton.isHidden)
        XCTAssertTrue(row.previousPageButton.isHidden)

        player.isLooping = false
        nextTurn()
        XCTAssertEqual(row.loopButton.contentTintColor, .white.withAlphaComponent(0.5))
        player.isLooping = true
        nextTurn()
        XCTAssertEqual(row.loopButton.contentTintColor, .systemCyan)

        row.lockButton.performClick(nil)
        XCTAssertTrue(player.isMediaLoadLocked)
        nextTurn()
        XCTAssertTrue(row.lockButton.isActive)
        XCTAssertEqual(row.lockButton.contentTintColor, .systemCyan)
        XCTAssertEqual(row.lockButton.toolTip, "Media changes are locked during playback")

        // Effects: cyan while an effect is on, and a press asks the deck to open the window.
        var effectsOpened = 0
        row.onShowEffects = { effectsOpened += 1 }
        row.effectsButton.performClick(nil)
        XCTAssertEqual(effectsOpened, 1)
        XCTAssertFalse(row.effectsButton.isActive)
        player.setFXChain(FXChain([FXInstance(.invert)]))
        nextTurn()
        XCTAssertTrue(row.effectsButton.isActive)
        XCTAssertEqual(row.effectsButton.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                       .systemCyan)
    }

    func testAutoSyncButtonIsDisabledWithoutAudioAndSaysWhy() {
        let player = makePlayer()
        let row = makeRow(player)
        XCTAssertFalse(row.syncButton.isEnabled)
        XCTAssertEqual(row.syncButton.toolTip, "Auto Sync: no audio to match against")
    }

    func testAutoSyncHelpOutsideTheRangeFollowsWhetherARangeIsSet() {
        let player = makePlayer()
        let sync = makeSync()
        let row = DeckControlsRowView(player: player, midi: makeMIDI(), sync: sync,
                                      revealProgress: Just(0).eraseToAnyPublisher())
        player.durationSeconds = 100
        sync.state = .outsideRange(130)
        nextTurn()
        XCTAssertEqual(row.syncButton.toolTip, "Auto Sync: the audio is near or past the end of the media")

        player.restorePlaybackRange(PlaybackRange(start: 0.1, end: 0.2))
        nextTurn()
        XCTAssertEqual(row.syncButton.toolTip,
                       "Auto Sync: the audio is outside the playback range, which keeps looping until the audio returns",
                       "setting a range updates the help without waiting for the next match")
    }

    func testPlayActsWhenTheButtonGoesDown() {
        let row = makeRow(makePlayer(), midi: makeMIDI())
        // Setting the mask returns the one it had.
        let mask = row.playButton.sendAction(on: [.leftMouseDown])
        XCTAssertEqual(mask, Int(NSEvent.EventTypeMask.leftMouseDown.rawValue))
    }

    func testCueHoldsWhilePressedAndPicksTheActionInMappingMode() {
        let player = makePlayer()
        let midi = makeMIDI()
        let row = makeRow(player, midi: midi)
        var log: [String] = []
        row.cueButton.onPress = { log.append("press") }
        row.cueButton.onRelease = { log.append("release") }

        row.cueButton.mouseDown(with: mouseEvent(.leftMouseDown))
        XCTAssertTrue(row.cueButton.isPressed)
        row.cueButton.mouseUp(with: mouseEvent(.leftMouseUp))
        XCTAssertEqual(log, ["press", "release"])

        midi.toggleMappingMode()
        row.cueButton.mouseDown(with: mouseEvent(.leftMouseDown))
        row.cueButton.mouseUp(with: mouseEvent(.leftMouseUp))
        XCTAssertEqual(log, ["press", "release"], "a mapping press neither previews nor returns")
        XCTAssertEqual(midi.pendingAction, .cue)
        midi.toggleMappingMode()

        // A press still held when the button goes away is released.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 40), styleMask: [],
                              backing: .buffered, defer: true)
        window.contentView?.addSubview(row)
        row.cueButton.mouseDown(with: mouseEvent(.leftMouseDown))
        row.removeFromSuperview()
        XCTAssertEqual(log, ["press", "release", "press", "release"])
        XCTAssertFalse(row.cueButton.isPressed)
    }

    func testHotCueDisclosureTogglesAndTurnsWithTheReveal() {
        let player = makePlayer()
        let reveal = PassthroughSubject<CGFloat, Never>()
        let row = makeRow(player, reveal: reveal.eraseToAnyPublisher())
        var toggles = 0
        row.onToggleHotCues = { toggles += 1 }

        row.hotCueButton.performClick(nil)
        XCTAssertEqual(toggles, 1)
        row.isHotCueExpanded = true
        XCTAssertTrue(row.hotCueButton.isExpanded)
        XCTAssertEqual(row.hotCueButton.toolTip,
                       "Hide hot cue buttons. MIDI controls and timeline cues remain active.")
        reveal.send(0.5)
        XCTAssertEqual(row.hotCueButton.progress, 0.5)
    }

    // MARK: Hot cues

    private func makeHotCueRow(_ player: PlayerViewModel, midi: MIDIViewModel) -> DeckHotCueRowView {
        let row = DeckHotCueRowView(player: player, midi: midi)
        row.labelWidth = 200
        row.frame = NSRect(x: 0, y: 0, width: 600, height: DeckHotCueRowView.height)
        row.layoutSubtreeIfNeeded()
        return row
    }

    func testHotCueRowPutsShiftAtTheVideosEdgeAndSharesTheRestAmongThePads() {
        let row = makeHotCueRow(makePlayer(), midi: makeMIDI())
        XCTAssertEqual(shape(row.shiftButton), NSRect(x: 158, y: 0, width: 42, height: 26))
        XCTAssertEqual(row.pads.count, 8)
        XCTAssertEqual(shape(row.pads[0]).minX, 210)
        XCTAssertEqual(shape(row.pads[7]).maxX, 600)
        for (left, right) in zip(row.pads, row.pads.dropFirst()) {
            XCTAssertEqual(shape(right).minX - shape(left).maxX, 4, accuracy: 0.5)
            XCTAssertEqual(shape(right).width, shape(left).width, accuracy: 0.5)
        }
        XCTAssertLessThanOrEqual(shape(row.titleLabel).maxX, shape(row.shiftButton).minX - 8)
    }

    func testHotCuePadsWaitForATimelineAndPickTheirActionInMappingMode() {
        let player = makePlayer()
        let midi = makeMIDI()
        let row = makeHotCueRow(player, midi: midi)
        let pad = row.pads[2]
        XCTAssertEqual(pad.alphaValue, 0.5, "no timeline, the pads look disabled")
        XCTAssertEqual(pad.toolTip, "Hot Cue 3 — Click to save the current position.")
        pad.performClick(nil)
        XCTAssertNil(player.hotCues[2])

        player.restoreHotCues([nil, nil, 0.5, nil, nil, nil, nil, nil])
        nextTurn()
        XCTAssertTrue(pad.padState.isSet)
        XCTAssertTrue(pad.toolTip?.hasPrefix("Hot Cue 3 — Jump to") == true)

        midi.toggleMappingMode()
        nextTurn()
        XCTAssertEqual(pad.alphaValue, 1)
        pad.performClick(nil)
        XCTAssertEqual(midi.pendingAction, .hotCue3)
        nextTurn()
        XCTAssertTrue(pad.padState.isPending)
        XCTAssertEqual(pad.borderWidth, 2)
        midi.toggleMappingMode()
    }

    func testHotCueShiftHoldsWhilePressedAndLetsGoForMappingMode() {
        let midi = makeMIDI()
        let row = makeHotCueRow(makePlayer(), midi: midi)
        let shift = row.shiftButton

        shift.mouseDown(with: mouseEvent(.leftMouseDown))
        XCTAssertTrue(midi.isHotCueShiftHeld)
        shift.mouseUp(with: mouseEvent(.leftMouseUp))
        XCTAssertFalse(midi.isHotCueShiftHeld)

        shift.mouseDown(with: mouseEvent(.leftMouseDown))
        midi.toggleMappingMode()
        nextTurn()
        XCTAssertFalse(midi.isHotCueShiftHeld, "mapping mode lets go of a held SHIFT")
        XCTAssertFalse(shift.isPressed)
        shift.mouseDown(with: mouseEvent(.leftMouseDown))
        XCTAssertEqual(midi.pendingAction, .hotCueShift)
        XCTAssertFalse(midi.isHotCueShiftHeld)
        shift.mouseUp(with: mouseEvent(.leftMouseUp))
        midi.toggleMappingMode()

        // A press still held when the row goes away lets go.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 40), styleMask: [],
                              backing: .buffered, defer: true)
        window.contentView?.addSubview(row)
        nextTurn()
        shift.mouseDown(with: mouseEvent(.leftMouseDown))
        XCTAssertTrue(midi.isHotCueShiftHeld)
        row.removeFromSuperview()
        XCTAssertFalse(midi.isHotCueShiftHeld)
    }

    func testHotCueRevealSlidesTheRowDownAndTakesClicksOnlyWhileExpanded() {
        let presentation = HotCuePresentation()
        let reveal = DeckHotCueRevealView(player: makePlayer(), midi: makeMIDI(), presentation: presentation)
        reveal.frame = NSRect(x: 0, y: 0, width: 600, height: 0)
        presentation.reveal(to: HotCuePresentation.expandedHeight / 2)
        reveal.frame.size.height = presentation.revealHeight
        reveal.layoutSubtreeIfNeeded()
        XCTAssertEqual(reveal.row.frame.minY, 6)
        XCTAssertEqual(reveal.alphaValue, 0.5)
        XCTAssertNil(reveal.hitTest(NSPoint(x: 400, y: 12)), "folding, clicks pass through")

        reveal.isExpanded = true
        presentation.reveal(to: HotCuePresentation.expandedHeight)
        reveal.frame.size.height = presentation.revealHeight
        reveal.layoutSubtreeIfNeeded()
        XCTAssertEqual(reveal.row.frame.minY, 10)
        XCTAssertEqual(reveal.alphaValue, 1)
        XCTAssertNotNil(reveal.hitTest(NSPoint(x: 400, y: 20)))
    }

    func testStillImageShowsResetAndDisablesCueAndLoop() async throws {
        let player = makePlayer()
        let row = makeRow(player)
        XCTAssertTrue(player.loadVideo(url: try writePNG(), displayTitle: "Still"))
        try await waitUntil({ player.isStillImage }, "still image did not load")
        await nextTurn()
        row.layoutSubtreeIfNeeded()

        XCTAssertFalse(row.resetButton.isHidden)
        XCTAssertEqual(shape(row.resetButton).minX, 36)
        XCTAssertFalse(row.cueButton.acceptsPresses)
        XCTAssertFalse(row.loopButton.isEnabled)
        XCTAssertEqual(shape(row.cueButton).minX, 72)

        // Reset is bordered because it can be mapped: to Stop, which resets a still image too.
        XCTAssertEqual(row.resetButton.mappingAction, .stop)
        XCTAssertEqual(row.resetButton.borderWidth, 1)
        XCTAssertEqual(row.resetButton.toolTip, "Reset playback, rotation, and zoom")
        player.setStillImageZoomPercent(150)
        row.resetButton.performClick(nil)
        XCTAssertEqual(player.stillImageZoomPercent, 100)
        let midi = row.resetButton.midi
        midi.toggleMappingMode()
        defer { if midi.isMappingMode { midi.toggleMappingMode() } }
        player.setStillImageZoomPercent(150)
        row.resetButton.performClick(nil)
        XCTAssertEqual(midi.pendingAction, .stop, "in mapping mode a click picks Stop")
        XCTAssertEqual(player.stillImageZoomPercent, 150, "and resets nothing")
        midi.toggleMappingMode()
        // A mapped Stop input reaches `stop()`, which resets a still image like the button.
        player.stop()
        XCTAssertEqual(player.stillImageZoomPercent, 100)

        // At its minimum width nothing overlaps: the spacer keeps its 4 points.
        row.frame.size.width = DeckControlsRowView.minimumWidth(isPDF: false)
        row.layoutSubtreeIfNeeded()
        XCTAssertEqual(shape(row.syncButton).minX, shape(row.hotCueButton).maxX + 12)
        XCTAssertEqual(shape(row.mappingButton).maxX, row.bounds.width)
    }

    func testStillImageControlsFitTheirMinimumWidth() {
        let controls = DeckStillImageControlsView(player: makePlayer())
        controls.frame = NSRect(x: 0, y: 0, width: DeckStillImageControlsView.minimumWidth, height: 60)
        controls.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(controls.zoom.frame.maxX, controls.bounds.width - 10)
        // A narrow section shortens its title rather than run it into the value.
        let section = controls.rotation
        XCTAssertEqual(section.frame.width, 90)
        XCTAssertLessThan(shape(section.titleLabel).maxX, shape(section.valueLabel).minX)
    }

    func testPDFShowsPageButtonsInPlaceOfCueAndLoop() async throws {
        let player = makePlayer()
        let row = makeRow(player)
        XCTAssertTrue(player.loadVideo(url: try writePDF(pages: 2), displayTitle: "Pages"))
        try await waitUntil({ player.isPDF && player.pdfPageCount == 2 && !player.isPDFPageLoading },
                            "PDF did not load")
        await nextTurn()
        row.layoutSubtreeIfNeeded()

        XCTAssertTrue(row.cueButton.isHidden)
        XCTAssertTrue(row.loopButton.isHidden)
        XCTAssertFalse(row.previousPageButton.isHidden)
        XCTAssertFalse(row.previousPageButton.isEnabled)
        XCTAssertTrue(row.nextPageButton.isEnabled)
        XCTAssertEqual(row.pageLabel.stringValue, "1/2")
        XCTAssertEqual(shape(row.previousPageButton), NSRect(x: 72, y: 2, width: 22, height: 22))
        XCTAssertEqual(shape(row.nextPageButton).minX, 72 + 22 + 4 + 36 + 4)

        row.frame.size.width = DeckControlsRowView.minimumWidth(isPDF: true)
        row.layoutSubtreeIfNeeded()
        XCTAssertEqual(shape(row.syncButton).minX, shape(row.hotCueButton).maxX + 12)
        XCTAssertEqual(shape(row.mappingButton).maxX, row.bounds.width)
    }

    // MARK: Rate fader

    func testRateFaderDragsRightClickResetsAndShowsThePercent() {
        let player = makePlayer()
        let midi = makeMIDI()
        let settings = AppSettings.shared
        let fader = DeckRateFaderView(player: player, midi: midi, settings: settings)
        fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 100)
        fader.layoutSubtreeIfNeeded()
        let track = fader.track

        // The top of the track is the slowest rate.
        track.drag(toY: 0)
        XCTAssertTrue(midi.isLocallyEditing(.playbackRate))
        track.endEditing()
        XCTAssertEqual(player.basePlaybackRate,
                       DeckPlaybackRate.rate(forNormalizedPosition: 0, in: settings.playbackRateRange))
        nextTurn()
        XCTAssertEqual(fader.toolTip, "Playback rate \(DeckPlaybackRate.reachLabel(for: settings.playbackRateRange)) · Right-click to reset to 0%")

        fader.rightMouseDown(with: mouseEvent(.rightMouseDown))
        XCTAssertEqual(player.basePlaybackRate, DeckPlaybackRate.defaultRate)
    }

    func testRateFaderTrackTakesTheMouseOnceTheHintIsHidden() {
        let fader = DeckRateFaderView(player: makePlayer(), midi: makeMIDI(), settings: .shared)
        fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 100)
        fader.layoutSubtreeIfNeeded()
        let point = NSPoint(x: fader.track.frame.midX, y: fader.track.frame.midY)

        fader.hint.setShown(true, animated: false)
        XCTAssertFalse(fader.hitTest(point) === fader.track)
        fader.hint.setShown(false, animated: false)
        XCTAssertTrue(fader.hitTest(point) === fader.track)
    }

    func testRateFaderMappingModeShowsTheResetTarget() {
        let player = makePlayer()
        let midi = makeMIDI()
        let fader = DeckRateFaderView(player: player, midi: midi, settings: .shared)
        fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 100)
        XCTAssertTrue(fader.resetTarget.isHidden)

        midi.toggleMappingMode()
        nextTurn()
        XCTAssertFalse(fader.resetTarget.isHidden)
        fader.track.mouseDown(with: mouseEvent(.leftMouseDown))
        XCTAssertEqual(midi.pendingAction, .playbackRate)
        XCTAssertEqual(player.basePlaybackRate, DeckPlaybackRate.defaultRate, "a mapping click doesn't move the fader")
        fader.resetTarget.performClick(nil)
        XCTAssertEqual(midi.pendingAction, .playbackRateReset)
        midi.toggleMappingMode()
    }

    func testRateFaderShowsTheTrackTempoAtTheDeckRate() {
        let player = makePlayer()
        let midi = makeMIDI()
        let grids = CurrentValueSubject<BeatGrid?, Never>(nil)
        let fader = DeckRateFaderView(player: player, midi: midi, settings: .shared,
                                      beatGrid: grids.eraseToAnyPublisher(), showsTempo: true)
        fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 100)
        nextTurn()
        fader.layoutSubtreeIfNeeded()
        XCTAssertTrue(fader.bpmLabel.isHidden, "no tempo before the beats are found")
        let trackFrame = fader.track.frame

        grids.send(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: [0]))
        nextTurn()
        fader.layoutSubtreeIfNeeded()
        XCTAssertFalse(fader.bpmLabel.isHidden)
        XCTAssertEqual(fader.bpmLabel.stringValue, "120.0")
        XCTAssertEqual(fader.track.frame, trackFrame, "the tempo's line was kept for it")
        XCTAssertLessThanOrEqual(fader.bpmLabel.frame.maxY, trackFrame.minY)

        player.setBasePlaybackRate(1.04)
        nextTurn()
        XCTAssertEqual(fader.bpmLabel.stringValue, "124.8")

        midi.toggleMappingMode()
        nextTurn()
        XCTAssertTrue(fader.bpmLabel.isHidden)
        midi.toggleMappingMode()
        nextTurn()
        XCTAssertFalse(fader.bpmLabel.isHidden)

        grids.send(nil)
        nextTurn()
        XCTAssertTrue(fader.bpmLabel.isHidden, "another track without beats")
    }

    func testRateFaderTempoChangesWithTheTrack() {
        let player = makePlayer()
        // 120 BPM until 16 s, then 90.
        let beats = BeatTemposTests.beats([(120, 32), (90, 32)])
        let grid = BeatGrid(bpm: 110, beats: beats, bars: [])
        let fader = DeckRateFaderView(player: player, midi: makeMIDI(), settings: .shared,
                                      beatGrid: Just(grid).eraseToAnyPublisher(), showsTempo: true)
        nextTurn()
        XCTAssertEqual(fader.bpmLabel.stringValue, "120.0")
        player.playbackClock.jump(to: 16.1)
        nextTurn()
        XCTAssertEqual(fader.bpmLabel.stringValue, "90.0")
        player.playbackClock.jump(to: 3)
        nextTurn()
        XCTAssertEqual(fader.bpmLabel.stringValue, "120.0")
    }

    func testRateFaderKeepsItsLayoutWhenThePercentGainsADigit() {
        let settings = AppSettings.shared
        let previous = settings.playbackRateRangePercent
        defer { settings.playbackRateRangePercent = previous }
        settings.playbackRateRangePercent = 100
        let player = makePlayer()
        let midi = makeMIDI()
        let grids = CurrentValueSubject<BeatGrid?, Never>(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5], bars: [0]))
        let fader = DeckRateFaderView(player: player, midi: midi, settings: settings,
                                      beatGrid: grids.eraseToAnyPublisher(), showsTempo: true)
        fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 100)
        nextTurn()
        fader.layoutSubtreeIfNeeded()
        XCTAssertEqual(fader.percentLabel.stringValue, "+0.0%")
        let trackFrame = fader.track.frame
        let fontSize = fader.percentLabel.font?.pointSize
        let percentMidY = fader.percentLabel.frame.midY

        for rate: Float in [1.1, 0.75, 2] {
            player.setBasePlaybackRate(rate)
            nextTurn()
            fader.layoutSubtreeIfNeeded()
            let text = fader.percentLabel.stringValue
            XCTAssertEqual(fader.track.frame, trackFrame, "the track stays put at \(text)")
            XCTAssertEqual(fader.percentLabel.frame.midY, percentMidY, accuracy: 0.5, text)
            // The field takes its whole fitting width, so its centered text sits on the fader's middle.
            XCTAssertGreaterThanOrEqual(fader.percentLabel.frame.width, fader.percentLabel.fittingSize.width, text)
            XCTAssertEqual(fader.percentLabel.frame.midX, fader.bounds.midX, accuracy: 0.5, text)
            if text.count <= 6 {
                XCTAssertEqual(fader.percentLabel.font?.pointSize, fontSize, "\(text) keeps its full size")
            }
        }
        XCTAssertEqual(fader.percentLabel.stringValue, "+100.0%")
    }

    func testRateFaderTempoButtonsShowUnderThePointerInThePercentsPlace() {
        let player = makePlayer()
        let midi = makeMIDI()
        let beats = Array(stride(from: 0.0, through: 4.0, by: 0.5))
        let record = BeatGridRecord(analyzer: "Fake", system: "Test", bpm: 120, beats: beats, bars: [0, 2])
        let grids = CurrentValueSubject<BeatGrid?, Never>(BeatGrid(record))
        let fader = DeckRateFaderView(player: player, midi: midi, settings: .shared,
                                      beatGrid: grids.eraseToAnyPublisher(), showsTempo: true)
        var steps: [Bool] = []
        fader.onStepTempo = { steps.append($0) }
        fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 100)
        nextTurn()
        fader.layoutSubtreeIfNeeded()
        XCTAssertTrue(fader.halveTempoButton.isHidden)
        XCTAssertFalse(fader.percentLabel.isHidden)
        let trackFrame = fader.track.frame

        fader.tempoHoverArea.setHovering(true)
        fader.layoutSubtreeIfNeeded()
        XCTAssertFalse(fader.halveTempoButton.isHidden)
        XCTAssertFalse(fader.doubleTempoButton.isHidden)
        XCTAssertTrue(fader.percentLabel.isHidden)
        XCTAssertFalse(fader.bpmLabel.isHidden, "the tempo stays to show the step")
        XCTAssertEqual(fader.track.frame, trackFrame)
        XCTAssertLessThan(fader.halveTempoButton.frame.maxX, fader.doubleTempoButton.frame.minX)
        XCTAssertLessThanOrEqual(fader.doubleTempoButton.frame.maxY, trackFrame.minY)
        XCTAssertLessThanOrEqual(fader.bpmLabel.frame.maxY, fader.doubleTempoButton.frame.minY + 1)
        fader.halveTempoButton.performClick(nil)
        fader.doubleTempoButton.performClick(nil)
        XCTAssertEqual(steps, [false, true])

        // At 160 BPM it can't be doubled within 300.
        grids.send(BeatGrid(BeatGridRecord(analyzer: "Fake", system: "Test", bpm: 160, beats: beats, bars: [])))
        nextTurn()
        XCTAssertFalse(fader.doubleTempoButton.isEnabled)
        XCTAssertTrue(fader.halveTempoButton.isEnabled)

        midi.toggleMappingMode()
        nextTurn()
        XCTAssertTrue(fader.halveTempoButton.isHidden, "not in input mapping mode")
        midi.toggleMappingMode()
        nextTurn()

        grids.send(nil)
        nextTurn()
        XCTAssertTrue(fader.halveTempoButton.isHidden, "no tempo to step")
        XCTAssertFalse(fader.percentLabel.isHidden)

        grids.send(BeatGrid(record))
        nextTurn()
        fader.tempoHoverArea.setHovering(false)
        XCTAssertTrue(fader.halveTempoButton.isHidden)
        XCTAssertFalse(fader.percentLabel.isHidden)
    }

    func testRateFaderWithoutTempoKeepsItsOneLineHeader() {
        let tempo = DeckRateFaderView(player: makePlayer(), midi: makeMIDI(), settings: .shared, showsTempo: true)
        let plain = DeckRateFaderView(player: makePlayer(), midi: makeMIDI(), settings: .shared, showsTempo: false)
        for fader in [tempo, plain] {
            fader.frame = NSRect(x: 0, y: 0, width: DeckRateFaderView.width, height: 100)
            fader.layoutSubtreeIfNeeded()
        }
        XCTAssertGreaterThan(tempo.track.frame.minY, plain.track.frame.minY, "a line is kept for the tempo")
        XCTAssertTrue(plain.bpmLabel.isHidden)
    }

    // MARK: Video overlay

    func testAudioControlsShowUnderThePointerAndStayWhileMuted() {
        let player = makePlayer()
        let midi = makeMIDI()
        let overlay = DeckVideoOverlayView(player: player, midi: midi)
        defer { overlay.stop() }
        overlay.frame = NSRect(x: 0, y: 0, width: 240, height: 135)
        overlay.layoutSubtreeIfNeeded()
        XCTAssertFalse(overlay.audioControlsShown.fader)
        XCTAssertFalse(overlay.audioControlsShown.mute)

        overlay.setHovering(true)
        XCTAssertTrue(overlay.audioControlsShown.fader)
        XCTAssertTrue(overlay.audioControlsShown.mute)
        XCTAssertTrue(overlay.audioControlsShown.output)
        overlay.layoutSubtreeIfNeeded()
        // The fader sits above the mute button, both 8 points from the trailing edge.
        XCTAssertEqual(shape(overlay.muteButton).maxX, 232)
        XCTAssertEqual(overlay.volumeFader.frame.maxX, 232)
        XCTAssertEqual(overlay.volumeFader.frame.maxY + 4, shape(overlay.muteButton).minY, accuracy: 0.5)
        XCTAssertEqual(shape(overlay.outputButton).maxX, shape(overlay.muteButton).minX - 2)
        // Audio output can't be mapped: no border, only the fader's dark backing over the video.
        XCTAssertEqual(overlay.outputButton.borderWidth, 0)
        XCTAssertEqual(overlay.outputButton.fillColor, .black.withAlphaComponent(0.5))
        overlay.outputButton.isCustomOutput = true
        XCTAssertEqual(overlay.outputButton.borderWidth, 0, "its own output turns the icon cyan, not a border")
        overlay.outputButton.isCustomOutput = false
        // The mute button can be mapped: it keeps a border, on the same dark backing.
        XCTAssertEqual(overlay.muteButton.borderWidth, 1)
        XCTAssertEqual(overlay.muteButton.borderColor, .white.withAlphaComponent(0.15))
        XCTAssertEqual(overlay.muteButton.fillColor, .black.withAlphaComponent(0.5))

        overlay.muteButton.performClick(nil)
        XCTAssertTrue(player.isMuted)
        nextTurn()
        overlay.setHovering(false)
        XCTAssertFalse(overlay.audioControlsShown.fader)
        XCTAssertTrue(overlay.audioControlsShown.mute, "muted, the mute button stays")
        XCTAssertFalse(overlay.audioControlsShown.output)
    }

    func testHoverFadesTheAudioControlsInAndOutWhereTheyAre() {
        let player = makePlayer()
        let (overlay, window) = displayedOverlay(player: player)
        defer { overlay.stop(); window.close() }
        XCTAssertTrue(overlay.outputButton.isHidden)

        overlay.setHovering(true)
        XCTAssertEqual(overlay.outputButton.frame.midY, overlay.muteButton.frame.midY, accuracy: 0.5)
        let shown = [overlay.volumeFader, overlay.muteButton, overlay.outputButton] as [NSView]
        let frames = shown.map(\.frame)
        for view in shown {
            XCTAssertEqual(view.layer?.animation(forKey: "position"), nil, "\(type(of: view)) fades in without sliding")
        }

        RunLoop.main.run(until: Date().addingTimeInterval(DeckVideoOverlayView.fadeDuration + 0.1))
        overlay.setHovering(false)
        XCTAssertEqual(shown.map(\.frame), frames, "they fade out where they are")
        for view in shown {
            XCTAssertEqual(view.layer?.animation(forKey: "position"), nil, "\(type(of: view)) fades out without sliding")
        }
    }

    func testHoverSlidesAMutedDecksRowUpUnderTheFader() {
        let player = makePlayer()
        player.isMuted = true
        let (overlay, window) = displayedOverlay(player: player)
        defer { overlay.stop(); window.close() }
        XCTAssertFalse(overlay.muteButton.isHidden)
        XCTAssertTrue(overlay.outputButton.isHidden)

        overlay.setHovering(true)
        XCTAssertNotNil(overlay.muteButton.layer?.animation(forKey: "position"))
        XCTAssertNotNil(overlay.outputButton.layer?.animation(forKey: "position"), "it joins the row and slides with it")
        XCTAssertEqual(overlay.volumeFader.layer?.animation(forKey: "position"), nil)
    }

    private func displayedOverlay(player: PlayerViewModel) -> (DeckVideoOverlayView, NSWindow) {
        let overlay = DeckVideoOverlayView(player: player, midi: makeMIDI())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 135), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        overlay.frame = window.contentLayoutRect
        window.contentView = overlay
        nextTurn()
        overlay.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return (overlay, window)
    }

    func testVolumeFaderSetsTheVolumeFromTheTop() {
        let player = makePlayer()
        let midi = makeMIDI()
        let fader = DeckVolumeFaderView(player: player, midi: midi)
        fader.frame = NSRect(x: 0, y: 0, width: DeckVolumeFaderView.width, height: 100)
        fader.drag(toY: 25)
        XCTAssertEqual(player.volume, 0.75, accuracy: 1e-6)
        XCTAssertTrue(midi.isLocallyEditing(.volume))
        fader.endEditing()
        fader.drag(toY: 140)
        XCTAssertEqual(player.volume, 0)
        fader.endEditing()

        midi.toggleMappingMode()
        fader.mouseDown(with: mouseEvent(.leftMouseDown))
        XCTAssertEqual(midi.pendingAction, .volume)
        XCTAssertEqual(player.volume, 0, "a mapping click doesn't move the fader")
        midi.toggleMappingMode()
    }

    func testRateBadgeShowsAnOffsetRateOnAPlayableTimeline() async throws {
        let player = makePlayer()
        let overlay = DeckVideoOverlayView(player: player, midi: makeMIDI())
        defer { overlay.stop() }
        overlay.frame = NSRect(x: 0, y: 0, width: 240, height: 135)
        try await loadFixture(player)
        player.setBasePlaybackRate(1.05)
        await nextTurn()
        let badge = try XCTUnwrap(overlay.subviews.compactMap { $0 as? DeckBadgeView }.first { $0.text == "x1.05" })
        XCTAssertFalse(badge.isHidden)
    }

    // MARK: Title row

    /// The close button's × follows the pointer through private AppKit names: if a macOS drops
    /// them, this fails rather than the × silently staying off.
    func testCloseButtonIsTheSystemOneWithItsHoverHooks() {
        let close = DeckWindowCloseButton()
        XCTAssertEqual(close.button.frame.size, DeckWindowCloseButton.size)
        XCTAssertTrue(close.button.responds(to: DeckWindowCloseButton.mouseEnteredOrExited))
        XCTAssertTrue(NSStringFromClass(type(of: close.button)).contains("ThemeCloseWidget"))
        XCTAssertTrue(close.responds(to: NSSelectorFromString("_mouseInGroup:")))
    }

    func testPlayOnLoadButtonSitsBeforeTheTitleAndShowsItsState() throws {
        let suite = "DeckControlViewTests.playOnLoad"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = PlayerViewModel(defaults: defaults)
        players.append(player)
        let row = DeckTitleRowView(player: player, servers: Just([]).eraseToAnyPublisher(), updater: .shared)
        row.frame = NSRect(x: 0, y: 0, width: 300, height: DeckTitleRowView.height)
        row.layoutSubtreeIfNeeded()
        let button = row.playOnLoadButton
        XCTAssertEqual(shape(button).minX, 0)
        XCTAssertLessThanOrEqual(shape(button).maxX, shape(row.titleLabel).minX)
        XCTAssertEqual(button.borderWidth, 0, "It can't be mapped")
        XCTAssertEqual(button.contentTintColor, .white.withAlphaComponent(0.4))
        XCTAssertEqual(button.fillColor, .clear)
        button.performClick(nil)
        XCTAssertTrue(player.playsOnLoad)
        XCTAssertTrue(button.isActive)
        XCTAssertEqual(button.contentTintColor, .systemCyan)
        button.performClick(nil)
        XCTAssertFalse(player.playsOnLoad)
        XCTAssertFalse(button.isActive)
    }

    func testTitleRowNamesTheInputAndEjectsOnlyWhatIsLoaded() async throws {
        let player = makePlayer()
        let servers = CurrentValueSubject<[SyphonServerInfo], Never>([])
        let row = DeckTitleRowView(player: player, servers: servers.eraseToAnyPublisher(), updater: .shared)
        row.frame = NSRect(x: 0, y: 0, width: 300, height: DeckTitleRowView.height)
        row.layoutSubtreeIfNeeded()
        XCTAssertEqual(row.titleLabel.stringValue, player.videoTitle)
        XCTAssertFalse(row.ejectButton.isEnabled)
        XCTAssertEqual(row.ejectButton.contentTintColor, .white.withAlphaComponent(ToolbarButtonLook.disabledIconAlpha))
        XCTAssertEqual(shape(row.closeButton).maxX, 300 - 3)
        XCTAssertEqual(shape(row.closeButton).size, NSSize(width: 14, height: 14))
        // More, Web Browser and the input menu sit between eject and close; Effects moved to
        // the controls row.
        XCTAssertEqual(shape(row.ejectButton).maxX, 300 - 3 - 14 - 6 - 3 * (28 + 2))

        var closed = 0
        row.actions.closeWindow = { closed += 1 }
        row.closeButton.button.performClick(nil)
        XCTAssertEqual(closed, 1)

        try await loadFixture(player)
        await nextTurn()
        XCTAssertEqual(row.titleLabel.stringValue, "Red")
        XCTAssertTrue(row.ejectButton.isEnabled)

        var toggled = 0
        row.actions.toggleURLImport = { toggled += 1 }
        let menu = row.inputButton.menuForPopUp()
        XCTAssertEqual(menu.items.map(\.title), ["Open File…", "Open URL…", "", "Syphon"])
        let openURL = try XCTUnwrap(menu.items[1].target as? NSObject)
        _ = openURL.perform(menu.items[1].action)
        XCTAssertEqual(toggled, 1)
        row.isURLImportPresented = true
        await nextTurn()
        XCTAssertTrue(row.inputButton.isActive)
        XCTAssertEqual(row.inputButton.borderWidth, 0)
        XCTAssertEqual(row.inputButton.fillColor, .systemCyan.withAlphaComponent(ToolbarButtonLook.activeFillAlpha))
        XCTAssertEqual(row.inputButton.contentTintColor, .systemCyan)
        XCTAssertEqual(row.webBrowserButton.fillColor, .clear, "Borderless at rest")
        XCTAssertEqual(row.webBrowserButton.contentTintColor, .white.withAlphaComponent(ToolbarButtonLook.iconAlpha))

        // More → Web Browser brings the window forward; only the globe button picks a tab.
        var shownWindow = 0, shownTab = 0
        row.actions.showWebBrowserWindow = { shownWindow += 1 }
        row.actions.showWebBrowser = { shownTab += 1 }
        var effectsOpened = 0
        row.actions.showEffects = { effectsOpened += 1 }
        let more = row.moreButton.menuForPopUp()
        let effects = try XCTUnwrap(more.items.first { $0.title == "Effects" })
        _ = (effects.target as? NSObject)?.perform(effects.action)
        XCTAssertEqual(effectsOpened, 1, "Effects stay in More; their button is in the controls row")
        player.setFXDisabled(true)
        XCTAssertFalse(row.moreButton.menuForPopUp().items.contains { $0.title == "Effects" })
        let webBrowser = try XCTUnwrap(more.items.first { $0.title == "Web Browser" })
        _ = (webBrowser.target as? NSObject)?.perform(webBrowser.action)
        XCTAssertEqual(shownWindow, 1)
        XCTAssertEqual(shownTab, 0)
    }

    func testMoreMenuHoldsTheOpenMenusWindowsInSections() throws {
        let row = DeckTitleRowView(player: makePlayer(), servers: Just([]).eraseToAnyPublisher(), updater: .shared)
        var opened: [String] = []
        row.actions.showMasterLayers = { opened.append("Layers") }
        row.actions.toolWindows = ["BPM Clock", "Timecode"].map { title in
            .init(title: title, symbol: "timer", show: { opened.append(title) })
        }
        row.actions.deckWindows = [.init(title: "Dual Deck", symbol: "rectangle.split.2x1", show: { opened.append("Dual Deck") })]
        row.actions.showDashboard = { opened.append("Dashboard") }
        let items = row.moreButton.menuForPopUp().items
        // An update of the app puts its own items first.
        let titles = items.map(\.title)
        let listed = Array(titles[(try XCTUnwrap(titles.firstIndex(of: "Decks")))...])
        let browser = WebBrowserFeature.isEnabled ? ["Web Browser"] : []
        XCTAssertEqual(listed, ["Decks", "New Deck", "New Mini Deck", "Dual Deck", "Media", "Playlist"] + browser
            + ["Output", "Effects", "Master Output", "Layers",
               "Control", "BPM Clock", "Timecode", "Dashboard", "", "Settings…"])
        XCTAssertEqual(items.filter(\.isSectionHeader).map(\.title), ["Decks", "Media", "Output", "Control"])
        let windows = ["Dual Deck", "Layers", "BPM Clock", "Timecode", "Dashboard"]
        for title in windows {
            let item = try XCTUnwrap(items.first { $0.title == title })
            XCTAssertNotNil(item.image, "\(title) has an icon")
            _ = (item.target as? NSObject)?.perform(item.action)
        }
        XCTAssertEqual(opened, windows)
    }

    func testToolbarButtonTakesItsSizeAndTintAndDropsHoverWhenHidden() throws {
        let size = NSSize(width: 22, height: 22)
        let button = ToolbarControlButton(symbol: "minus", pointSize: 10, weight: .medium, size: size)
        XCTAssertEqual(button.intrinsicContentSize, size)
        button.restingTint = .systemRed
        XCTAssertEqual(button.contentTintColor, .systemRed)
        button.isEnabled = false
        XCTAssertEqual(button.contentTintColor, .white.withAlphaComponent(ToolbarButtonLook.disabledIconAlpha))
        button.isEnabled = true
        XCTAssertEqual(button.fillColor, .clear)

        let entered = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                                                           timestamp: 0, windowNumber: 0, context: nil,
                                                           eventNumber: 0, trackingNumber: 0, userData: nil))
        button.mouseEntered(with: entered)
        XCTAssertEqual(button.fillColor, .white.withAlphaComponent(ToolbarButtonLook.hoverFillAlpha))
        button.isHidden = true
        XCTAssertFalse(button.isHovering, "hidden under the pointer, it hears no exit")
        button.isHidden = false
        XCTAssertEqual(button.fillColor, .clear, "and comes back without a stale highlight")
    }

    func testAPressLightsAButtonOnlyUnderThePointer() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let button = ToolbarControlButton(symbol: "minus")
        window.contentView?.addSubview(button)
        button.frame = NSRect(x: 10, y: 10, width: 28, height: 26)
        let pointer = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: pointer.x - 24, y: pointer.y - 23))
        button.updateHoverFromPointer()
        XCTAssertTrue(button.isHovering)
        // Over the window, away from the button: a view's visible part can reach past its bounds.
        window.setFrameOrigin(NSPoint(x: pointer.x - 200, y: pointer.y - 150))
        button.updateHoverFromPointer()
        XCTAssertFalse(button.isHovering)
    }

    func testOpenFileShortcutIgnoresCapsLockAndMatchesTheOKeyOnKoreanInput() throws {
        func key(_ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(DeckInputMenuButton.isOpenFileShortcut(try key("o", code: 0x1F, .command)))
        XCTAssertTrue(DeckInputMenuButton.isOpenFileShortcut(try key("O", code: 0x1F, [.command, .capsLock])))
        XCTAssertTrue(DeckInputMenuButton.isOpenFileShortcut(try key("ㅐ", code: 0x1F, .command)), "Korean 2-Set")
        XCTAssertTrue(DeckInputMenuButton.isOpenFileShortcut(try key("o", code: 0x01, .command)), "Dvorak's O")
        XCTAssertFalse(DeckInputMenuButton.isOpenFileShortcut(try key("r", code: 0x1F, .command)), "Dvorak's R key")
        XCTAssertFalse(DeckInputMenuButton.isOpenFileShortcut(try key("o", code: 0x1F, [.command, .shift])))
        XCTAssertFalse(DeckInputMenuButton.isOpenFileShortcut(try key("o", code: 0x1F, [])))
    }

    func testInputMenuLeavesOutThisDecksOwnOutputAndMaster() {
        let player = makePlayer()
        let ownApp = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "VJDeck"
        let button = DeckInputMenuButton(player: player)
        func server(_ id: String, _ app: String, _ name: String) -> SyphonServerInfo {
            SyphonServerInfo([SyphonServerDescriptionUUIDKey: id, SyphonServerDescriptionAppNameKey: app,
                              SyphonServerDescriptionNameKey: name])
        }
        button.servers = [
            server("a", ownApp, player.syphonFullName),
            server("b", ownApp, "Master"),
            server("c", ownApp, "Deck 9"),
            server("d", "Resolume", "Master"),
        ]
        XCTAssertEqual(button.visibleServers.map(\.id), ["c", "d"])
        XCTAssertEqual(button.menuForPopUp().items.last?.submenu?.items.count, 2)
    }

    /// A view's own box: its frame without what reaches past it (a button's border, a label's insets).
    private func shape(_ view: NSView) -> NSRect {
        view.alignmentRect(forFrame: view.frame)
    }
}
