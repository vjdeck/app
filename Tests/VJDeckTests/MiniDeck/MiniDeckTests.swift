import CryptoKit
import UniformTypeIdentifiers
import Metal
import XCTest

@MainActor
final class MiniDeckTests: XCTestCase {
    func testNumbersStayApartFromDecksAndMappingStores() {
        XCTAssertEqual(MiniDeckNumbers.all, 101...108)
        for number in [0, 1, 4, MIDIMappingStore.masterDeck, MIDIMappingStore.browserDeck, MIDIMappingStore.effectsDeck] {
            XCTAssertFalse(MiniDeckNumbers.isMini(number))
        }
        XCTAssertEqual(MiniDeckNumbers.title(for: 101), "Mini 1")
        XCTAssertEqual(MiniDeckNumbers.title(for: 3), "Deck 3")
        XCTAssertEqual(MiniDeckNumbers.badge(for: 102), "M2")
        XCTAssertEqual(MiniDeckNumbers.badge(for: 2), "D2")
    }

    func testRegistryReservesPreferredOrLowestFreeNumber() {
        let registry = MiniDeckRegistry()
        XCTAssertEqual(registry.reserveNumber(), 101)
        XCTAssertEqual(registry.reserveNumber(preferred: 105), 105)
        // Taken, or not a mini deck number: the lowest free one instead.
        XCTAssertEqual(registry.reserveNumber(preferred: 105), 102)
        XCTAssertEqual(registry.reserveNumber(preferred: 3), 103)
        registry.releaseNumber(101)
        XCTAssertEqual(registry.reserveNumber(), 101)
        XCTAssertEqual([registry.reserveNumber(), registry.reserveNumber(), registry.reserveNumber(),
                        registry.reserveNumber()], [104, 106, 107, 108])
        XCTAssertFalse(registry.canOpenMore)
        XCTAssertNil(registry.reserveNumber())
    }

    func testEachMiniDeckHasItsOwnMappingStore() {
        for number in MiniDeckNumbers.all {
            XCTAssertEqual(MIDIMappingStore.forDeck(number).deck, number)
        }
        XCTAssertEqual(MIDIAction.Category.miniDeck.actions,
                       [.playPause, .restart, .playbackRate, .muteToggle, .volume, .layerOpacity, .layerVisible])
        XCTAssertTrue(MIDIAction.layerOpacity.isContinuous)
        XCTAssertFalse(MIDIAction.layerVisible.isContinuous)
        XCTAssertFalse(MIDIAction.Category.transport.actions.contains(.restart))
        XCTAssertFalse(MIDIAction.restart.isContinuous)
    }

