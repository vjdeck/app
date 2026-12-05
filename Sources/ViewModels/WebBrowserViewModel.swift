import Combine
import Foundation

/// Engine-agnostic interface bridging a browser tab to its live renderer (CEF Chromium).
@MainActor
protocol WebBrowserPageController: AnyObject {
    func loadURLString(_ urlString: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func evaluateJavaScript(_ script: String)
    func setAudioMuted(_ muted: Bool)
    func updateMirrorSize(width: Int, height: Int)
    func updatePreviewAtlasSize(width: Int, height: Int)
    func setPreviewAtlasAllowed(_ allowed: Bool)
    func fetchInMemory(
        url: URL,
        pageOriginURL: URL?,
        headers: [String: String],
        maxBytes: Int
    ) async -> WebBrowserInMemoryFetchResponse?
    func close()
}

extension WebBrowserPageController {
    func updatePreviewAtlasSize(width: Int, height: Int) {}
    func setPreviewAtlasAllowed(_ allowed: Bool) {}
    func fetchInMemory(
        url: URL,
        pageOriginURL: URL?,
        headers: [String: String],
        maxBytes: Int
    ) async -> WebBrowserInMemoryFetchResponse? {
        nil
    }
}

/// Manages multiple tabs in the Web Browser window, per-tab Chromium navigation,
/// and independent per-tab Deck 1~4 GPU routing (switching tabs never breaks or
/// reassigns any Deck until the user manually clicks that Deck from another tab).
@MainActor
final class WebBrowserViewModel: ObservableObject {
    private static let lastURLKey = "webBrowserLastURL"
    private static let showBookmarksKey = "webBrowserShowBookmarks"

    @Published private(set) var tabs: [WebBrowserTab]
    @Published var selectedTabID: UUID

    /// Right sidebar with the bookmark list.
    @Published var showBookmarksSidebar = UserDefaults.standard.bool(forKey: showBookmarksKey) {
        didSet { UserDefaults.standard.set(showBookmarksSidebar, forKey: Self.showBookmarksKey) }
    }
    /// Debug-only GPU texture preview sidebar (Debug builds; right-click the GPU status chip).
    @Published var showMiniPreview = false
    @Published var addressBarFocusTrigger: Int = 0
    /// Shortcuts a focused web page left unhandled, for the window to perform.
    let commands = PassthroughSubject<WebBrowserCommand, Never>()
    @Published private(set) var availableDeckNumbers: [Int] = []
    /// Maps each routed Deck number (1...4) to the specific Browser tab ID it is bound to.
    @Published private(set) var deckTabAssignments: [Int: UUID] = [:]

    var isEditingAddressBar = false
    let captureService: WebBrowserCaptureService
    let waveformService: WebBrowserWaveformService

    private var cancellables = Set<AnyCancellable>()
    private var deckBrowserObservers: [Int: AnyCancellable] = [:]
    private var selectedTabObserver: AnyCancellable?

    var selectedTab: WebBrowserTab {
        tabs.first(where: { $0.id == selectedTabID }) ?? tabs[0]
    }

    /// All tab IDs currently routed to at least one Deck (1...4).
    var routedTabIDs: Set<UUID> {
        Set(deckTabAssignments.values)
    }

    /// All deck numbers currently bound to any tab.
    var routedDeckNumbers: Set<Int> {
        Set(deckTabAssignments.keys)
    }

    /// Sorted deck numbers currently bound to a specific tab.
    func deckNumbers(for tabID: UUID) -> [Int] {
        deckTabAssignments.compactMap { $0.value == tabID ? $0.key : nil }.sorted()
    }

    /// Title of the tab currently assigned to `deckNumber`, if any.
    func assignedTabTitle(for deckNumber: Int) -> String? {
        guard let tabID = deckTabAssignments[deckNumber] else { return nil }
        return tabs.first(where: { $0.id == tabID })?.title
    }

    /// All tab IDs that must remain compositing (`isHidden = false`) so their GPU
    /// `IOSurface`s keep pumping 60fps frames even when covered by another tab.
    var liveCompositingTabIDs: Set<UUID> {
        var ids = routedTabIDs
        ids.insert(selectedTabID)
        return ids
    }

