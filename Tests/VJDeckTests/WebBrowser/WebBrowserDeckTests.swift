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

    // MARK: - Deck Integration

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
    func testMoveTabReordersAndKeepsSelection() {
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared)
        let a = vm.selectedTab
        let b = vm.openNewTab(select: false)
        let c = vm.openNewTab(select: false)
        defer { vm.closeOtherTabs(keeping: a.id) }
        vm.selectTab(b.id)

        vm.moveTab(a.id, to: 2)
        XCTAssertEqual(vm.tabs.map(\.id), [b.id, c.id, a.id])
        XCTAssertEqual(vm.selectedTabID, b.id)

        vm.moveTab(a.id, to: 0)
        XCTAssertEqual(vm.tabs.map(\.id), [a.id, b.id, c.id])

        // Out-of-range places clamp to the ends; unknown tabs change nothing.
        vm.moveTab(a.id, to: 99)
        XCTAssertEqual(vm.tabs.map(\.id), [b.id, c.id, a.id])
        vm.moveTab(a.id, to: -5)
        XCTAssertEqual(vm.tabs.map(\.id), [a.id, b.id, c.id])
        vm.moveTab(UUID(), to: 0)
        XCTAssertEqual(vm.tabs.map(\.id), [a.id, b.id, c.id])

        // ⌘1–9 follow the new order.
        vm.moveTab(c.id, to: 0)
        vm.selectTab(at: 0)
        XCTAssertEqual(vm.selectedTabID, c.id)
    }

    @MainActor
    func testSavedSessionKeepsTabOrderAndSelection() throws {
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared)
        let a = vm.selectedTab
        let b = vm.openNewTab(url: URL(string: "https://example.com/b"), select: false)
        defer { vm.closeOtherTabs(keeping: a.id) }
        vm.selectTab(b.id)

        let session = vm.savedSession
        XCTAssertEqual(session.tabs.count, 2)
        XCTAssertEqual(session.tabs[1], .init(url: "https://example.com/b", title: "example.com"))
        XCTAssertEqual(session.selectedIndex, 1)

        let decoded = try JSONDecoder().decode(
            WebBrowserViewModel.SavedSession.self,
            from: JSONEncoder().encode(session)
        )
        XCTAssertEqual(decoded, session)
    }

    @MainActor
    func testSavedSessionKeepsSubmittedAddressAndOnlyWebAddresses() {
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared)
        let tab = vm.selectedTab
        let home = WebBrowserURLResolver.homeURL.absoluteString

        // A submitted address still loading is saved, not the page shown before it.
        tab.currentURL = URL(string: "https://example.com/old")
        tab.load(url: URL(string: "https://example.com/new")!)
        XCTAssertEqual(vm.savedSession.tabs[0].url, "https://example.com/new")

        XCTAssertEqual(WebBrowserViewModel.restorableAddress("about:blank"), home)
        XCTAssertEqual(WebBrowserViewModel.restorableAddress("blob:https://example.com/123"), home)
        XCTAssertEqual(WebBrowserViewModel.restorableAddress("not an address"), home)
        XCTAssertEqual(WebBrowserViewModel.restorableAddress(""), home)
        XCTAssertEqual(
            WebBrowserViewModel.restorableAddress("https://www.nicovideo.jp/watch/sm9"),
            "https://www.nicovideo.jp/watch/sm9"
        )
    }

    @MainActor
    func testDeferredPageLoadStartsOnceAndResetsWithSession() {
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared)
        XCTAssertFalse(vm.isPageLoadDeferred)
        vm.deferPageLoad()
        XCTAssertTrue(vm.isPageLoadDeferred)
        vm.startDeferredPageLoad()
        XCTAssertFalse(vm.isPageLoadDeferred)

        // Closing the window resets the session; the next open loads right away.
        vm.deferPageLoad()
        vm.resetSessionState()
        XCTAssertFalse(vm.isPageLoadDeferred)
    }

    @MainActor
    func testConnectBrowserInputRespectsMediaLoadLock() {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }

        deck.playbackState = .playing
        deck.toggleMediaLoadLock()
        XCTAssertTrue(deck.isMediaChangeBlocked)

        XCTAssertFalse(deck.connectBrowserInput(tabID: UUID()))
        XCTAssertFalse(deck.browserInputActive)

        deck.toggleMediaLoadLock()
        XCTAssertTrue(deck.connectBrowserInput(tabID: UUID()))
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
    func testDeckSelectionKeepsDeckHolds() throws {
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

        let vm = WebBrowserViewModel(captureService: capture)
        let routed = vm.selectedTab
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb, tabID: routed.id)
        vm.toggleDeckRouting(1)
        XCTAssertEqual(vm.deckNumbers(for: routed.id), [1])
        vm.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": false,
            "playbackRate": 1.0, "currentTime": 30.0, "duration": 200.0, "isLive": false,
            "count": 1, "activeIndex": 0, "corsBlocked": false,
        ], for: routed.id)

        // A Deck's globe button opening a tab leaves the routed tab's Deck-held nudge alone.
        routed.beginSpeedNudge(1.2)
        let fresh = vm.openNewTab(focusAddressBar: true, fromDeck: true)
        XCTAssertEqual(vm.selectedTabID, fresh.id)
        XCTAssertTrue(routed.isSpeedNudging)
        XCTAssertTrue(vm.takeAddressBarFocusRequest())
        XCTAssertFalse(vm.takeAddressBarFocusRequest(), "a focus request is applied once")

        // Going back to the routed tab from the Deck keeps the hold too.
        vm.selectTab(routed.id, fromDeck: true)
        XCTAssertTrue(routed.isSpeedNudging)

        // A switch made in the browser ends holds.
        vm.selectTab(fresh.id)
        XCTAssertFalse(routed.isSpeedNudging)

        // An unrouted tab's hold ends even when a Deck switches away from it.
        fresh.detectedMedia = routed.detectedMedia
        fresh.beginSpeedNudge(0.8)
        vm.selectTab(routed.id, fromDeck: true)
        XCTAssertFalse(fresh.isSpeedNudging)
    }

    @MainActor
    func testDeckGlobeHomePageMatchIgnoresTrailingSlashAndFragment() throws {
        let home = try XCTUnwrap(URL(string: "https://www.youtube.com"))
        XCTAssertTrue(WebBrowserURLResolver.isSamePage(try XCTUnwrap(URL(string: "https://www.youtube.com/")), home))
        XCTAssertTrue(WebBrowserURLResolver.isSamePage(try XCTUnwrap(URL(string: "HTTPS://WWW.YouTube.com/#top")), home))
        XCTAssertFalse(WebBrowserURLResolver.isSamePage(try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=1")), home))
        XCTAssertFalse(WebBrowserURLResolver.isSamePage(try XCTUnwrap(URL(string: "https://youtube.com/")), home))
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

    // MARK: - Helpers

    func makeTestIOSurface(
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

final class RecordingPageController: WebBrowserPageController {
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
final class TrackerScriptHarness {
    let context: JSContext
    private(set) var lastBlittedID: String?
    private(set) var lastPayload: [String: Any]?
    private(set) var lastSnapshotPayload: [String: Any]?

    /// `pageScript` runs after the DOM mock and before the tracker, like the page's own scripts.
    init(pageScript: String = "") throws {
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

            var __hasFocus = false;
            var __windowListeners = [];
            window.addEventListener = function(type, fn, options) {
              var capture = options === true || !!(options && options.capture);
              __windowListeners.push({ type: type, fn: fn, capture: capture });
            };
            function Event(type) {
              this.type = type;
              this.isTrusted = false;
              this.__stopped = false;
              this.stopImmediatePropagation = function() { this.__stopped = true; };
            }
            function FocusEvent(type) { Event.call(this, type); }
            // As in Chromium: an on<type> handler is a configurable accessor on the window. Setting
            // a function adds its listener at the end of the list (a later function keeps that
            // place); setting null removes it.
            var __handlerSlots = {};
            ['blur', 'focus'].forEach(function(type) {
              var entry = null;
              Object.defineProperty(window, 'on' + type, {
                configurable: true,
                enumerable: true,
                get: function() { return __handlerSlots[type] || null; },
                set: function(v) {
                  var fn = (typeof v === 'function') ? v : null;
                  if (fn && !entry) {
                    entry = { type: type, capture: false, fn: function(e) {
                      var h = __handlerSlots[type];
                      if (typeof h === 'function') Function.prototype.call.call(h, window, e);
                    } };
                    __windowListeners.push(entry);
                  } else if (!fn && entry) {
                    __windowListeners.splice(__windowListeners.indexOf(entry), 1);
                    entry = null;
                  }
                  __handlerSlots[type] = fn;
                }
              });
            });
            // Chromium runs a window's listeners in the order they were added, capture or not
            // (measured on Chrome 152: a capture listener added after onfocus runs after it).
            window.dispatchEvent = function(e) {
              e.target = window;
              var order = __windowListeners.filter(function(l) { return l.type === e.type; });
              for (var i = 0; i < order.length && !e.__stopped; i++) order[i].fn(e);
              return true;
            };
            function __setWindowFocused(focused) {
              __hasFocus = focused;
              var e = new FocusEvent(focused ? 'focus' : 'blur');
              e.isTrusted = true;
              window.dispatchEvent(e);
            }
            window.requestAnimationFrame = function() { return 1; };
            window.getComputedStyle = function(el) { return el.__style || { display: 'block', visibility: 'visible', opacity: '1' }; };

            var document = {
              defaultView: window,
              pictureInPictureElement: null,
              activeElement: null,
              hasFocus: function() { return __hasFocus; },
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
                __checkSelectorList(sel);
                if (opts.adContainer && sel.indexOf('.ima-ad-container') >= 0) return {};
                if (opts.adWrapper && sel.indexOf(opts.adWrapper) >= 0) return {};
                return null;
              };
              v.requestVideoFrameCallback = function() { return 1; };
              v.cancelVideoFrameCallback = function() {};
              return v;
            }

            // A malformed selector list makes the real closest() throw, which the tracker catches
            // as "no ad", so throw here too: every item non-empty, brackets and quotes balanced.
            function __checkSelectorList(sel) {
              var depth = 0, quote = null, item = '';
              var items = [];
              for (var i = 0; i < sel.length; i++) {
                var ch = sel[i];
                if (quote) {
                  if (ch === quote) quote = null;
                } else if (ch === '"' || ch === "'") {
                  quote = ch;
                } else if (ch === '[' || ch === '(') {
                  depth++;
                } else if (ch === ']' || ch === ')') {
                  depth--;
                  if (depth < 0) throw new SyntaxError('unbalanced selector: ' + sel);
                } else if (ch === ',' && depth === 0) {
                  items.push(item);
                  item = '';
                  continue;
                }
                item += ch;
              }
              items.push(item);
              if (quote || depth !== 0 || items.some(function(s) { return !s.trim(); })) {
                throw new SyntaxError('malformed selector list: ' + sel);
              }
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

        if !pageScript.isEmpty {
            ctx.evaluateScript(pageScript)
            if let jsError {
                XCTFail("Page script failed: \(jsError)")
            }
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
