import CoreVideo
import IOSurface
import JavaScriptCore
import XCTest

final class WebBrowserDeckTests: XCTestCase {
    // MARK: - URL Resolver

    func testURLResolverNormalization() {
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("https://www.youtube.com/watch?v=123")?.absoluteString,
            "https://www.youtube.com/watch?v=123"
        )
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("youtube.com/live")?.absoluteString,
            "https://youtube.com/live"
        )
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("localhost:3000/stage")?.absoluteString,
            "http://localhost:3000/stage"
        )
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("127.0.0.1:8080")?.absoluteString,
            "http://127.0.0.1:8080"
        )
        XCTAssertNil(WebBrowserURLResolver.resolve("   \n  "))

        let searchURL = WebBrowserURLResolver.resolve("ambient vj visuals")
        XCTAssertEqual(searchURL?.host, "www.google.com")
        XCTAssertEqual(searchURL?.path, "/search")
        let query = URLComponents(url: searchURL!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "q" })?.value
        XCTAssertEqual(query, "ambient vj visuals")
    }

    // MARK: - Zero-Copy IOSurface Extraction & CVPixelBuffer Wrapping

    func testIOSurfaceExtractorWrapsZeroCopyPixelBuffer() throws {
        let surface = try makeTestIOSurface(width: 64, height: 32, bgra: (12, 180, 240, 255))
        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface))
        XCTAssertEqual(CVPixelBufferGetWidth(pb), 64)
        XCTAssertEqual(CVPixelBufferGetHeight(pb), 32)

        // Verify zero-copy: the CVPixelBuffer must reference the exact same IOSurface!
        let wrappedSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue())
        XCTAssertEqual(IOSurfaceGetID(wrappedSurface), IOSurfaceGetID(surface))

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual([base[0], base[1], base[2], base[3]], [12, 180, 240, 255])
    }

    // MARK: - Deck & Master Output Integration

    @MainActor
    func testPlayerViewModelBrowserInputLifecycle() throws {
        let capture = WebBrowserCaptureService.shared
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        let surface = try makeTestIOSurface(width: 32, height: 18, bgra: (0, 255, 0, 255))
        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface))
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        PlaylistViewModel.shared.activeDecks = [1: deck]

        let browserVM = WebBrowserViewModel(captureService: capture)
        let tab1 = browserVM.selectedTab
        tab1.title = "Live YouTube Set"
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb, pageTitle: "Live YouTube Set", tabID: tab1.id)

        XCTAssertEqual(browserVM.availableDeckNumbers, [1])
        XCTAssertTrue(browserVM.routedDeckNumbers.isEmpty)

        browserVM.toggleDeckRouting(1)
        XCTAssertTrue(deck.browserInputActive)
        XCTAssertEqual(deck.browserInputTabID, tab1.id)
        XCTAssertEqual(deck.browserInputTitle, "Live YouTube Set")
        XCTAssertTrue(deck.hasPreviewContent)
        XCTAssertTrue(deck.isLiveExternalInputForDisplayLink)
        XCTAssertTrue(deck.copyMediaFrameSnapshot().pixelBuffer === pb)
        XCTAssertEqual(browserVM.routedDeckNumbers, [1])
        XCTAssertEqual(browserVM.deckNumbers(for: tab1.id), [1])

        // Closing the browser automatically disconnects the deck.
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        XCTAssertFalse(deck.browserInputActive)
        XCTAssertNil(deck.copyMediaFrameSnapshot().pixelBuffer)
        XCTAssertTrue(browserVM.routedDeckNumbers.isEmpty)
    }

    @MainActor
    func testMasterOutputViewModelBrowserSourceSelectionAndCleanup() {
        let capture = WebBrowserCaptureService.shared
        let defaults = UserDefaults.standard
        let savedA = defaults.object(forKey: "masterOutputDeckA")
        let savedB = defaults.object(forKey: "masterOutputDeckB")
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
            for (key, value) in [("masterOutputDeckA", savedA), ("masterOutputDeckB", savedB)] {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }

        PlaylistViewModel.shared.activeDecks = [:]
        capture.setStateForTesting(isAvailable: true, pixelBuffer: nil)

        let output = MasterOutputViewModel()
        output.activate()
        XCTAssertTrue(output.isBrowserSourceAvailable)

        output.setDeckA(MasterOutputViewModel.browserSourceID)
        let activeSnap = output.renderSnapshot()
        XCTAssertTrue(activeSnap.usesBrowserA)
        XCTAssertFalse(activeSnap.usesBrowserB)
        XCTAssertNil(activeSnap.playerA)

        // Closing browser clears Browser selection in Master Output.
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        XCTAssertFalse(output.isBrowserSourceAvailable)
        XCTAssertNil(output.deckA)
        XCTAssertFalse(output.renderSnapshot().usesBrowserA)

        // ...but keeps it pending and persisted, so it returns with the browser window. Termination
        // closes the browser after Master state was saved, which must not reset it to Deck 1.
        XCTAssertEqual(defaults.integer(forKey: "masterOutputDeckA"), MasterOutputViewModel.browserSourceID)
        capture.setStateForTesting(isAvailable: true, pixelBuffer: nil)
        XCTAssertEqual(output.deckA, MasterOutputViewModel.browserSourceID)
        output.savePersistentState()
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        XCTAssertEqual(defaults.integer(forKey: "masterOutputDeckA"), MasterOutputViewModel.browserSourceID)
        output.deactivate()

        let relaunched = MasterOutputViewModel()
        capture.setStateForTesting(isAvailable: true, pixelBuffer: nil)
        XCTAssertEqual(relaunched.deckA, MasterOutputViewModel.browserSourceID)
        relaunched.deactivate()
    }

    @MainActor
    func testNavigationStartAndSessionResetClearStaleMediaAndFrame() throws {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let surface = try makeTestIOSurface(width: 32, height: 18, bgra: (10, 20, 30, 255))
        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface))

        let vm = WebBrowserViewModel(captureService: capture)
        let tabID = vm.selectedTabID
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb, tabID: tabID)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "playbackRate": 1.0,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tabID)
        XCTAssertEqual(vm.detectedMedia?.sourceWidth, 1920)
        XCTAssertNotNil(WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: tabID))

        // Starting navigation clears stale video metadata & live frame immediately.
        vm.handleNavigationStart(for: tabID)
        XCTAssertNil(vm.detectedMedia)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: tabID))

        // Re-populate and verify resetSessionState clears state cleanly on window close.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1280,
            "sourceHeight": 720,
            "isPlaying": true,
            "isMuted": false,
            "playbackRate": 1.5,
            "count": 2,
            "activeIndex": 1,
            "corsBlocked": false,
        ], for: tabID)
        _ = vm.openNewTab(url: URL(string: "https://www.twitch.tv"))
        XCTAssertEqual(vm.tabs.count, 2)
        vm.isEditingAddressBar = true
        vm.resetSessionState()
        XCTAssertEqual(vm.tabs.count, 1)
        XCTAssertNil(vm.detectedMedia)
        XCTAssertFalse(vm.isEditingAddressBar)
        XCTAssertFalse(vm.canGoBack)
        XCTAssertFalse(vm.canGoForward)
        XCTAssertFalse(vm.isLoading)
    }

    @MainActor
    func testPinnedDeckRoutingAcrossMultipleTabs() throws {
        let capture = WebBrowserCaptureService.shared
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        let deck1 = PlayerViewModel()
        let deck2 = PlayerViewModel()
        defer {
            deck1.cleanup()
            deck2.cleanup()
        }
        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2]

        let vm = WebBrowserViewModel(captureService: capture)
        let tab1 = vm.selectedTab
        tab1.title = "Tab One"
        let pb1 = try XCTUnwrap(
            WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(
                try makeTestIOSurface(width: 32, height: 18, bgra: (0, 0, 255, 255))
            )
        )
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb1, pageTitle: "Tab One", tabID: tab1.id)

        // Closing the sole remaining tab returns false so the window can close.
        XCTAssertFalse(vm.closeTab(tab1.id))

        // Pin Tab 1 to Deck 1.
        vm.toggleDeckRouting(1)
        XCTAssertEqual(deck1.browserInputTabID, tab1.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb1)
        XCTAssertEqual(vm.deckNumbers(for: tab1.id), [1])

        // Open and switch to Tab 2 — Deck 1 MUST stay pinned to Tab 1!
        let tab2 = vm.openNewTab(url: URL(string: "https://www.shadertoy.com"))
        tab2.title = "Tab Two"
        let pb2 = try XCTUnwrap(
            WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(
                try makeTestIOSurface(width: 32, height: 18, bgra: (255, 0, 0, 255))
            )
        )
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb2, pageTitle: "Tab Two", tabID: tab2.id)

        XCTAssertEqual(vm.selectedTabID, tab2.id)
        XCTAssertEqual(deck1.browserInputTabID, tab1.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb1)
        XCTAssertTrue(vm.liveCompositingTabIDs.contains(tab1.id))
        XCTAssertTrue(vm.liveCompositingTabIDs.contains(tab2.id))

        // Pin Tab 2 to Deck 2 simultaneously — Deck 1 keeps Tab 1, Deck 2 gets Tab 2!
        vm.toggleDeckRouting(2)
        XCTAssertEqual(deck1.browserInputTabID, tab1.id)
        XCTAssertEqual(deck2.browserInputTabID, tab2.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb1)
        XCTAssertTrue(deck2.copyMediaFrameSnapshot().pixelBuffer === pb2)

        // Manually pressing Deck 1 while on Tab 2 reassigns Deck 1 to Tab 2 (does not disconnect).
        vm.toggleDeckRouting(1)
        XCTAssertTrue(deck1.browserInputActive)
        XCTAssertEqual(deck1.browserInputTabID, tab2.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb2)
        XCTAssertEqual(vm.deckNumbers(for: tab1.id), [])
        XCTAssertEqual(vm.deckNumbers(for: tab2.id), [1, 2])

        // Pressing Deck 1 again from Tab 2 (which owns Deck 1) disconnects Deck 1.
        vm.toggleDeckRouting(1)
        XCTAssertFalse(deck1.browserInputActive)
        XCTAssertTrue(deck2.browserInputActive)
        XCTAssertEqual(deck2.browserInputTabID, tab2.id)

        // Closing Tab 2 disconnects Deck 2 cleanly while Tab 1 remains open.
        XCTAssertTrue(vm.closeTab(tab2.id))
        XCTAssertFalse(deck2.browserInputActive)
        XCTAssertEqual(vm.selectedTabID, tab1.id)
    }

    @MainActor
    func testConnectBrowserInputRespectsMediaLoadLock() {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }

        deck.playbackState = .playing
        deck.toggleMediaLoadLock()
        XCTAssertTrue(deck.isMediaChangeBlocked)

        XCTAssertFalse(deck.connectBrowserInput())
        XCTAssertFalse(deck.browserInputActive)

        deck.toggleMediaLoadLock()
        XCTAssertTrue(deck.connectBrowserInput())
        XCTAssertTrue(deck.browserInputActive)
    }

    @MainActor
    func testPlaybackControlsTelemetryCueRateAndVolume() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": false,
            "isMuted": false,
            "volume": 0.75,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 42.5,
            "duration": 180.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        XCTAssertEqual(tab.detectedMedia?.currentTime, 42.5)
        XCTAssertEqual(tab.detectedMedia?.duration, 180.0)
        XCTAssertEqual(tab.detectedMedia?.isSeekable, true)
        XCTAssertEqual(tab.volume, 0.75, accuracy: 0.001)

        // CUE press while paused captures currentTime as cue point and enters held preview.
        tab.cuePress()
        XCTAssertTrue(tab.isCueHeld)
        XCTAssertEqual(tab.cuePointSeconds, 42.5, accuracy: 0.001)
        tab.cueRelease()
        XCTAssertFalse(tab.isCueHeld)

        // Playback rate clamps within [0.25, 2.0] and resets cleanly to 1.0.
        tab.setPlaybackRate(5.0)
        XCTAssertEqual(tab.playbackRate, WebBrowserTab.maxPlaybackRate)
        tab.setPlaybackRate(0.05)
        XCTAssertEqual(tab.playbackRate, WebBrowserTab.minPlaybackRate)
        tab.resetPlaybackRate()
        XCTAssertEqual(tab.playbackRate, 1.0)

        // Dragging volume up from muted automatically clears mute.
        tab.setMuted(true)
        XCTAssertTrue(tab.isPageMuted)
        tab.setVolume(0.6)
        XCTAssertFalse(tab.isPageMuted)
        XCTAssertEqual(tab.volume, 0.6, accuracy: 0.001)

        // Loop defaults to ON and toggles cleanly.
        XCTAssertTrue(tab.isLooping)
        tab.toggleLoop()
        XCTAssertFalse(tab.isLooping)
        tab.toggleLoop()
        XCTAssertTrue(tab.isLooping)

        // Live stream telemetry marks isSeekable == false.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1280,
            "sourceHeight": 720,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.6,
            "isLooping": false,
            "playbackRate": 1.0,
            "currentTime": 10.0,
            "duration": 0.0,
            "isLive": true,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertEqual(tab.detectedMedia?.isLiveStream, true)
        XCTAssertEqual(tab.detectedMedia?.isSeekable, false)
    }

    @MainActor
    func testPlayDuringCueHoldResumesAfterCueStopButCommitsPreview() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        let page = RecordingPageController()
        tab.pageController = page
        func telemetry(playing: Bool, time: Double) -> [String: Any] {
            [
                "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
                "isPlaying": playing, "isMuted": false, "volume": 1.0, "isLooping": true,
                "playbackRate": 1.0, "currentTime": time, "duration": 180.0, "isLive": false,
                "count": 1, "activeIndex": 0, "corsBlocked": false,
            ]
        }
        let toggle = "__vjdeckTogglePlayPause"

        // CUE while playing stops at the cue point; Play while CUE is still held resumes playback.
        vm.handleTrackerMessage(telemetry(playing: true, time: 30), for: tab.id)
        tab.cuePress()
        XCTAssertTrue(tab.isCueHeld)
        page.scripts.removeAll()
        tab.togglePlayPause()
        XCTAssertTrue(page.scripts.contains { $0.contains(toggle) })
        XCTAssertFalse(tab.isCueHeld)
        tab.cueRelease()

        // CUE held as a preview while paused at the cue: Play commits the (already running) playback,
        // so neither Play nor the later CUE release touches the video.
        vm.handleTrackerMessage(telemetry(playing: false, time: 0), for: tab.id)
        tab.cuePress()
        XCTAssertTrue(tab.isCueHeld)
        page.scripts.removeAll()
        tab.togglePlayPause()
        tab.cueRelease()
        XCTAssertFalse(tab.isCueHeld)
        XCTAssertFalse(page.scripts.contains { $0.contains(toggle) || $0.contains("__vjdeckCueStop") })
    }

    @MainActor
    func testSPAAddressChangeResetsCuePointOnlyForNewDocument() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        vm.handleAddressChange("https://www.youtube.com/watch?v=AAA", for: tab.id)
        tab.cuePointSeconds = 42

        // In-page anchor jumps keep the CUE point.
        vm.handleAddressChange("https://www.youtube.com/watch?v=AAA#comments", for: tab.id)
        XCTAssertEqual(tab.cuePointSeconds, 42, accuracy: 0.001)

        // SPA navigation to a different video (no main-frame load start) clears it.
        vm.handleAddressChange("https://www.youtube.com/watch?v=BBB", for: tab.id)
        XCTAssertEqual(tab.cuePointSeconds, 0, accuracy: 0.001)
        XCTAssertFalse(tab.isCueHeld)
        XCTAssertEqual(tab.currentURL?.absoluteString, "https://www.youtube.com/watch?v=BBB")
        XCTAssertEqual(tab.urlText, "https://www.youtube.com/watch?v=BBB")
    }

    @MainActor
    func testMomentarySpeedNudgePreservesBaseRateAndResetsOnTabSwitch() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab1 = vm.selectedTab

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": false,
            "playbackRate": 1.1,
            "currentTime": 30.0,
            "duration": 200.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab1.id)

        XCTAssertEqual(tab1.playbackRate, 1.1, accuracy: 0.001)
        XCTAssertEqual(tab1.effectivePlaybackRate, 1.1, accuracy: 0.001)

        // Right-click CUE placement on timeline clamps to [0, duration].
        tab1.setCuePoint(atNormalized: 0.25)
        XCTAssertEqual(tab1.cuePointSeconds, 50.0, accuracy: 0.001)
        tab1.setCuePoint(atNormalized: 1.5)
        XCTAssertEqual(tab1.cuePointSeconds, 200.0, accuracy: 0.001)

        // Holding Slow nudge overrides effective rate without mutating sustained base rate.
        tab1.beginSpeedNudge(0.8)
        XCTAssertTrue(tab1.isSpeedNudging)
        XCTAssertEqual(tab1.activeNudgeRate ?? -1, 0.8, accuracy: 0.001)
        XCTAssertEqual(tab1.effectivePlaybackRate, 0.8, accuracy: 0.001)
        XCTAssertEqual(tab1.playbackRate, 1.1, accuracy: 0.001)

        // Incoming video telemetry echoing 0.8x during hold MUST NOT overwrite base playbackRate.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": false,
            "playbackRate": 0.8,
            "currentTime": 31.0,
            "duration": 200.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab1.id)
        XCTAssertEqual(tab1.playbackRate, 1.1, accuracy: 0.001)
        XCTAssertEqual(tab1.effectivePlaybackRate, 0.8, accuracy: 0.001)

        // Releasing restores sustained base rate immediately.
        tab1.endSpeedNudge()
        XCTAssertFalse(tab1.isSpeedNudging)
        XCTAssertNil(tab1.activeNudgeRate)
        XCTAssertEqual(tab1.effectivePlaybackRate, 1.1, accuracy: 0.001)

        // Switching tabs while holding Fast nudge automatically releases it on the outgoing tab.
        tab1.beginSpeedNudge(1.2)
        XCTAssertTrue(tab1.isSpeedNudging)
        let tab2 = vm.openNewTab(url: URL(string: "https://www.vimeo.com"))
        XCTAssertEqual(vm.selectedTabID, tab2.id)
        XCTAssertFalse(tab1.isSpeedNudging)
        XCTAssertNil(tab1.activeNudgeRate)

        // Navigation start also clears any active nudge cleanly.
        tab2.beginSpeedNudge(0.8)
        XCTAssertTrue(tab2.isSpeedNudging)
        vm.handleNavigationStart(for: tab2.id)
        XCTAssertFalse(tab2.isSpeedNudging)
    }

    @MainActor
    func testVolumeZeroUnmuteLoopPersistenceAndOptimisticSeek() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 20.0,
            "duration": 120.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        // Dragging volume to 0 then clicking unmute restores lastNonZeroVolume (0.7).
        tab.setVolume(0.0)
        XCTAssertEqual(tab.volume, 0.0, accuracy: 0.001)
        tab.toggleMute()
        XCTAssertFalse(tab.isPageMuted)
        XCTAssertEqual(tab.volume, 0.7, accuracy: 0.001)

        // Turning Loop OFF is preserved even if a newly loaded page reports default isLooping: true.
        tab.setLoop(false)
        XCTAssertFalse(tab.isLooping)
        vm.handleNavigationStart(for: tab.id)
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 5.0,
            "duration": 100.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertFalse(tab.isLooping)

        // Optimistic seek updates currentTime immediately and resists stale pre-seek telemetry.
        tab.seek(to: 60.0)
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 60.0, accuracy: 0.001)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": false,
            "playbackRate": 1.0,
            "currentTime": 5.2, // stale pre-seek packet
            "duration": 100.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 60.0, accuracy: 0.001)

        // Once post-seek telemetry catches up near 60s, live tracking resumes immediately.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": false,
            "playbackRate": 1.0,
            "currentTime": 60.4,
            "duration": 100.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 60.4, accuracy: 0.001)
    }

    @MainActor
    func testCenteredPiecewiseRateFaderMapping() {
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.0), 0.25, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.5), 1.00, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 1.0), 2.00, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.25), 0.625, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.75), 1.50, accuracy: 0.0001)

        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 0.25), 0.0, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 1.00), 0.5, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 2.00), 1.0, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 0.625), 0.25, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 1.50), 0.75, accuracy: 0.0001)
    }

    @MainActor
    func testAdPlayingTelemetryPreservesLoopPreference() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        XCTAssertTrue(tab.isLooping)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 4.0,
            "duration": 15.0,
            "isLive": false,
            "isAdPlaying": true,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        XCTAssertTrue(tab.isLooping)
        XCTAssertEqual(tab.detectedMedia?.isAdPlaying, true)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 1.0,
            "duration": 240.0,
            "isLive": false,
            "isAdPlaying": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        XCTAssertTrue(tab.isLooping)
        XCTAssertEqual(tab.detectedMedia?.isAdPlaying, false)
    }

    // MARK: - Video Tracker Candidate Selection (PiP & Muted Banners)

    func testTrackerKeepsInPagePiPActiveOverLargerMutedHomepageBanner() throws {
        let harness = try TrackerScriptHarness()

        // Watch page: ED1 / live stream playing unmuted at full size.
        harness.eval("""
            const mainVideo = __makeVideo('main', { rectW: 1280, rectH: 720, muted: false, paused: false });
            __setVideos([mainVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")

        // SPA navigation to main page: existing video shrinks to in-page PiP while a larger
        // muted autoplay hero banner mounts at the top of the page (AnimeThemes / Chzzk).
        harness.eval("""
            mainVideo.__rect = { width: 320, height: 180 };
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner, mainVideo]);
            window.__vjdeckForceReport();
            window.__vjdeckSeek(42);
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.lastPayload?["count"] as? Int, 2)
        XCTAssertEqual(harness.lastPayload?["activeIndex"] as? Int, 0)
        XCTAssertEqual(harness.evalDouble("mainVideo.currentTime"), 42, accuracy: 0.001)
        XCTAssertEqual(harness.evalDouble("heroBanner.currentTime"), 12, accuracy: 0.001)

        // Pausing the active PiP video via Deck toggle must not hand output over to the muted banner.
        harness.eval("""
            window.__vjdeckTogglePlayPause();
            window.__vjdeckForceReport();
            window.__vjdeckSeek(55);
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.lastPayload?["isPlaying"] as? Bool, false)
        XCTAssertEqual(harness.evalDouble("mainVideo.currentTime"), 55, accuracy: 0.001)

        // Natural end (with Loop off) releases output instead of locking onto the ended video.
        harness.eval("""
            mainVideo.ended = true;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "banner")
        XCTAssertEqual(harness.lastPayload?["isPlaying"] as? Bool, true)

        // Starting another unmuted video takes over from the muted banner.
        harness.eval("""
            const nextPlayer = __makeVideo('next', { rectW: 640, rectH: 360, muted: false, paused: false });
            __setVideos([heroBanner, nextPlayer]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "next")

        // Manual source cycling still allows explicitly pinning the muted banner.
        harness.eval("window.__vjdeckSelectNextSource();")
        XCTAssertEqual(harness.lastBlittedID, "banner")
        XCTAssertEqual(harness.lastPayload?["activeIndex"] as? Int, 1)
    }

    func testTrackerPreservesTabMutedPiPAndAudioTelemetry() throws {
        let harness = try TrackerScriptHarness()

        // Tab mute relies on CEF's browser-level mute without mutating DOM `.muted`.
        harness.eval("""
            const mainVideo = __makeVideo('main', { rectW: 1280, rectH: 720, muted: false, paused: false });
            __setVideos([mainVideo]);
            window.__vjdeckForceReport();
            window.__vjdeckSetMuted(true);

            mainVideo.__rect = { width: 320, height: 180 };
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner, mainVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.lastPayload?["isMuted"] as? Bool, true)
        XCTAssertEqual(harness.lastPayload?["audible"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["audibleIfUnmuted"] as? Bool, true)
        XCTAssertEqual(harness.evalBool("mainVideo.muted"), false)
        XCTAssertEqual(harness.evalBool("heroBanner.muted"), true)

        // If the page reuses an element as muted while tab-muted, lifting tab mute leaves it muted
        // and audio telemetry must not report `audibleIfUnmuted: true` for page-muted banners.
        harness.eval("""
            mainVideo.muted = true;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["audible"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["audibleIfUnmuted"] as? Bool, false)

        harness.eval("window.__vjdeckSetMuted(false);")
        XCTAssertEqual(harness.evalBool("mainVideo.muted"), true)
        XCTAssertEqual(harness.evalBool("heroBanner.muted"), true)
    }

    func testTrackerPreservesSiteMutedAndZeroVolumeMiniplayerAcrossDeckPause() throws {
        let harness = try TrackerScriptHarness()

        // Site-muted miniplayer stays targeted across Deck Pause, Seek, and Play.
        harness.eval("""
            const mainVideo = __makeVideo('main', { rectW: 1280, rectH: 720, muted: true, paused: false });
            __setVideos([mainVideo]);
            window.__vjdeckForceReport();

            mainVideo.__rect = { width: 320, height: 180 };
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner, mainVideo]);
            window.__vjdeckForceReport();

            window.__vjdeckTogglePlayPause();
            window.__vjdeckForceReport();
            window.__vjdeckSeek(33);
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.evalBool("mainVideo.paused"), true)
        XCTAssertEqual(harness.evalDouble("mainVideo.currentTime"), 33, accuracy: 0.001)
        XCTAssertEqual(harness.evalDouble("heroBanner.currentTime"), 12, accuracy: 0.001)

        // Pressing Play resumes the original miniplayer, not the banner.
        harness.eval("""
            window.__vjdeckTogglePlayPause();
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.evalBool("mainVideo.paused"), false)

        // At Deck volume 0, pausing and then raising volume unmutes/targets mainVideo, never heroBanner.
        harness.eval("""
            window.__vjdeckSetVolume(0);
            window.__vjdeckTogglePlayPause();
            window.__vjdeckForceReport();
            window.__vjdeckSetVolume(0.7);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.evalBool("mainVideo.muted"), false)
        XCTAssertEqual(harness.evalBool("heroBanner.muted"), true)
    }

    func testTrackerAllowsNewForegroundAudiblePlayerToTakeOver() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const cornerVideo = __makeVideo('corner', { rectW: 320, rectH: 180, muted: false, paused: false });
            __setVideos([cornerVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "corner")

        // Starting a new full-size audible player while an unpinned corner player is still playing
        // switches output and Deck controls to the new foreground player.
        harness.eval("""
            const foreground = __makeVideo('foreground', { rectW: 1280, rectH: 720, muted: false, paused: false });
            __setVideos([cornerVideo, foreground]);
            window.__vjdeckForceReport();
            window.__vjdeckSeek(48);
        """)
        XCTAssertEqual(harness.lastBlittedID, "foreground")
        XCTAssertEqual(harness.evalDouble("foreground.currentTime"), 48, accuracy: 0.001)
        XCTAssertEqual(harness.evalDouble("cornerVideo.currentTime"), 12, accuracy: 0.001)
    }

    func testTrackerPrefersVisibleVideoOverHiddenAudibleVideo() throws {
        let harness = try TrackerScriptHarness()

        // Zero-area or `visibility: hidden` unmuted videos must not beat a visible video.
        harness.eval("""
            const zeroArea = __makeVideo('zero', { rectW: 0, rectH: 0, muted: false, paused: false });
            const hiddenVis = __makeVideo('hidden', { rectW: 640, rectH: 360, muted: false, paused: false, visibility: 'hidden' });
            const visibleMuted = __makeVideo('visible', { rectW: 1280, rectH: 720, muted: true, paused: false });
            __setVideos([zeroArea, hiddenVis, visibleMuted]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "visible")

        // Fallback still works when a hidden video is the only source on the page.
        harness.eval("""
            __setVideos([hiddenVis]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "hidden")
    }

    func testTrackerHandsOverPausedContentToSeparateMutedAd() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const content = __makeVideo('content', { rectW: 1280, rectH: 720, muted: false, paused: false });
            __setVideos([content]);
            window.__vjdeckForceReport();

            content.paused = true;
            const adVideo = __makeVideo('ad', { rectW: 1280, rectH: 720, muted: true, paused: false, adContainer: true });
            __setVideos([content, adVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "ad")
        XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, true)

        // When the ad finishes and content resumes, output switches back to content.
        harness.eval("""
            adVideo.paused = true;
            content.paused = false;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "content")
        XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, false)
    }

    func testTrackerPreservesPausedMiniplayerAcrossCORSReload() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const mainVideo = __makeVideo('main', {
              rectW: 320, rectH: 180, muted: false, paused: true, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/test.webm'
            });
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([mainVideo]);
            window.__vjdeckForceReport();
            __setVideos([heroBanner, mainVideo]);
            window.__vjdeckForceReport();

            // Simulate CORS upgrade reload while paused: `load()` drops readyState to 0, then
            // `loadedmetadata` fires at readyState 1 before a decodable frame exists.
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/test.webm');
            mainVideo.readyState = 1;
            mainVideo.networkState = HTMLMediaElement.NETWORK_LOADING;
            mainVideo.__dispatch('loadedmetadata');
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")

        // Once the first frame decodes, Deck seek still targets the reloaded miniplayer.
        harness.eval("""
            mainVideo.readyState = 4;
            mainVideo.__dispatch('loadeddata');
            window.__vjdeckForceReport();
            window.__vjdeckSeek(61);
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.evalDouble("mainVideo.currentTime"), 61, accuracy: 0.001)
        XCTAssertEqual(harness.evalDouble("heroBanner.currentTime"), 12, accuracy: 0.001)
    }

    func testTrackerCORSReloadPreservesPendingAutoplayAndRespectsExplicitPause() throws {
        let harness = try TrackerScriptHarness()

        // Cold load: `<video autoplay>` hits readyState 2 (loadeddata) before autoplay starts at
        // HAVE_ENOUGH_DATA, so `paused` is still true at t=0 with `played.length === 0`.
        harness.eval("""
            const v = __makeVideo('dandadan', {
              rectW: 1280, rectH: 720, muted: false, paused: true, autoplay: true,
              currentTime: 0, playedLength: 0, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/Dandadan-OP1.webm'
            });
            __setVideos([v]);
            window.__vjdeckForceReport();
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/Dandadan-OP1.webm');
            v.readyState = 1;
            v.__dispatch('loadedmetadata');
        """)
        XCTAssertEqual(harness.evalBool("v.paused"), false)

        // If the user explicitly paused an autoplay video at t=0 before CORS reload, keep it paused.
        harness.eval("""
            const pausedAtStart = __makeVideo('pausedAutoplay', {
              rectW: 1280, rectH: 720, muted: false, paused: true, autoplay: true,
              currentTime: 0, playedLength: 0, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/Paused-OP1.webm'
            });
            __setVideos([pausedAtStart]);
            pausedAtStart.__dispatch('pause');
            window.__vjdeckForceReport();
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/Paused-OP1.webm');
            pausedAtStart.readyState = 1;
            pausedAtStart.__dispatch('loadedmetadata');
        """)
        XCTAssertEqual(harness.evalBool("pausedAtStart.paused"), true)
    }

    func testTrackerRetargetedCORSUpgradeResumesAutoplayOnSPANavigation() throws {
        let harness = try TrackerScriptHarness()

        // SPA navigation reuses an already CORS-upgraded `<video autoplay>` for a new media URL.
        harness.eval("""
            const v = __makeVideo('player', {
              rectW: 1280, rectH: 720, muted: false, paused: false, autoplay: true,
              currentTime: 0, playedLength: 0, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/CyberpunkEdgerunners2-ED1.webm'
            });
            __setVideos([v]);
            window.__vjdeckForceReport();
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/CyberpunkEdgerunners2-ED1.webm');
            v.readyState = 4;
            v.__dispatch('loadedmetadata');

            v.currentSrc = 'https://v.animethemes.moe/Dandadan-OP1.webm';
            v.__dispatch('loadstart');
        """)
        XCTAssertEqual(harness.evalBool("v.crossOrigin === null"), true)
        XCTAssertEqual(harness.evalBool("v.paused"), false)
    }

    func testTrackerSwitchesFromMutedBannerToRecreatedSmallerAudiblePiP() throws {
        let harness = try TrackerScriptHarness()

        // Even if a site remounts a brand-new <video> for PiP and the homepage muted banner
        // finishes buffering first, the smaller audible PiP video takes over as soon as ready.
        harness.eval("""
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "banner")

        harness.eval("""
            const pipVideo = __makeVideo('pip', { rectW: 320, rectH: 180, muted: false, paused: false });
            __setVideos([heroBanner, pipVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "pip")
    }

    func testTrackerSwitchesFromMutedBannerToRecreatedPiPWhileTabMuted() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            window.__vjdeckSetMuted(true);
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "banner")

        harness.eval("""
            const pipVideo = __makeVideo('pip', { rectW: 320, rectH: 180, muted: false, paused: false });
            __setVideos([heroBanner, pipVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "pip")
        XCTAssertEqual(harness.lastPayload?["isMuted"] as? Bool, true)
        XCTAssertEqual(harness.evalBool("pipVideo.muted"), false)

        harness.eval("window.__vjdeckForceReport();")
        XCTAssertEqual(harness.lastBlittedID, "pip")
    }

    func testTrackerPrioritizesNativePictureInPictureIncludingShadowRoot() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const bigVideo = __makeVideo('big', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const shadowRoot = { pictureInPictureElement: null };
            const pipVideo = __makeVideo('pip', { rectW: 320, rectH: 180, muted: false, paused: false, rootNode: shadowRoot });
            __setVideos([bigVideo, pipVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "big")

        harness.eval("""
            shadowRoot.pictureInPictureElement = pipVideo;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "pip")
    }

    func testTrackerCapturesSourceSnapshotsAndSelectsByStableID() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const mainVideo = __makeVideo('main', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const taintedVideo = __makeVideo('tainted', { rectW: 640, rectH: 360, muted: true, paused: false });
            taintedVideo.__tainted = true;
            const secondVideo = __makeVideo('second', { rectW: 640, rectH: 360, muted: true, paused: true });
            __setVideos([mainVideo, taintedVideo, secondVideo]);
            window.__vjdeckForceReport();
            window.__vjdeckStartPreviewAtlas();
        """)

        let snapshot = try XCTUnwrap(harness.lastSnapshotPayload)
        XCTAssertEqual(snapshot["type"] as? String, "sourceSnapshots")
        XCTAssertEqual(snapshot["mode"] as? String, "video")
        XCTAssertEqual((snapshot["count"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((snapshot["atlasCols"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((snapshot["atlasRows"] as? NSNumber)?.intValue, 1)

        let items = try XCTUnwrap(snapshot["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0]["isActive"] as? Bool, true)
        XCTAssertEqual(items[0]["hasFrame"] as? Bool, true)
        XCTAssertEqual(items[0]["corsBlocked"] as? Bool, false)

        // Tainted video reports corsBlocked without breaking WebGL2 blits for the next candidate.
        XCTAssertEqual(items[1]["corsBlocked"] as? Bool, true)
        XCTAssertEqual(items[1]["hasFrame"] as? Bool, false)

        XCTAssertEqual(items[2]["corsBlocked"] as? Bool, false)
        XCTAssertEqual(items[2]["hasFrame"] as? Bool, true)

        let secondID = try XCTUnwrap((items[2]["id"] as? NSNumber)?.intValue)
        harness.eval("""
            window.__vjdeckSelectSource(\(secondID));
            window.__vjdeckCaptureSourceSnapshots();
        """)
        XCTAssertEqual(harness.lastBlittedID, "second")

        let updatedItems = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        let selected = try XCTUnwrap(updatedItems.first { ($0["id"] as? NSNumber)?.intValue == secondID })
        XCTAssertEqual(selected["isActive"] as? Bool, true)
        XCTAssertEqual((harness.lastPayload?["activeIndex"] as? NSNumber)?.intValue, 2)

        // Stopping preview closes the popup and ignores late one-shot snapshot requests.
        harness.eval("window.__vjdeckStopPreviewAtlas();")
        XCTAssertEqual(harness.evalBool("__lastAtlasWindow.closed"), true)
    }

    func testTrackerStaleSelectionDoesNotSwitchToAnotherSource() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const a = __makeVideo('a', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const b = __makeVideo('b', { rectW: 640, rectH: 360, muted: true, paused: false });
            const c = __makeVideo('c', { rectW: 640, rectH: 360, muted: true, paused: true });
            __setVideos([a, b, c]);
            window.__vjdeckForceReport();
            window.__vjdeckStartPreviewAtlas();
        """)
        XCTAssertEqual(harness.lastBlittedID, "a")

        let items = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        let bID = try XCTUnwrap((items[1]["id"] as? NSNumber)?.intValue)

        // B disappears before the user clicks B's stale card; C moves into index 1.
        harness.eval("""
            __setVideos([a, c]);
            window.__vjdeckSelectSource(\(bID));
        """)
        // Live Deck must stay on A (never jump to C), and picker snapshot refreshes to 2 sources.
        XCTAssertEqual(harness.lastBlittedID, "a")
        XCTAssertEqual((harness.lastSnapshotPayload?["count"] as? NSNumber)?.intValue, 2)
    }

    func testTrackerSkipsFailedWebGLUploadAndKeeps17thActiveSourceVisible() throws {
        let harness = try TrackerScriptHarness()

        // Non-throwing WebGL upload error must not draw previous tile's pixels or mark hasFrame.
        harness.eval("""
            const ok = __makeVideo('ok', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const glErr = __makeVideo('glErr', { rectW: 640, rectH: 360, muted: true, paused: false });
            glErr.__glError = 1281; // GL_INVALID_VALUE
            __setVideos([ok, glErr]);
            window.__vjdeckForceReport();
            window.__vjdeckStartPreviewAtlas();
        """)
        let glItems = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        XCTAssertEqual(glItems[0]["hasFrame"] as? Bool, true)
        XCTAssertEqual(glItems[1]["hasFrame"] as? Bool, false)
        XCTAssertEqual(glItems[1]["corsBlocked"] as? Bool, false)
        XCTAssertEqual(harness.evalDouble("__atlasDrawCount"), 1, accuracy: 0.001)

        // With 17 candidates and #17 active, the 16-card preview atlas still includes #17.
        harness.eval("""
            window.__vjdeckStopPreviewAtlas();
            const many = [];
            for (let i = 0; i < 17; i++) {
              many.push(__makeVideo('v' + i, { rectW: 640, rectH: 360, muted: true, paused: i !== 16 }));
            }
            // All playing so rank order is deterministic, then pin the 17th element via cycling/selection.
            for (let i = 0; i < 17; i++) many[i].paused = false;
            __setVideos(many);
            window.__vjdeckForceReport();
            for (let i = 0; i < 16; i++) window.__vjdeckSelectNextSource();
            window.__vjdeckStartPreviewAtlas();
        """)
        XCTAssertEqual(harness.lastBlittedID, "v16")
        let manyItems = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        XCTAssertEqual(manyItems.count, 16)
        let activeInAtlas = manyItems.first { ($0["isActive"] as? Bool) == true }
        XCTAssertNotNil(activeInAtlas)
        XCTAssertEqual((activeInAtlas?["index"] as? NSNumber)?.intValue, 16)
    }

    @MainActor
    func testViewModelValidatesSourceSnapshotsAndGatesPreviewAtlasLifecycle() throws {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        let recorder = RecordingPageController()
        vm.attachPageController(recorder, for: tab.id)

        // Snapshots and paints are ignored before preview starts.
        capture.activate()
        let surface = try makeTestIOSurface(width: 528, height: 148, bgra: (40, 80, 120, 255))
        capture.deliverPreviewAtlasIOSurface(surface, for: tab.id)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))

        tab.startDetectedSourcePreview(captureService: capture)
        tab.requestDetectedSourceSnapshots()
        tab.selectDetectedSource(id: 42)
        XCTAssertEqual(recorder.previewAtlasAllowedHistory, [true])
        XCTAssertTrue(recorder.scripts.contains { $0.contains("__vjdeckStartPreviewAtlas") })
        XCTAssertTrue(recorder.scripts.contains { $0.contains("__vjdeckCaptureSourceSnapshots") })
        XCTAssertTrue(recorder.scripts.contains { $0.contains("__vjdeckSelectSource(42)") })

        // Reject hostile/overflowing atlas dimensions, duplicate IDs, and out-of-range tiles.
        vm.handleTrackerMessage([
            "type": "sourceSnapshots",
            "mode": "video",
            "atlasCols": Int.max,
            "atlasRows": Int.max,
            "items": [],
        ], for: tab.id)
        XCTAssertTrue(tab.detectedSources.isEmpty)
        XCTAssertNil(recorder.lastPreviewAtlasSize)

        vm.handleTrackerMessage([
            "type": "sourceSnapshots",
            "mode": "video",
            "atlasCols": 2,
            "atlasRows": 1,
            "items": [
                ["id": 10, "index": 0, "tileIndex": 0, "width": 1920, "height": 1080],
                ["id": 10, "index": 1, "tileIndex": 1, "width": 1280, "height": 720],
            ],
        ], for: tab.id)
        XCTAssertTrue(tab.detectedSources.isEmpty)

        // Direct UV calculation never traps even if constructed with out-of-range geometry.
        let extremeItem = WebBrowserDetectedSourceItem(
            id: 1, index: 0, tileIndex: 999, atlasCols: Int.max, atlasRows: Int.max,
            sourceMode: .video, width: 100, height: 100, isActive: false, isPlaying: false,
            isMuted: false, isAudible: false, isPiP: false, currentTime: 0, duration: 0,
            isLiveStream: true, isCORSBlocked: false, hasFrame: false
        )
        XCTAssertEqual(extremeItem.atlasUVRect.width, 0.25, accuracy: 0.0001)
        XCTAssertEqual(extremeItem.atlasUVRect.height, 0.25, accuracy: 0.0001)

        // Valid snapshot derives pixel size natively (ignoring hostile atlasWidth/atlasHeight).
        vm.handleTrackerMessage([
            "type": "sourceSnapshots",
            "mode": "video",
            "count": 2,
            "activeIndex": 0,
            "atlasCols": 2,
            "atlasRows": 1,
            "atlasWidth": 999999,
            "atlasHeight": 999999,
            "items": [
                [
                    "id": 10,
                    "index": 0,
                    "tileIndex": 0,
                    "mode": "video",
                    "width": 1920,
                    "height": 1080,
                    "isActive": true,
                    "isPlaying": true,
                    "isMuted": false,
                    "isAudible": true,
                    "isPiP": false,
                    "currentTime": 12.0,
                    "duration": 90.0,
                    "isLive": false,
                    "corsBlocked": false,
                    "hasFrame": true,
                ],
                [
                    "id": 20,
                    "index": 1,
                    "tileIndex": 1,
                    "mode": "video",
                    "width": 1280,
                    "height": 720,
                    "isActive": false,
                    "isPlaying": true,
                    "isMuted": true,
                    "isAudible": false,
                    "isPiP": false,
                    "currentTime": 0.0,
                    "duration": 0.0,
                    "isLive": true,
                    "corsBlocked": false,
                    "hasFrame": true,
                ],
            ],
        ], for: tab.id)

        XCTAssertEqual(recorder.lastPreviewAtlasSize?.width, 528)
        XCTAssertEqual(recorder.lastPreviewAtlasSize?.height, 148)
        XCTAssertEqual(tab.detectedSources.count, 2)
        XCTAssertEqual(tab.detectedSources[0].atlasUVRect, CGRect(x: 0.0, y: 0.0, width: 0.5, height: 1.0))
        XCTAssertEqual(tab.detectedSources[1].atlasUVRect, CGRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0))

        // Preview atlas IOSurface is copied into an owned CVPixelBuffer independent of the source surface.
        capture.deliverPreviewAtlasIOSurface(surface, for: tab.id)
        let copied = try XCTUnwrap(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))
        let copiedSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(copied)?.takeUnretainedValue())
        XCTAssertNotEqual(IOSurfaceGetID(copiedSurface), IOSurfaceGetID(surface))

        // Mutating the source surface after delivery must not alter the owned preview atlas copy.
        IOSurfaceLock(surface, [], nil)
        let srcBase = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        srcBase[0] = 250; srcBase[1] = 250; srcBase[2] = 250; srcBase[3] = 255
        IOSurfaceUnlock(surface, [], nil)

        CVPixelBufferLockBaseAddress(copied, .readOnly)
        let dstBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(copied)).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual([dstBase[0], dstBase[1], dstBase[2], dstBase[3]], [40, 80, 120, 255])
        CVPixelBufferUnlockBaseAddress(copied, .readOnly)

        // Stopping preview closes the atlas, clears metadata & buffer, and rejects late paints.
        tab.stopDetectedSourcePreview(captureService: capture)
        XCTAssertEqual(recorder.previewAtlasAllowedHistory, [true, false])
        XCTAssertTrue(tab.detectedSources.isEmpty)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))

        capture.deliverPreviewAtlasIOSurface(surface, for: tab.id)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))
    }

    // MARK: - Helpers

    private func makeTestIOSurface(
        width: Int,
        height: Int,
        bgra: (UInt8, UInt8, UInt8, UInt8)
    ) throws -> IOSurfaceRef {
        let bytesPerRow = width * 4
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .bytesPerRow: bytesPerRow,
            .allocSize: bytesPerRow * height,
            .pixelFormat: Int(kCVPixelFormatType_32BGRA),
        ]
        let surface = try XCTUnwrap(IOSurfaceCreate(props as CFDictionary))
        IOSurfaceLock(surface, [], nil)
        defer { IOSurfaceUnlock(surface, [], nil) }
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        let bpr = IOSurfaceGetBytesPerRow(surface)
        for y in 0..<height {
            let row = base.advanced(by: y * bpr)
            for x in 0..<width {
                row[x * 4 + 0] = bgra.0
                row[x * 4 + 1] = bgra.1
                row[x * 4 + 2] = bgra.2
                row[x * 4 + 3] = bgra.3
            }
        }
        return surface
    }
}