    // Convenience accessors forwarding the selected tab for top-bar UI bindings
    var urlText: String {
        get { selectedTab.urlText }
        set {
            selectedTab.urlText = newValue
            objectWillChange.send()
        }
    }
    var pageTitle: String { selectedTab.title }
    var canGoBack: Bool { selectedTab.canGoBack }
    var canGoForward: Bool { selectedTab.canGoForward }
    var isLoading: Bool { selectedTab.isLoading }
    var estimatedProgress: Double { selectedTab.estimatedProgress }
    var navigationError: String? { selectedTab.navigationError }
    var detectedMedia: WebBrowserDetectedMedia? { selectedTab.detectedMedia }
    var isPageMuted: Bool { selectedTab.isPageMuted }

    init(
        captureService: WebBrowserCaptureService? = nil,
        waveformService: WebBrowserWaveformService = .shared
    ) {
        self.captureService = captureService ?? .shared
        self.waveformService = waveformService
        let saved = UserDefaults.standard.string(forKey: Self.lastURLKey)
        let initialURL = (saved?.isEmpty == false) ? saved! : WebBrowserURLResolver.defaultHomeURL.absoluteString
        let initialTab = WebBrowserTab(initialURLString: initialURL, title: "Web Browser")
        self.tabs = [initialTab]
        self.selectedTabID = initialTab.id

        self.captureService.registerTab(initialTab.id, title: initialTab.title)
        self.captureService.setPrimaryOutputTab(initialTab.id)

        observeSelectedTab()
        observeDecks()
        observeWaveformCacheClear()
    }

    // MARK: - Tab Management

    @discardableResult
    func openNewTab(
        url: URL? = nil,
        select: Bool = true,
        focusAddressBar: Bool = false
    ) -> WebBrowserTab {
        let initialURLString = url?.absoluteString ?? WebBrowserURLResolver.defaultHomeURL.absoluteString
        let title = url?.host ?? "New Tab"
        let tab = WebBrowserTab(initialURLString: initialURLString, title: title)
        tabs.append(tab)
        captureService.registerTab(tab.id, title: tab.title)
        if select {
            selectTab(tab.id)
        }
        if focusAddressBar {
            addressBarFocusTrigger &+= 1
        }
        return tab
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        if selectedTabID != id {
            let previousTab = selectedTab
            previousTab.endSpeedNudge()
            previousTab.cueRelease()
            isEditingAddressBar = false
            selectedTabID = id
            observeSelectedTab()
            captureService.setPrimaryOutputTab(id)
            selectedTab.requestMirrorRefresh()
            // Switching tabs never changes any Deck's bound tab.
        }
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectTab(tabs[index].id)
    }