    /// A deck's saved markers and range for a file show on a mini deck that loads it, so the
    /// mini deck's own edits add to them instead of wiping them.
    func testLoadingAFileRestoresItsSavedMarkersAndPlaybackRange() async throws {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("mini-deck-markers-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: TestPaths.fixture("core-long-silent.mp4"), to: source)
        defer {
            let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
            for suffix in [".json", ".metadata.json"] {
                try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(WaveformCache.hotCueSourceIdentifier(for: source) + suffix))
            }
            try? FileManager.default.removeItem(at: source)
        }
        let range = try XCTUnwrap(PlaybackRange(start: 0.1, end: 0.6))
        WaveformCache.saveMarkers([0.2, 0.5], for: source)
        WaveformCache.savePlaybackRange(range, for: source)

        let registry = MiniDeckRegistry()
        let number = registry.reserveNumber()!
        let controller = MiniDeckController(number: number, registry: registry,
                                            player: PlayerViewModel(miniDeckNumber: number),
                                            midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        controller.start()
        defer { controller.stop() }
        let player = controller.player
        XCTAssertTrue(player.loadVideo(url: source))

        let deadline = Date().addingTimeInterval(5)
        while player.markers.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(player.markers, [0.2, 0.5])
        XCTAssertEqual(player.playbackRange, range)
    }

    /// A mini deck draws no waveform, so its file's levels are read only once an effect reacts to
    /// its sound, and come from the cache the next time.
    func testAFilesLevelsAreReadOnceSomethingReactsToItsSound() throws {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("mini-deck-sound-\(UUID().uuidString).mp4")
        let audio = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        AudioUtils.putCachedPCM((0..<44_100 * 4).map { Float(sin(Double($0) * 0.01)) * 0.5 }, for: audio)
        defer {
            AudioUtils.clearPCMCache(for: audio)
            WaveformCache.clearHotCueSessionForTesting(for: source)
            let key = SHA256.hash(data: Data("\(source.lastPathComponent)|0".utf8))
                .map { String(format: "%02x", $0) }.joined()
            let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
            for suffix in [".json", ".metadata.json", ".detail"] {
                try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(key + suffix))
            }
        }
        let registry = MiniDeckRegistry()
        let number = registry.reserveNumber()!
        let controller = MiniDeckController(number: number, registry: registry,
                                            player: PlayerViewModel(miniDeckNumber: number),
                                            midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        controller.start()
        defer { controller.stop() }
        let player = controller.player
        func wait(_ message: String, until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(condition(), message)
        }
        func isUnread() -> Bool { if case .unread = player.shownSound { return true } else { return false } }

        player.markerSourceURL = source
        player.earlyAudioURL = audio
        wait("the file sounds") { isUnread() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(isUnread(), "nothing reacts to it")
        XCTAssertNil(WaveformCache.loadDetail(for: source))

        player.needsSound = true
        wait("analyzed") { player.shownSound.track != nil }
        XCTAssertNotNil(WaveformCache.loadDetail(for: source))
        let read = player.shownSound.track
        player.needsSound = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(player.shownSound.track === read, "kept while the file stays")

        // Ejected, then loaded again without its audio at hand: from the cache.
        player.earlyAudioURL = nil
        wait("nothing sounds") { if case .none = player.shownSound { return true } else { return false } }
        AudioUtils.clearPCMCache(for: audio)
        player.needsSound = true
        player.earlyAudioURL = audio
        wait("read again") { player.shownSound.track != nil }
    }

    func testMiniDeckOpensVideoOnlyWhileDecksKeepImagesAndPDFs() {
        XCTAssertFalse(MediaFileSupport.videoContentTypes.contains(.pdf))
        XCTAssertFalse(MediaFileSupport.videoContentTypes.contains(.image))
        XCTAssertTrue(MediaFileSupport.pickerContentTypes.contains(.pdf))
        XCTAssertTrue(MediaFileSupport.pickerContentTypes.contains(.image))
        XCTAssertTrue(MediaFileSupport.pickerContentTypes.contains(.movie))
    }

    func testMiniDecksHaveTheirOwnRateRangeWideByDefault() {
        XCTAssertEqual(DeckPlaybackRate.miniDeckDefaultRangePercent, 100)
        XCTAssertEqual(DeckPlaybackRate.normalizedRangePercent(7, default: DeckPlaybackRate.miniDeckDefaultRangePercent), 100)
        let settings = AppSettings.shared
        let previous = (settings.playbackRateRangePercent, settings.miniDeckPlaybackRateRangePercent)
        defer {
            settings.playbackRateRangePercent = previous.0
            settings.miniDeckPlaybackRateRangePercent = previous.1
        }
        settings.playbackRateRangePercent = 10
        settings.miniDeckPlaybackRateRangePercent = 100
        let deck = PlayerViewModel()
        let mini = PlayerViewModel(miniDeckNumber: 104)
        defer { deck.cleanup(); mini.cleanup() }
        XCTAssertEqual(deck.rateRange.percent, 10)
        XCTAssertEqual(mini.rateRange.percent, 100)

        mini.setBasePlaybackRate(1.8)
        deck.setBasePlaybackRate(1.8)
        XCTAssertEqual(mini.basePlaybackRate, 1.8, accuracy: 0.0001)
        XCTAssertEqual(deck.basePlaybackRate, 1.1, accuracy: 0.0001)
        // Narrowing the mini decks' range pulls their rate in; the Deck's range leaves them alone.
        settings.playbackRateRangePercent = 6
        XCTAssertEqual(mini.basePlaybackRate, 1.8, accuracy: 0.0001)
        settings.miniDeckPlaybackRateRangePercent = 25
        XCTAssertEqual(mini.basePlaybackRate, 1.25, accuracy: 0.0001)
    }

    func testMiniDeckPlayerPublishesSyphonUnderItsBadge() throws {
        let player = PlayerViewModel(miniDeckNumber: 103)
        defer { player.cleanup() }
        XCTAssertEqual(player.syphonInstanceNumber, 103)
        let service = try XCTUnwrap(player.syphonService)
        XCTAssertTrue(service.isActive)
        XCTAssertEqual(service.instanceNumber, 103)
        XCTAssertEqual(player.syphonFullName, "\(AppSettings.shared.syphonBaseName) M3")
    }

    func testDeckServerNameMatchesItsFullName() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let service = SyphonOutputService(device: device)
        defer { service.stop(); service.releaseNumber() }
        let name = service.startWithAutoName(baseName: "Show 2026 1")
        XCTAssertEqual(name, SyphonOutputService.serverName(baseName: "Show 2026 1", number: service.instanceNumber))
        XCTAssertTrue(name.hasPrefix("Show 2026 "))
    }

    func testReleasedDeckNumberIsNotTakenBackOnDeinit() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var old: SyphonOutputService? = SyphonOutputService(device: device)
        _ = old?.startWithAutoName()
        let number = try XCTUnwrap(old?.instanceNumber)
        old?.stop()
        old?.releaseNumber()
        let reuser = SyphonOutputService(device: device)
        defer { reuser.stop(); reuser.releaseNumber() }
        _ = reuser.startWithAutoName()
        XCTAssertEqual(reuser.instanceNumber, number)
        old = nil  // deinit must leave the reuser's number alone
        let third = SyphonOutputService(device: device)
        defer { third.stop(); third.releaseNumber() }
        _ = third.startWithAutoName()
        XCTAssertNotEqual(third.instanceNumber, number)
    }