private final class RecordingPageController: WebBrowserPageController {
    var scripts: [String] = []
    var lastPreviewAtlasSize: (width: Int, height: Int)?
    var previewAtlasAllowedHistory: [Bool] = []

    func loadURLString(_ urlString: String) {}
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    func evaluateJavaScript(_ script: String) { scripts.append(script) }
    func setAudioMuted(_ muted: Bool) {}
    func updateMirrorSize(width: Int, height: Int) {}
    func updatePreviewAtlasSize(width: Int, height: Int) { lastPreviewAtlasSize = (width, height) }
    func setPreviewAtlasAllowed(_ allowed: Bool) { previewAtlasAllowedHistory.append(allowed) }
    func close() {}
}

/// Runs the production `WebBrowserVideoTrackerScript.source` inside `JavaScriptCore` against a
/// minimal DOM/WebGL mock so candidate selection and mute behavior can be verified directly.
private final class TrackerScriptHarness {
    let context: JSContext
    private(set) var lastBlittedID: String?
    private(set) var lastPayload: [String: Any]?
    private(set) var lastSnapshotPayload: [String: Any]?

    init() throws {
        let ctx = try XCTUnwrap(JSContext())
        var jsError: String?
        ctx.exceptionHandler = { _, exception in
            jsError = exception?.toString()
        }
        self.context = ctx

        let onBlit: @convention(block) (String) -> Void = { [weak self] id in
            self?.lastBlittedID = id
        }
        let onMessage: @convention(block) (String) -> Void = { [weak self] msg in
            guard msg.hasPrefix("__VJDECK_MSG__:"),
                  let data = String(msg.dropFirst("__VJDECK_MSG__:".count)).data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }
            if (json["type"] as? String) == "sourceSnapshots" {
                self?.lastSnapshotPayload = json
            } else {
                self?.lastPayload = json
            }
        }
        ctx.setObject(onBlit, forKeyedSubscript: "__swiftOnBlit" as NSString)
        ctx.setObject(onMessage, forKeyedSubscript: "__swiftOnMessage" as NSString)