    func selectNextTab() {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(idx + 1) % tabs.count].id)
    }

    func selectPreviousTab() {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(idx - 1 + tabs.count) % tabs.count].id)
    }

    @discardableResult
    func duplicateTab(_ id: UUID) -> WebBrowserTab? {
        guard let source = tabs.first(where: { $0.id == id }) else { return nil }
        let url = source.currentURL ?? WebBrowserURLResolver.resolve(source.urlText)
        let copy = WebBrowserTab(
            initialURLString: url?.absoluteString ?? WebBrowserURLResolver.defaultHomeURL.absoluteString,
            title: source.title
        )
        copy.sourceMode = source.sourceMode
        copy.isLooping = source.isLooping
        if let idx = tabs.firstIndex(where: { $0.id == id }) {
            tabs.insert(copy, at: idx + 1)
        } else {
            tabs.append(copy)
        }
        captureService.registerTab(copy.id, title: copy.title)
        selectTab(copy.id)
        return copy
    }

    /// Closes the specified tab. Returns `false` if it was the last tab (caller may close the window).
    @discardableResult
    func closeTab(_ id: UUID) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return true }
        guard tabs.count > 1 else { return false }

        let closing = tabs[idx]
        closing.resetWaveformState()
        closing.pauseAllMedia()
        disconnectDecks(boundTo: id)
        captureService.removeTab(id)
        tabs.remove(at: idx)

        if selectedTabID == id {
            let nextIdx = min(idx, tabs.count - 1)
            selectedTabID = tabs[nextIdx].id
            observeSelectedTab()
        }
        captureService.setPrimaryOutputTab(selectedTabID)
        return true
    }

    func closeOtherTabs(keeping id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        for tab in tabs where tab.id != id {
            tab.resetWaveformState()
            tab.pauseAllMedia()
            disconnectDecks(boundTo: tab.id)
            captureService.removeTab(tab.id)
        }
        tabs.removeAll { $0.id != id }
        if selectedTabID != id {
            selectedTabID = id
            observeSelectedTab()
        }
        captureService.setPrimaryOutputTab(id)
    }

    // MARK: - Selected Tab Navigation & Media Actions

    func loadInputURL() {
        guard let url = WebBrowserURLResolver.resolve(selectedTab.urlText) else { return }
        load(url: url)
    }

    func load(url: URL) {
        UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
        selectedTab.load(url: url)
    }

    func goBack() { selectedTab.goBack() }
    func goForward() { selectedTab.goForward() }
    func reloadOrStop() { selectedTab.reloadOrStop() }
    func togglePlayPause() { selectedTab.togglePlayPause() }
    func toggleMute() { selectedTab.toggleMute() }
    func setVolume(_ value: Double) { selectedTab.setVolume(value) }
    func toggleLoop() { selectedTab.toggleLoop() }
    func seek(toNormalized normalized: Double) { selectedTab.seek(toNormalized: normalized) }
    func seekBy(_ deltaSeconds: Double) { selectedTab.seekBy(deltaSeconds) }
    func cuePress() { selectedTab.cuePress() }
    func cueRelease() { selectedTab.cueRelease() }
    func setCuePointHere() { selectedTab.setCuePointHere() }
    func setPlaybackRate(_ rate: Double) { selectedTab.setPlaybackRate(rate) }
    func resetPlaybackRate() { selectedTab.resetPlaybackRate() }
    func beginSpeedNudge(_ rate: Double) { selectedTab.beginSpeedNudge(rate) }
    func endSpeedNudge() { selectedTab.endSpeedNudge() }
    func cycleDetectedSource() { selectedTab.cycleDetectedSource() }
    func requestDetectedSourceSnapshots() { selectedTab.requestDetectedSourceSnapshots() }
    func selectDetectedSource(id: Int) {
        selectedTab.selectDetectedSource(id: id)
    }

    func setSelectedTabSourceMode(_ mode: WebBrowserSourceMode) {
        let tab = selectedTab
        if tab.sourceMode != mode {
            tab.sourceMode = mode
            tab.stopDetectedSourcePreview(captureService: captureService)
            tab.applySourceMode()
        }
    }

    func pauseAllMedia() {
        for tab in tabs {
            tab.pauseAllMedia()
        }
    }

    func resetSessionState() {
        for tab in tabs {
            tab.resetWaveformState()
        }
        let lastURL = selectedTab.currentURL?.absoluteString
            ?? UserDefaults.standard.string(forKey: Self.lastURLKey)
            ?? WebBrowserURLResolver.defaultHomeURL.absoluteString
        let cleanTab = WebBrowserTab(initialURLString: lastURL, title: "Web Browser")
        tabs = [cleanTab]
        selectedTabID = cleanTab.id
        isEditingAddressBar = false
        observeSelectedTab()
    }

    func registerAllTabsWithCaptureService() {
        for tab in tabs {
            captureService.registerTab(tab.id, title: tab.title)
        }
        captureService.setPrimaryOutputTab(selectedTabID)
    }

    // MARK: - Per-Tab Browser Engine Event Sync

    func attachPageController(_ controller: any WebBrowserPageController, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        // Runs inside SwiftUI's makeNSView/updateNSView, so it must not publish capture state; tabs are
        // already registered when created and when the window opens (registerAllTabsWithCaptureService).
        tab.pageController = controller
        tab.applyMuteOverrideIfNeeded()
    }

    func detachPageController(_ controller: any WebBrowserPageController, for tabID: UUID) {
        if let tab = tabs.first(where: { $0.id == tabID }), tab.pageController === controller {
            tab.pageController = nil
        }
    }

    func handleLoadingStateChange(
        isLoading: Bool,
        canGoBack: Bool,
        canGoForward: Bool,
        for tabID: UUID
    ) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.isLoading = isLoading
        tab.canGoBack = canGoBack
        tab.canGoForward = canGoForward
    }

    func handleAddressChange(_ urlString: String, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              !urlString.isEmpty,
              let url = URL(string: urlString) else { return }
        // SPA navigations (e.g. YouTube video → video) change the address without a
        // main-frame load start, so drop the previous video's CUE point here too.
        if let previous = tab.currentURL, !Self.isSameDocument(previous, url) {
            tab.resetCueState()
            tab.clearObservedManifests()
            tab.resetWaveformState()
        }
        tab.currentURL = url
        tab.committedAddress = urlString
        if !(tabID == selectedTabID && isEditingAddressBar) {
            tab.urlText = urlString
        }
        if tabID == selectedTabID {
            UserDefaults.standard.set(urlString, forKey: Self.lastURLKey)
        }
        refreshWaveformAnalysis(for: tab)
    }

    /// `true` when two URLs differ at most by fragment (in-page anchor jumps).
    nonisolated static func isSameDocument(_ lhs: URL, _ rhs: URL) -> Bool {
        func stripped(_ url: URL) -> String {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return url.absoluteString
            }
            components.fragment = nil
            return components.string ?? url.absoluteString
        }
        return stripped(lhs) == stripped(rhs)
    }

    func handleTitleChange(_ title: String, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? (tab.currentURL?.host ?? "Web Browser") : trimmed
        if tab.title != resolved {
            tab.title = resolved
            captureService.updateTitle(resolved, for: tabID)
        }
    }

    func handleProgressChange(_ progress: Double, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.estimatedProgress = max(0, min(1, progress))
    }

    func handleNavigationStart(for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.navigationError = nil
        tab.detectedMedia = nil
        tab.stopDetectedSourcePreview(captureService: captureService)
        tab.clearAudioIndicator()
        tab.isEditingText = false
        tab.resetCueState()
        tab.clearObservedManifests()
        tab.resetWaveformState()
        tab.clearActiveSpeedNudge()
        tab.resetCaptureGeometryCache()
        captureService.updateExpectedSource(for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false)
    }

    func handleNavigationFinish(for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.applyMuteOverrideIfNeeded()
        tab.applyLoopOverrideIfNeeded()
        tab.requestMirrorRefresh()
    }

    func handleNavigationFailureMessage(_ message: String, for tabID: UUID) {
        tabs.first(where: { $0.id == tabID })?.navigationError = message
    }

    func handleTrackerMessage(_ body: Any, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let dict = body as? [String: Any] else { return }
        if (dict["type"] as? String) == "sourceSnapshots" {
            handleSourceSnapshotsMessage(dict, for: tab)
            return
        }
        let found = (dict["found"] as? Bool) ?? false
        let corsBlocked = (dict["corsBlocked"] as? Bool) ?? false
        tab.isAudibleIfUnmuted = (dict["audibleIfUnmuted"] as? Bool) ?? false
        tab.isAudible = (dict["audible"] as? Bool) ?? false
        tab.isEditingText = (dict["editingText"] as? Bool) ?? false

        guard found else {
            if tab.detectedMedia != nil {
                tab.detectedMedia = nil
            }
            tab.resetWaveformState()
            if tab.isPreviewAtlasActive || !tab.detectedSources.isEmpty {
                tab.stopDetectedSourcePreview(captureService: captureService)
            }
            if tab.shouldNotifyCaptureService(width: 0, height: 0, hasSource: false, corsBlocked: false) {
                captureService.updateExpectedSource(for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false)
            }
            return
        }

        let modeStr = (dict["mode"] as? String) ?? "video"
        let mode = WebBrowserSourceMode(rawValue: modeStr) ?? .video
        let width = (dict["sourceWidth"] as? NSNumber)?.intValue ?? 0
        let height = (dict["sourceHeight"] as? NSNumber)?.intValue ?? 0
        let volume = (dict["volume"] as? NSNumber)?.doubleValue ?? 1.0
        let playbackRate = (dict["playbackRate"] as? NSNumber)?.doubleValue ?? 1.0
        let isLooping = (dict["isLooping"] as? Bool) ?? tab.isLooping
        let rawCurrentTime = max(0, (dict["currentTime"] as? NSNumber)?.doubleValue ?? 0)
        let duration = max(0, (dict["duration"] as? NSNumber)?.doubleValue ?? 0)
        let isLive = (dict["isLive"] as? Bool) ?? (duration <= 0)
        let isAdPlaying = (dict["isAdPlaying"] as? Bool) ?? false
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let resolvedTime = mode == .video ? tab.resolvedTelemetryCurrentTime(rawCurrentTime, nowNs: nowNs) : 0
        let previousMedia = tab.detectedMedia

        let info = WebBrowserDetectedMedia(
            sourceMode: mode,
            sourceWidth: width,
            sourceHeight: height,
            isPlaying: (dict["isPlaying"] as? Bool) ?? false,
            isMuted: (dict["isMuted"] as? Bool) ?? false,
            volume: max(0, min(1, volume)),
            isLooping: isLooping,
            playbackRate: playbackRate,
            currentTime: resolvedTime,
            duration: duration,
            isLiveStream: isLive,
            isAdPlaying: mode == .video && isAdPlaying,
            sourceCount: max(1, (dict["count"] as? NSNumber)?.intValue ?? 1),
            activeIndex: max(0, (dict["activeIndex"] as? NSNumber)?.intValue ?? 0),
            isCORSBlocked: corsBlocked,
            activeSourceID: max(0, (dict["activeSourceId"] as? NSNumber)?.intValue ?? 0),
            mediaSrc: (dict["mediaSrc"] as? String) ?? ""
        )

        if tab.detectedMedia != info {
            tab.detectedMedia = info
        }
        refreshWaveformAnalysis(for: tab)
        if info.sourceCount <= 1 && (tab.isPreviewAtlasActive || !tab.detectedSources.isEmpty) {
            tab.stopDetectedSourcePreview(captureService: captureService)
        }
        if mode == .video {
            if tab.shouldAcceptTelemetryVolume(nowNs: nowNs) {
                tab.syncVolumeFromTelemetry(info.volume)
            }
            if tab.shouldAcceptTelemetryRate(nowNs: nowNs), abs(tab.playbackRate - info.playbackRate) > 0.01 {
                tab.playbackRate = info.playbackRate
            }
            // Swift `tab.isLooping` is authoritative per tab; push it to newly detected videos
            // or if the injected script booted with a different default after navigation.
            if previousMedia?.sourceMode != .video || info.isLooping != tab.isLooping {
                tab.applyLoopOverrideIfNeeded()
            }
            if info.duration > 0 && tab.cuePointSeconds > info.duration {
                tab.cuePointSeconds = 0
            }
        }

        let hasSource = width > 0 && height > 0
        if tab.shouldNotifyCaptureService(width: width, height: height, hasSource: hasSource, corsBlocked: corsBlocked) {
            if hasSource {
                tab.pageController?.updateMirrorSize(width: width, height: height)
            }
            captureService.updateExpectedSource(
                for: tabID,
                width: width,
                height: height,
                hasSource: hasSource,
                corsBlocked: corsBlocked
            )
        }
    }

    private func handleSourceSnapshotsMessage(_ dict: [String: Any], for tab: WebBrowserTab) {
        guard tab.isPreviewAtlasActive else { return }

        let modeStr = (dict["mode"] as? String) ?? tab.sourceMode.rawValue
        let mode = WebBrowserSourceMode(rawValue: modeStr) ?? tab.sourceMode
        guard mode == tab.sourceMode else { return }

        guard let rawCols = (dict["atlasCols"] as? NSNumber)?.intValue,
              let rawRows = (dict["atlasRows"] as? NSNumber)?.intValue,
              (1...WebBrowserDetectedSourceItem.maxAtlasCols).contains(rawCols),
              (1...WebBrowserDetectedSourceItem.maxAtlasRows).contains(rawRows),
              let rawItems = dict["items"] as? [[String: Any]] else {
            return
        }

        let maxSlots = min(WebBrowserDetectedSourceItem.maxSources, rawCols * rawRows)
        guard rawItems.count <= maxSlots else { return }

        var seenIDs = Set<Int>()
        var seenTiles = Set<Int>()
        var parsed: [WebBrowserDetectedSourceItem] = []
        parsed.reserveCapacity(rawItems.count)

        for item in rawItems {
            guard let id = (item["id"] as? NSNumber)?.intValue, id > 0,
                  seenIDs.insert(id).inserted,
                  let index = (item["index"] as? NSNumber)?.intValue, index >= 0,
                  let tileIndex = (item["tileIndex"] as? NSNumber)?.intValue,
                  (0..<maxSlots).contains(tileIndex),
                  seenTiles.insert(tileIndex).inserted else {
                return
            }
            let width = max(0, (item["width"] as? NSNumber)?.intValue ?? 0)
            let height = max(0, (item["height"] as? NSNumber)?.intValue ?? 0)
            let isActive = (item["isActive"] as? Bool) ?? false
            let isPlaying = (item["isPlaying"] as? Bool) ?? false
            let isMuted = (item["isMuted"] as? Bool) ?? false
            let isAudible = (item["isAudible"] as? Bool) ?? false
            let isPiP = (item["isPiP"] as? Bool) ?? false
            let currentTime = max(0, (item["currentTime"] as? NSNumber)?.doubleValue ?? 0)
            let duration = max(0, (item["duration"] as? NSNumber)?.doubleValue ?? 0)
            let isLive = (item["isLive"] as? Bool) ?? (duration <= 0)
            let corsBlocked = (item["corsBlocked"] as? Bool) ?? false
            let hasFrame = (item["hasFrame"] as? Bool) ?? false

            parsed.append(WebBrowserDetectedSourceItem(
                id: id,
                index: index,
                tileIndex: tileIndex,
                atlasCols: rawCols,
                atlasRows: rawRows,
                sourceMode: mode,
                width: width,
                height: height,
                isActive: isActive,
                isPlaying: isPlaying,
                isMuted: isMuted,
                isAudible: isAudible,
                isPiP: isPiP,
                currentTime: currentTime,
                duration: duration,
                isLiveStream: isLive,
                isCORSBlocked: corsBlocked,
                hasFrame: hasFrame
            ))
        }

        // Derive atlas pixel dimensions natively from validated grid bounds (never trust page sizes).
        let derivedWidth = rawCols * WebBrowserDetectedSourceItem.tilePixelWidth
        let derivedHeight = rawRows * WebBrowserDetectedSourceItem.tilePixelHeight
        let nextSize = CGSize(width: derivedWidth, height: derivedHeight)
        if tab.expectedPreviewAtlasPixelSize != nextSize {
            tab.updateExpectedPreviewAtlasPixelSize(nextSize)
            tab.pageController?.updatePreviewAtlasSize(width: derivedWidth, height: derivedHeight)
        }

        if tab.detectedSources != parsed {
            tab.detectedSources = parsed
        }
    }

    // MARK: - Deck Routing (Per-Tab Persistent Binding)

    /// Routes the currently selected tab to `deckNumber`.
    /// - If `deckNumber` is already bound to the selected tab: disconnects `deckNumber`.
    /// - If `deckNumber` is unbound OR bound to another tab: binds `deckNumber` to the selected tab.
    func toggleDeckRouting(_ deckNumber: Int) {
        guard let deck = PlaylistViewModel.shared.activeDecks[deckNumber] else { return }
        let targetTab = selectedTab

        if deck.browserInputActive && deck.browserInputTabID == targetTab.id {
            deck.disconnectBrowserInput()
        } else {
            captureService.registerTab(targetTab.id, title: targetTab.title)
            if deck.connectBrowserInput(tab: targetTab) {
                targetTab.requestMirrorRefresh()
            }
        }
    }

    func disconnectDecks(boundTo tabID: UUID) {
        for deck in PlaylistViewModel.shared.activeDecks.values
        where deck.browserInputActive && deck.browserInputTabID == tabID {
            deck.disconnectBrowserInput()
        }
    }

    func disconnectAllDecks() {
        for deck in PlaylistViewModel.shared.activeDecks.values where deck.browserInputActive {
            deck.disconnectBrowserInput()
        }
    }

    // MARK: - Observers

    private func observeSelectedTab() {
        selectedTabObserver = selectedTab.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    private func observeDecks() {
        PlaylistViewModel.shared.$activeDecks
            .sink { [weak self] decks in
                self?.syncDeckObservers(decks: decks)
            }
            .store(in: &cancellables)
        syncDeckObservers(decks: PlaylistViewModel.shared.activeDecks)
    }

    private func observeWaveformCacheClear() {
        NotificationCenter.default.publisher(
            for: WebBrowserWaveformService.cacheDidClearNotification,
            object: waveformService
        )
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.resetAllTabWaveforms()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.resetAllTabWaveforms()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func resetAllTabWaveforms() {
        for tab in tabs {
            tab.resetWaveformState()
        }
    }

    private func syncDeckObservers(decks: [Int: PlayerViewModel]) {
        availableDeckNumbers = decks.keys.sorted()

        for number in deckBrowserObservers.keys where decks[number] == nil {
            deckBrowserObservers.removeValue(forKey: number)
        }

        for (number, deck) in decks where deckBrowserObservers[number] == nil {
            deckBrowserObservers[number] = Publishers.CombineLatest(
                deck.$browserInputActive,
                deck.$browserInputTabID
            )
            .sink { [weak self] isActive, tabID in
                guard let self else { return }
                var updated = self.deckTabAssignments
                if isActive, let tabID {
                    updated[number] = tabID
                } else {
                    updated.removeValue(forKey: number)
                }
                if self.deckTabAssignments != updated {
                    self.deckTabAssignments = updated
                    self.refreshAllTabWaveformAnalyses()
                }
            }
        }
        refreshDeckAssignments(from: decks)
    }

    private func refreshDeckAssignments(from decks: [Int: PlayerViewModel]? = nil) {
        let active = decks ?? PlaylistViewModel.shared.activeDecks
        var assignments: [Int: UUID] = [:]
        for (number, deck) in active where deck.browserInputActive {
            if let tabID = deck.browserInputTabID {
                assignments[number] = tabID
            }
        }
        if deckTabAssignments != assignments {
            deckTabAssignments = assignments
            refreshAllTabWaveformAnalyses()
        }
    }

    func handleObservedManifest(
        body: Data,
        urlString: String,
        mimeType: String,
        headers: [String: String],
        for tabID: UUID
    ) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let url = URL(string: urlString),
              !body.isEmpty else {
            return
        }
        let manifest = WebBrowserObservedManifest(
            url: url,
            mimeType: mimeType,
            body: body,
            headers: headers,
            observedAt: Date()
        )
        guard manifest.kind != nil else { return }
        tab.recordObservedManifest(manifest)
        refreshWaveformAnalysis(for: tab)
    }

    private func refreshWaveformAnalysis(for tab: WebBrowserTab) {
        tab.updateWaveformAnalysis(
            isRoutedToDeck: routedTabIDs.contains(tab.id),
            service: waveformService
        )
    }

    private func refreshAllTabWaveformAnalyses() {
        let routed = routedTabIDs
        for tab in tabs {
            tab.updateWaveformAnalysis(
                isRoutedToDeck: routed.contains(tab.id),
                service: waveformService
            )
        }
    }
}