    /// A layout preset reopens its decks under their saved numbers; a taken one falls back to the
    /// lowest free number.
    func testDeckTakesItsPreferredNumberWhenFree() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let preferred = SyphonOutputService(device: device)
        defer { preferred.stop(); preferred.releaseNumber() }
        _ = preferred.startWithAutoName(preferredNumber: 4)
        XCTAssertEqual(preferred.instanceNumber, 4)
        let taken = SyphonOutputService(device: device)
        defer { taken.stop(); taken.releaseNumber() }
        _ = taken.startWithAutoName(preferredNumber: 4)
        XCTAssertNotEqual(taken.instanceNumber, 4)
        XCTAssertTrue((1...3).contains(taken.instanceNumber))

        let player = PlayerViewModel(deckNumber: 3)
        defer { player.cleanup() }
        if taken.instanceNumber != 3 { XCTAssertEqual(player.syphonInstanceNumber, 3) }
    }

    func testCleanupRetiresTheSyphonServerRightAway() throws {
        let player = PlayerViewModel(miniDeckNumber: 104)
        let service = try XCTUnwrap(player.syphonService)
        player.cleanup()
        // Before the deferred media teardown runs, so a reopened M4 never meets the old server.
        XCTAssertFalse(service.isActive)
    }

    func testSyphonServerNames() {
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "VJDeck", number: 2), "VJDeck 2")
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "VJDeck", number: 101), "VJDeck M1")
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "Show 3", number: 108), "Show M8")
        // A base ending in a number loses only that one trailing number, as on restart.
        XCTAssertEqual(SyphonOutputService.serverName(baseName: "Show 2026 1", number: 1), "Show 2026 1")
    }

    func testControllerRegistersAndActsOnMappedInput() {
        let registry = MiniDeckRegistry()
        let number = registry.reserveNumber(preferred: 108)!
        let controller = MiniDeckController(number: number, registry: registry,
                                            player: PlayerViewModel(miniDeckNumber: number),
                                            midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        controller.start()
        XCTAssertTrue(registry.decks[number] === controller.player)

        controller.setValue(0.25, for: .volume)
        XCTAssertEqual(controller.player.volume, 0.25, accuracy: 0.0001)
        let range = AppSettings.shared.miniDeckPlaybackRateRange
        controller.setValue(1, for: .playbackRate)
        XCTAssertEqual(controller.player.basePlaybackRate, range.maximum, accuracy: 0.0001)
        controller.perform(.playbackRateReset)
        XCTAssertEqual(controller.player.basePlaybackRate, DeckPlaybackRate.defaultRate, accuracy: 0.0001)

        controller.stop()
        XCTAssertNil(registry.decks[number])
        XCTAssertTrue(registry.canOpenMore)
        XCTAssertEqual(registry.reserveNumber(preferred: number), number)
        // A stopped controller does not start again with a number it gave back.
        controller.start()
        XCTAssertNil(registry.decks[number])
    }

    func testMiniDeckIsALayerButNotAnABChoice() throws {
        let restoreState = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        defer { restoreState() }
        let previousMiniDecks = MiniDeckRegistry.shared.decks
        for number in previousMiniDecks.keys { MiniDeckRegistry.shared.unregister(number) }
        defer {
            for number in MiniDeckRegistry.shared.decks.keys { MiniDeckRegistry.shared.unregister(number) }
            for (number, player) in previousMiniDecks { MiniDeckRegistry.shared.register(number, player: player) }
        }

        PlaylistViewModel.shared.activeDecks = [:]
        let deck1 = PlayerViewModel()
        defer { deck1.cleanup() }
        let mini = PlayerViewModel(miniDeckNumber: 101)
        defer { mini.cleanup() }
        let master = MasterOutputViewModel()
        master.setLayersModeEnabled(true)
        master.activate()
        PlaylistViewModel.shared.activeDecks = [1: deck1]
        MiniDeckRegistry.shared.register(101, player: mini)

        XCTAssertEqual(master.availableDeckNumbers, [1])
        let layer = try XCTUnwrap(master.regularLayer(forDeck: 101))
        XCTAssertEqual(layer.name, "Mini 1")
        XCTAssertTrue(master.renderSnapshot().layerPlayers[101] === mini)

        master.setLayerOpacity(id: layer.id, opacity: 0.5)
        master.setLayerBlendMode(id: layer.id, blendMode: .screen)
        XCTAssertEqual(master.regularLayer(forDeck: 101)?.opacity, 0.5)
        XCTAssertEqual(master.regularLayer(forDeck: 101)?.blendMode, .screen)

        // Closed, its layer leaves the tree and comes back as it was when it reopens.
        MiniDeckRegistry.shared.unregister(101)
        XCTAssertNil(master.regularLayer(forDeck: 101))
        XCTAssertNil(master.renderSnapshot().layerPlayers[101])
        MiniDeckRegistry.shared.register(101, player: mini)
        let reopened = try XCTUnwrap(master.regularLayer(forDeck: 101))
        XCTAssertEqual(reopened.id, layer.id)
        XCTAssertEqual(reopened.opacity, 0.5)
        XCTAssertEqual(reopened.blendMode, .screen)
    }

    func testMappedInputSetsTheLayersOpacityAndShowsOrHidesIt() throws {
        let restoreState = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        defer { restoreState() }
        let previousMiniDecks = MiniDeckRegistry.shared.decks
        for number in previousMiniDecks.keys { MiniDeckRegistry.shared.unregister(number) }
        defer {
            for number in MiniDeckRegistry.shared.decks.keys { MiniDeckRegistry.shared.unregister(number) }
            for (number, player) in previousMiniDecks { MiniDeckRegistry.shared.register(number, player: player) }
        }
        PlaylistViewModel.shared.activeDecks = [:]
        let master = MasterOutputViewModel()
        master.setLayersModeEnabled(true)
        master.activate()
        let hadNumber = MiniDeckRegistry.shared.reservedNumbers.contains(102)
        try XCTSkipIf(hadNumber, "a restored Mini 2 window holds 102")
        XCTAssertEqual(MiniDeckRegistry.shared.reserveNumber(preferred: 102), 102)
        let controller = MiniDeckController(number: 102, registry: .shared,
                                            player: PlayerViewModel(miniDeckNumber: 102),
                                            midi: MIDIViewModel(deck: 102, liveInputsEnabled: false))
        controller.master = master
        controller.start()
        defer { controller.stop() }

        let layer = try XCTUnwrap(master.regularLayer(forDeck: 102))
        XCTAssertTrue(layer.enabled)
        controller.setValue(0.3, for: .layerOpacity)
        XCTAssertEqual(try XCTUnwrap(master.regularLayer(forDeck: 102)).opacity, 0.3, accuracy: 0.0001)
        controller.perform(.layerVisible)
        XCTAssertEqual(master.regularLayer(forDeck: 102)?.enabled, false)
        controller.perform(.layerVisible)
        XCTAssertEqual(master.regularLayer(forDeck: 102)?.enabled, true)

        // The window's controls go through the same calls.
        XCTAssertEqual(controller.layer?.id, layer.id)
        controller.setLayerOpacity(1.4)
        XCTAssertEqual(controller.layer?.opacity, 1)
        controller.setLayerBlendMode(.screen)
        XCTAssertEqual(master.regularLayer(forDeck: 102)?.blendMode, .screen)

        // The title row's pill shows the layer's blend mode and sets it; without a layer it is dimmed.
        _ = NSApplication.shared
        let pill = MiniDeckTitleRowView(deck: controller, master: master).blendPill
        XCTAssertTrue(pill.isEnabled)
        XCTAssertEqual(pill.selection, .screen)
        let menu = pill.makeMenu()
        menu.performActionForItem(at: try XCTUnwrap(MasterLayerBlendMode.allCases.firstIndex(of: .multiply)))
        XCTAssertEqual(master.regularLayer(forDeck: 102)?.blendMode, .multiply)
        MiniDeckRegistry.shared.unregister(102)
        XCTAssertFalse(MiniDeckTitleRowView(deck: controller, master: master).blendPill.isEnabled)
    }

    func testWindowLayoutFitsAtTheMinimumAndDefaultSizes() {
        let restoreState = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        defer { restoreState() }
        let registry = MiniDeckRegistry()
        let number = registry.reserveNumber()!
        let deck = MiniDeckController(number: number, registry: registry,
                                      player: PlayerViewModel(miniDeckNumber: number),
                                      midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        defer { deck.player.cleanup() }
        let root = MiniDeckWindowRootView(deck: deck, master: MasterOutputViewModel())
        // The rate bar takes the FX button's place while FX is disabled.
        root.frame = NSRect(origin: .zero, size: MiniDeckWindowRootView.minimumSize)
        root.layoutSubtreeIfNeeded()
        let rateWidth = root.rateBar.frame.width, mappingFrame = root.mappingButton.frame
        deck.player.setFXDisabled(true)
        root.reconcile()
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(root.effectsButton.isHidden)
        XCTAssertGreaterThan(root.rateBar.frame.width, rateWidth)
        XCTAssertEqual(root.mappingButton.frame, mappingFrame)
        deck.player.setFXDisabled(false)
        root.reconcile()
        for size in [MiniDeckWindowRootView.minimumSize, MiniDeckWindowRootView.defaultSize, NSSize(width: 600, height: 300)] {
            root.frame = NSRect(origin: .zero, size: size)
            root.layoutSubtreeIfNeeded()
            let inner = root.bounds.insetBy(dx: MiniDeckWindowRootView.padding - 1, dy: MiniDeckWindowRootView.padding - 1)
            for view in root.subviews where !view.isHidden {
                XCTAssertTrue(inner.contains(view.frame), "\(type(of: view)) \(view.frame) outside \(inner) at \(size)")
            }
            XCTAssertGreaterThanOrEqual(root.rateBar.frame.width, 40)
            XCTAssertLessThan(root.rateBar.frame.maxX, root.effectsButton.frame.minX)
            XCTAssertLessThan(root.effectsButton.frame.maxX, root.mappingButton.frame.minX)
            XCTAssertLessThan(root.restartButton.frame.maxX, root.subviews.first { $0 === root.loopButton }!.frame.minX)
            // Play acts when the button goes down; setting the mask returns the one it had.
            XCTAssertEqual(root.playButton.sendAction(on: [.leftMouseDown]),
                           Int(NSEvent.EventTypeMask.leftMouseDown.rawValue))
            // Smaller mappable buttons than a deck's.
            XCTAssertEqual(root.playButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            XCTAssertEqual(root.restartButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            // Master Output's blend mode pill sits in the title row, before eject.
            let title = root.titleRow
            title.layoutSubtreeIfNeeded()
            XCTAssertEqual(title.blendPill.frame.height, MiniDeckTitleRowView.blendPillHeight)
            XCTAssertGreaterThan(title.blendPill.frame.width, 40)
            XCTAssertTrue(title.bounds.contains(title.blendPill.frame), "pill \(title.blendPill.frame) at \(size)")
            XCTAssertLessThan(title.blendPill.frame.maxX, title.ejectButton.frame.minX)
            // Play on Load sits between the number and the title.
            let bolt = title.playOnLoadButton.shapeRect.offsetBy(dx: title.playOnLoadButton.frame.minX, dy: 0)
            XCTAssertLessThan(title.numberBadge.frame.maxX, bolt.minX)
            XCTAssertLessThan(bolt.maxX, title.blendPill.frame.minX, "bolt \(bolt), pill \(title.blendPill.frame) at \(size)")
            // The show/hide button sits under the opacity bar, as on Master Output.
            let column = root.opacityView
            column.layoutSubtreeIfNeeded()
            let eye = column.layerButton.frame.insetBy(dx: RoundedControlButton.outset, dy: RoundedControlButton.outset)
            XCTAssertTrue(column.bounds.contains(eye), "eye \(eye) at \(size)")
            XCTAssertEqual(eye.maxY, column.bounds.maxY, accuracy: 1.01)
            XCTAssertEqual(column.layerButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            // As on a deck, the volume fader, mute and output show over the video under the pointer,
            // with smaller buttons, and fit in it.
            let overlay = root.videoOverlay
            XCTAssertTrue(overlay.isCompact)
            overlay.setHovering(true)
            overlay.layoutSubtreeIfNeeded()
            XCTAssertEqual(overlay.muteButton.shapeRect.size, MiniDeckWindowRootView.buttonSize)
            for view in [overlay.volumeFader, overlay.muteButton, overlay.outputButton] as [NSView] {
                XCTAssertFalse(view.isHidden)
                XCTAssertTrue(overlay.bounds.insetBy(dx: -1, dy: -1).contains(view.frame),
                              "\(type(of: view)) \(view.frame) outside \(overlay.bounds) at \(size)")
            }
            overlay.setHovering(false)
        }
    }

    // MARK: Effects

    func testMiniDeckEffectChainsHaveTheirOwnScopes() throws {
        XCTAssertEqual(FXScope.deck(101).path, "mini1")
        XCTAssertEqual(FXScope.deck(108).path, "mini8")
        XCTAssertEqual(FXScope(path: "mini1"), .deck(101))
        XCTAssertEqual(FXScope(path: "mini8"), .deck(108))
        for path in ["mini0", "mini9", "mini10", "deck101", "deck5"] {
            XCTAssertNil(FXScope(path: path), path)
        }
        XCTAssertEqual(FXScope.deck(103).title, "Mini 3")
        XCTAssertEqual(FXScope.all, (1...4).map(FXScope.deck) + (101...108).map(FXScope.deck) + [.master])

        // After the decks, before Master, as the Effects window's tabs.
        let targets = [FXScope.master, .deck(101), .deck(2)].map {
            FXMappingTarget(scope: $0, kindID: "blur", number: 1, control: .on)
        }
        XCTAssertEqual(targets.sorted().map(\.scope), [.deck(2), .deck(101), .master])
        let target = FXMappingTarget(scope: .deck(102), kindID: "blur", number: 2, control: .mix)
        XCTAssertEqual(target.oscAddress, "/mini2/fx/blur-2/mix")
        XCTAssertEqual(FXFixedAddress(target.oscAddress), .control(target))
        XCTAssertEqual(FXFixedAddress("/mini2/fx/preset"), .preset(.deck(102)))
        XCTAssertEqual(FXFixedAddress("/mini9/fx/blur/on"), .invalid)
        XCTAssertNil(FXFixedAddress("/minimal/x"))
        let stored = try JSONDecoder().decode(FXMappingTarget.self, from: JSONEncoder().encode(target))
        XCTAssertEqual(stored, target)
    }

    func testFixedOSCReachesAMiniDecksChainOnly() {
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false)
        let deck = PlayerViewModel()
        let mini = PlayerViewModel(miniDeckNumber: 101)
        defer {
            engine.midi.cancelMapping()
            deck.cleanup()
            mini.cleanup()
        }
        engine.updateDecks([1: deck, 101: mini])
        engine.set(FXChain([FXInstance(.blur)]), for: .deck(1))
        engine.set(FXChain([FXInstance(.blur)]), for: .deck(101))
        XCTAssertTrue(mini.hasActiveFX)

        engine.midi.processOSCForTesting(OSCInputMessage(address: "/mini1/fx/blur/on", arguments: [.int32(0)],
                                                         sender: "127.0.0.1:9000"))
        engine.flush()
        XCTAssertEqual(mini.fxChain.effects.first?.enabled, false)
        XCTAssertFalse(mini.hasActiveFX)
        XCTAssertEqual(deck.fxChain.effects.first?.enabled, true)
    }

    func testAClosedMiniDeckGetsItsChainBackAndItIsSaved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-MiniDeckFX-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("effect-chains.json")
        defer {
            FXStorage.flush()
            try? FileManager.default.removeItem(at: directory)
        }
        let autosave = FXChainAutosave(url: url, delay: 60)
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false, autosave: autosave)
        let mini = PlayerViewModel(miniDeckNumber: 102)
        let reopened = PlayerViewModel(miniDeckNumber: 102)
        defer {
            engine.midi.cancelMapping()
            mini.cleanup()
            reopened.cleanup()
        }
        engine.updateDecks([102: mini])
        engine.set(FXChain([FXInstance(.blur, parameters: ["radius": .slider(0.07)])]), for: .deck(102))
        engine.updateDecks([:])
        engine.updateDecks([102: reopened])
        XCTAssertEqual(reopened.fxChain.effects.first?.value(of: .parameter("radius")), 0.07)

        autosave.flush()
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertNotNil((file?["chains"] as? [String: Any])?["mini2"])
        XCTAssertEqual(FXChainAutosave(url: url).chains[.deck(102)]?.effects.first?.value(of: .parameter("radius")), 0.07)
    }

    func testClosingWhileAHoldIsDownKeepsTheStateFromBeforeThePress() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-MiniDeckFXHold-\(UUID().uuidString)", isDirectory: true)
        defer {
            FXStorage.flush()
            try? FileManager.default.removeItem(at: directory)
        }
        let autosave = FXChainAutosave(url: directory.appendingPathComponent("effect-chains.json"), delay: 60)
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false, autosave: autosave)
        let mini = PlayerViewModel(miniDeckNumber: 101)
        let reopened = PlayerViewModel(miniDeckNumber: 101)
        defer {
            engine.midi.cancelMapping()
            mini.cleanup()
            reopened.cleanup()
        }
        engine.updateDecks([101: mini])
        engine.set(FXChain([FXInstance(.blur, enabled: false)]), for: .deck(101))
        let blur = FXMappingTarget(scope: .deck(101), kindID: "blur", number: 1, control: .on)
        engine.apply(.press(.hold), to: blur)
        engine.flush()
        XCTAssertEqual(mini.fxChain.effects.first?.enabled, true)

        // The window closes with the button still down; its release comes after.
        engine.updateDecks([:])
        XCTAssertEqual(mini.fxChain.effects.first?.enabled, false)
        engine.apply(.release(.hold), to: blur)
        engine.updateDecks([101: reopened])
        XCTAssertEqual(reopened.fxChain.effects.first?.enabled, false)
    }

    func testEffectsFollowDecksAndMiniDecksTogether() {
        let registry = MiniDeckRegistry()
        let mini = PlayerViewModel(miniDeckNumber: 103)
        defer { mini.cleanup() }
        var received: [Set<Int>] = []
        let subscription = MiniDeckRegistry.decksAndMiniDecks(nil, registry).sink { received.append(Set($0.keys)) }
        defer { subscription.cancel() }
        let decks = Set(PlaylistViewModel.shared.activeDecks.keys)
        XCTAssertEqual(received.last, decks)
        registry.register(103, player: mini)
        XCTAssertEqual(received.last, decks.union([103]))
        registry.unregister(103)
        XCTAssertEqual(received.last, decks)
    }

    func testEffectsTabsListMiniDecksAndShortenTogetherWhenNarrow() throws {
        let restoreState = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        let decks = (1...4).map { _ in PlayerViewModel() }
        let minis = (101...108).map { PlayerViewModel(miniDeckNumber: $0) }
        PlaylistViewModel.shared.activeDecks = Dictionary(uniqueKeysWithValues: zip(1...4, decks))
        for (number, player) in zip(101...108, minis) { MiniDeckRegistry.shared.register(number, player: player) }
        let controller = EffectsWindowController(engine: FXMappingEngine(master: MasterOutputViewModel(),
                                                                         liveInputsEnabled: false))
        let window = try XCTUnwrap(controller.window)
        defer {
            window.close()
            for number in 101...108 { MiniDeckRegistry.shared.unregister(number) }
            restoreState()
            (decks + minis).forEach { $0.cleanup() }
        }
        let view = try XCTUnwrap(window.contentView as? EffectsWindowView)
        func tabs() -> [FXTabButton] {
            func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
            view.layoutSubtreeIfNeeded()
            return descendants(view).compactMap { $0 as? FXTabButton }
        }
        XCTAssertEqual(tabs().map(\.scope.title),
                       (1...4).map { "Deck \($0)" } + (1...8).map { "Mini \($0)" } + ["Master"])

        window.setContentSize(NSSize(width: 440, height: 580))
        XCTAssertTrue(tabs().allSatisfy(\.isShort))
        XCTAssertEqual(tabs().map(\.attributedTitle.string),
                       (1...4).map { "D\($0)" } + (1...8).map { "M\($0)" } + ["Mst"])
        XCTAssertEqual(tabs().first?.toolTip, "Deck 1")
        // With every tab, an effect on shows as a cyan short title that still fits its tab.
        let engine = controller.model.engine
        engine.set(FXChain([FXInstance(.invert)]), for: .master)
        engine.set(FXChain([FXInstance(.invert)]), for: .deck(108))
        controller.model.select(.deck(108))
        for width in [EffectsWindowController.minimumContentSize.width, 440] {
            window.setContentSize(NSSize(width: width, height: 580))
            for tab in tabs() {
                XCTAssertFalse(tab.attributedTitle.string.contains("●"), "\(tab.scope)")
                XCTAssertLessThanOrEqual(ceil(tab.attributedTitle.size().width), tab.frame.width - 2,
                                         "\(tab.scope) at \(width)")
            }
            let active = tabs().filter { [.master, .deck(108)].contains($0.scope) }
            XCTAssertEqual(active.count, 2)
            for tab in active {
                XCTAssertEqual(tab.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                               .systemCyan)
            }
        }

        window.setContentSize(NSSize(width: 1400, height: 580))
        XCTAssertFalse(tabs().contains(where: \.isShort))
        XCTAssertEqual(tabs().last?.attributedTitle.string.hasPrefix("●"), true, "the dot is back with full titles")
        engine.set(FXChain(), for: .master)
        engine.set(FXChain(), for: .deck(108))

        // Two decks and two mini decks keep their full titles at the default width.
        PlaylistViewModel.shared.activeDecks = [1: decks[0], 2: decks[1]]
        for number in 103...108 { MiniDeckRegistry.shared.unregister(number) }
        window.setContentSize(NSSize(width: 440, height: 580))
        XCTAssertEqual(tabs().map(\.attributedTitle.string), ["Deck 1", "Deck 2", "Mini 1", "Mini 2", "Master"])
    }
}