        ctx.evaluateScript("""
            var window = this;
            var __videos = [];
            var __now = 1000;
            function HTMLMediaElement() {}
            HTMLMediaElement.NETWORK_LOADING = 2;
            HTMLMediaElement.NETWORK_NO_SOURCE = 3;
            HTMLMediaElement.prototype.play = function() {
              this.paused = false;
              this.ended = false;
              return Promise.resolve();
            };
            HTMLMediaElement.prototype.pause = function() { this.paused = true; };

            var performance = { now: function() { __now += 10; return __now; } };
            var console = { debug: function(msg) { __swiftOnMessage(String(msg)); } };
            function setInterval() { return 1; }
            function setTimeout() { return 1; }
            function MutationObserver() { this.observe = function() {}; }

            window.addEventListener = function() {};
            window.requestAnimationFrame = function() { return 1; };
            window.getComputedStyle = function(el) { return el.__style || { display: 'block', visibility: 'visible', opacity: '1' }; };

            var document = {
              defaultView: window,
              pictureInPictureElement: null,
              activeElement: null,
              hasFocus: function() { return false; },
              __listeners: {},
              addEventListener: function(evt, fn) {
                (this.__listeners[evt] = this.__listeners[evt] || []).push(fn);
              },
              __dispatch: function(evt, target) {
                var arr = (this.__listeners[evt] || []).slice();
                for (var i = 0; i < arr.length; i++) arr[i]({ type: evt, target: target });
              },
              querySelector: function() { return null; },
              querySelectorAll: function(sel) {
                if (sel === 'VIDEO, iframe' || sel === 'video, audio') return __videos.slice();
                return [];
              },
              createElement: function(tag) {
                if (String(tag).toLowerCase() === 'canvas') {
                  var c = {
                    width: 0,
                    height: 0,
                    __tainted: false,
                    __lastDrawnId: '',
                    getContext: function(kind) {
                      if (kind !== '2d') return null;
                      return {
                        drawImage: function(el) {
                          c.__lastDrawnId = el.__id || '';
                          if (el.__tainted) c.__tainted = true;
                        }
                      };
                    },
                    toDataURL: function() {
                      if (c.__tainted) {
                        var err = new Error('Tainted canvases may not be exported.');
                        err.name = 'SecurityError';
                        throw err;
                      }
                      return 'data:image/jpeg;base64,ZmFrZQ==';
                    }
                  };
                  return c;
                }
                return {};
              }
            };

            function __makeVideo(id, opts) {
              opts = opts || {};
              var v = Object.create(HTMLMediaElement.prototype);
              v.__id = id;
              v.id = id;
              v.tagName = 'VIDEO';
              v.isConnected = true;
              v.ownerDocument = document;
              v.__rootNode = opts.rootNode || document;
              v.getRootNode = function() { return this.__rootNode; };
              v.readyState = opts.readyState !== undefined ? opts.readyState : 4;
              v.networkState = 1;
              v.videoWidth = opts.videoWidth || 1920;
              v.videoHeight = opts.videoHeight || 1080;
              v.__rect = {
                width: opts.rectW !== undefined ? opts.rectW : 640,
                height: opts.rectH !== undefined ? opts.rectH : 360
              };
              v.getBoundingClientRect = function() { return this.__rect; };
              v.__style = {
                display: opts.display || 'block',
                visibility: opts.visibility || 'visible',
                opacity: opts.opacity !== undefined ? String(opts.opacity) : '1'
              };
              v.paused = !!opts.paused;
              v.ended = !!opts.ended;
              v.autoplay = !!opts.autoplay;
              v.muted = !!opts.muted;
              v.volume = opts.volume !== undefined ? opts.volume : 1.0;
              v.loop = !!opts.loop;
              v.playbackRate = 1.0;
              v.currentTime = opts.currentTime !== undefined ? opts.currentTime : 12.0;
              v.duration = 90.0;
              v.played = { length: opts.playedLength !== undefined ? opts.playedLength : 1 };
              v.seeking = false;
              v.currentSrc = opts.currentSrc || ('https://example.com/' + id + '.webm');
              v.crossOrigin = opts.crossOrigin !== undefined ? opts.crossOrigin : 'anonymous';
              v.preload = 'auto';
              v.__attrs = {};
              v.getAttribute = function(k) { return k in this.__attrs ? this.__attrs[k] : null; };
              v.setAttribute = function(k, val) { this.__attrs[k] = val; };
              v.removeAttribute = function(k) {
                delete this.__attrs[k];
                if (k === 'crossorigin') this.crossOrigin = null;
              };
              v.__listeners = {};
              v.addEventListener = function(evt, fn) {
                (this.__listeners[evt] = this.__listeners[evt] || []).push(fn);
              };
              v.removeEventListener = function(evt, fn) {
                var arr = this.__listeners[evt];
                if (!arr) return;
                this.__listeners[evt] = arr.filter(function(f) { return f !== fn; });
              };
              v.__dispatch = function(evt) {
                document.__dispatch(evt, this);
                var arr = (this.__listeners[evt] || []).slice();
                for (var i = 0; i < arr.length; i++) arr[i]({ type: evt, target: this });
              };
              v.load = function() {
                this.paused = true;
                this.readyState = 0;
                this.networkState = HTMLMediaElement.NETWORK_LOADING;
              };
              v.closest = function(sel) {
                if (opts.adContainer && sel.indexOf('.ima-ad-container') >= 0) return {};
                return null;
              };
              v.requestVideoFrameCallback = function() { return 1; };
              v.cancelVideoFrameCallback = function() {};
              return v;
            }

            function __setVideos(list) {
              for (var i = 0; i < __videos.length; i++) __videos[i].isConnected = false;
              __videos = list.slice();
              for (var j = 0; j < __videos.length; j++) __videos[j].isConnected = true;
            }

            var __lastAtlasWindow = null;
            var __atlasDrawCount = 0;
            window.open = function(_url, name) {
              var isAtlas = name === '__vjdeck_preview_atlas';
              if (isAtlas) __atlasDrawCount = 0;
              var pendingGLError = 0;
              var canvas = {
                width: 2,
                height: 2,
                style: {},
                addEventListener: function() {},
                getContext: function() {
                  return {
                    VERTEX_SHADER: 1, FRAGMENT_SHADER: 2, TEXTURE_2D: 3,
                    TEXTURE_MIN_FILTER: 4, TEXTURE_MAG_FILTER: 5, LINEAR: 6,
                    TEXTURE_WRAP_S: 7, TEXTURE_WRAP_T: 8, CLAMP_TO_EDGE: 9,
                    UNPACK_PREMULTIPLY_ALPHA_WEBGL: 10, RGBA: 11, UNSIGNED_BYTE: 12,
                    TRIANGLE_STRIP: 13, COLOR_BUFFER_BIT: 16384,
                    COMPILE_STATUS: 14, LINK_STATUS: 15, MAX_TEXTURE_SIZE: 16, NO_ERROR: 0,
                    get drawingBufferWidth() { return canvas.width; },
                    get drawingBufferHeight() { return canvas.height; },
                    isContextLost: function() { return false; },
                    createShader: function() { return {}; },
                    shaderSource: function() {},
                    compileShader: function() {},
                    getShaderParameter: function() { return true; },
                    createProgram: function() { return {}; },
                    attachShader: function() {},
                    linkProgram: function() {},
                    getProgramParameter: function() { return true; },
                    getParameter: function(p) { return p === 16 ? 4096 : 0; },
                    getError: function() { var e = pendingGLError; pendingGLError = 0; return e; },
                    createTexture: function() { return {}; },
                    bindTexture: function() {},
                    texParameteri: function() {},
                    pixelStorei: function() {},
                    viewport: function() {},
                    clearColor: function() {},
                    clear: function() {},
                    useProgram: function() {},
                    texImage2D: function(_t, _l, _i, _f, _ty, el) {
                      if (el && el.__tainted) {
                        var err = new Error('Tainted source');
                        err.name = 'SecurityError';
                        throw err;
                      }
                      if (el && el.__glError) {
                        pendingGLError = el.__glError;
                        return;
                      }
                      if (!isAtlas) __swiftOnBlit(el.__id || '');
                    },
                    drawArrays: function() {
                      if (isAtlas) __atlasDrawCount++;
                    }
                  };
                }
              };
              var win = {
                closed: false,
                close: function() { this.closed = true; },
                document: {
                  documentElement: { style: {} },
                  body: { style: {}, appendChild: function() {} },
                  createElement: function() { return canvas; }
                }
              };
              if (isAtlas) __lastAtlasWindow = win;
              return win;
            };
        """)
        if let jsError {
            XCTFail("Mock setup failed: \(jsError)")
        }

        ctx.evaluateScript(WebBrowserVideoTrackerScript.source)
        if let jsError {
            XCTFail("Tracker script failed to initialize: \(jsError)")
        }
    }

    func eval(_ script: String) {
        var jsError: String?
        context.exceptionHandler = { _, exception in
            jsError = exception?.toString()
        }
        context.evaluateScript(script)
        if let jsError {
            XCTFail("JS evaluation failed: \(jsError)")
        }
    }

    func evalBool(_ expr: String) -> Bool {
        var jsError: String?
        context.exceptionHandler = { _, exception in
            jsError = exception?.toString()
        }
        let val = context.evaluateScript(expr)
        if let jsError {
            XCTFail("JS evaluation failed: \(jsError)")
        }
        return val?.toBool() ?? false
    }

    func evalDouble(_ expr: String) -> Double {
        var jsError: String?
        context.exceptionHandler = { _, exception in
            jsError = exception?.toString()
        }
        let val = context.evaluateScript(expr)
        if let jsError {
            XCTFail("JS evaluation failed: \(jsError)")
        }
        return val?.toDouble() ?? .nan
    }
}
