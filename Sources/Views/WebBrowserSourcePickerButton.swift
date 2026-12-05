import AppKit
import Metal
import QuartzCore
import SwiftUI

/// Multi-source switcher button in the browser's routing row.
/// Clicking cycles to the next detected source; hovering opens a floating live-GPU
/// thumbnail grid directly underneath (as a non-activating child panel above the Chromium
/// view) rendering zero-copy Metal textures identical to the Deck output.
struct WebBrowserSourcePickerButton: View {
    @ObservedObject var tab: WebBrowserTab
    let media: WebBrowserDetectedMedia

    @StateObject private var controller = SourcePickerPanelController()

    private var isHighlighted: Bool {
        controller.isPresented || controller.isHoveringButton
    }

    var body: some View {
        Button {
            tab.cycleDetectedSource()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 9, weight: .semibold))
                Text("\(media.activeIndex + 1)/\(media.sourceCount)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
            }
            .foregroundColor(isHighlighted ? .cyan : .white.opacity(0.8))
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                WebBrowserChromePalette.shape.fill(
                    isHighlighted ? Color.cyan.opacity(0.16) : WebBrowserChromePalette.control
                )
            )
            .contentShape(WebBrowserChromePalette.shape)
        }
        .buttonStyle(.plain)
        .background(SourcePickerAnchorView(controller: controller))
        .onHover { hovering in
            controller.setButtonHovering(hovering, tab: tab, media: media)
        }
        .onChange(of: tab.id) { _, _ in
            controller.dismissImmediately()
        }
        .onChange(of: tab.sourceMode) { _, _ in
            controller.dismissImmediately()
        }
        .onChange(of: media.sourceCount) { _, newCount in
            if newCount <= 1 {
                controller.dismissImmediately()
            } else if controller.isPresented {
                tab.requestDetectedSourceSnapshots()
                controller.relayoutIfNeeded(tab: tab, media: media)
            }
        }
        .onChange(of: media.activeIndex) { _, _ in
            if controller.isPresented {
                tab.requestDetectedSourceSnapshots()
            }
        }
        .onChange(of: tab.detectedSources.count) { _, _ in
            if controller.isPresented {
                controller.relayoutIfNeeded(tab: tab, media: media)
            }
        }
        .onDisappear {
            controller.dismissImmediately()
        }
    }
}

// MARK: - Shared Live Metal Render Hub (Zero-Copy Deck & Preview Atlas IOSurfaces)

private final class SourcePreviewRenderHub: @unchecked Sendable {
    struct TileConfig {
        let tabID: UUID
        let sourceID: Int
        let activeDeckSourceID: Int
        let isActive: Bool
        let uvRect: CGRect
        let expectedAtlasSize: CGSize
        let hasAtlasFrame: Bool
        let isCORSBlocked: Bool
    }

    private struct TileEntry {
        weak var layer: CAMetalLayer?
        var config: TileConfig
    }

    let renderer: MetalRenderer?
    private let lock = NSLock()
    private var entries: [ObjectIdentifier: TileEntry] = [:]
    private var displayLink: AppDisplayLinkDriver?
    private var throttle = DisplayLinkFrameThrottle()
    private var isRunning = false
    private var generation: UInt64 = 0

    init() {
        self.renderer = MetalRenderer()
    }

    func register(layer: CAMetalLayer, config: TileConfig) {
        let key = ObjectIdentifier(layer)
        lock.withLock {
            entries[key] = TileEntry(layer: layer, config: config)
        }
    }

    func unregister(layer: CAMetalLayer) {
        let key = ObjectIdentifier(layer)
        lock.withLock {
            _ = entries.removeValue(forKey: key)
        }
    }

    @MainActor
    func start(for view: NSView) {
        lock.withLock {
            isRunning = true
            generation &+= 1
        }
        if displayLink == nil {
            let driver = AppDisplayLinkDriver(label: "com.bada.VJDeck.web-browser-source-picker") { [weak self] in
                self?.renderAll()
            }
            displayLink = driver
            driver.start(for: view)
        }
    }

    @MainActor
    func stop() {
        lock.withLock {
            isRunning = false
            generation &+= 1
            entries.removeAll()
        }
        let driver = displayLink
        displayLink = nil
        driver?.stop()
        renderer?.flushTextureCache()
    }

    private func renderAll() {
        autoreleasepool {
            let now = CFAbsoluteTimeGetCurrent()
            let batch: (generation: UInt64, items: [(CAMetalLayer, TileConfig)])? = lock.withLock {
                guard isRunning else { return nil }
                guard throttle.shouldRender(at: now, interval: 1.0 / 30.0) else { return nil }
                var live: [(CAMetalLayer, TileConfig)] = []
                var deadKeys: [ObjectIdentifier] = []
                for (key, entry) in entries {
                    if let layer = entry.layer {
                        live.append((layer, entry.config))
                    } else {
                        deadKeys.append(key)
                    }
                }
                for key in deadKeys {
                    entries.removeValue(forKey: key)
                }
                return (generation, live)
            }

            guard let batch, !batch.items.isEmpty, let renderer else { return }

            var deckTextures: [UUID: MTLTexture] = [:]
            var atlasTextures: [UUID: MTLTexture] = [:]
            var lookedUpTabs = Set<UUID>()

            for (layer, config) in batch.items {
                let stillCurrent = lock.withLock { isRunning && generation == batch.generation }
                guard stillCurrent else { return }

                if !lookedUpTabs.contains(config.tabID) {
                    lookedUpTabs.insert(config.tabID)
                    if let deckPB = WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: config.tabID),
                       let deckTex = renderer.texture(from: deckPB) {
                        deckTextures[config.tabID] = deckTex
                    }
                    if let atlasPB = WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: config.tabID),
                       let atlasTex = renderer.texture(from: atlasPB) {
                        atlasTextures[config.tabID] = atlasTex
                    }
                }

                let size = layer.drawableSize
                guard size.width > 0, size.height > 0 else { continue }
                guard let drawable = layer.nextDrawable() else { continue }

                let matchesActiveDeck = config.isActive
                    && (config.activeDeckSourceID == 0 || config.sourceID == 0 || config.sourceID == config.activeDeckSourceID)
                let atlasMatchesGeometry: Bool = {
                    guard let atlasTex = atlasTextures[config.tabID] else { return false }
                    guard config.expectedAtlasSize.width > 0, config.expectedAtlasSize.height > 0 else { return true }
                    return atlasTex.width == Int(config.expectedAtlasSize.width)
                        && atlasTex.height == Int(config.expectedAtlasSize.height)
                }()

                if config.isCORSBlocked {
                    renderer.clearDrawable(drawable)
                } else if matchesActiveDeck, let deckTex = deckTextures[config.tabID] {
                    // Render the exact live GPU texture currently feeding the Deck.
                    renderer.render(texture: deckTex, toDrawable: drawable, viewSize: size)
                } else if config.hasAtlasFrame, atlasMatchesGeometry, let atlasTex = atlasTextures[config.tabID] {
                    // Render this source's tile directly from the live GPU preview atlas IOSurface.
                    renderer.renderTile(texture: atlasTex, uvRect: config.uvRect, toDrawable: drawable)
                } else {
                    renderer.clearDrawable(drawable)
                }
            }
        }
    }
}

private final class PassThroughMetalLayerView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let target = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if target.width > 0, target.height > 0, metalLayer.drawableSize != target {
            metalLayer.drawableSize = target
        }
    }
}

private struct SourcePreviewMetalView: NSViewRepresentable {
    let hub: SourcePreviewRenderHub
    let config: SourcePreviewRenderHub.TileConfig

    final class Coordinator {
        let hub: SourcePreviewRenderHub
        init(hub: SourcePreviewRenderHub) { self.hub = hub }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(hub: hub)
    }

    func makeNSView(context: Context) -> PassThroughMetalLayerView {
        let view = PassThroughMetalLayerView(frame: .zero)
        view.metalLayer.device = hub.renderer?.device
        view.metalLayer.pixelFormat = .bgra8Unorm
        view.metalLayer.framebufferOnly = false
        view.metalLayer.isOpaque = true
        hub.register(layer: view.metalLayer, config: config)
        return view
    }

    func updateNSView(_ nsView: PassThroughMetalLayerView, context: Context) {
        hub.register(layer: nsView.metalLayer, config: config)
    }

    static func dismantleNSView(_ nsView: PassThroughMetalLayerView, coordinator: Coordinator) {
        coordinator.hub.unregister(layer: nsView.metalLayer)
    }
}

// MARK: - Floating Child Panel Controller

@MainActor
private final class SourcePickerPanelController: ObservableObject {
    @Published private(set) var isPresented = false
    @Published private(set) var isHoveringButton = false

    weak var anchorView: NSView?

    private let renderHub = SourcePreviewRenderHub()
    private var isHoveringPanel = false
    private var panel: SourcePickerPanel?
    private var containerView: HoverTrackingContainerView?
    private var hostingView: NSHostingView<WebBrowserSourcePickerPanelContent>?
    private var closeTask: Task<Void, Never>?
    private var windowObservers: [NSObjectProtocol] = []
    private var outsideClickMonitor: Any?
    private weak var activeTab: WebBrowserTab?

    private static let hoverCloseDelay: Duration = .milliseconds(200)

    func setButtonHovering(_ hovering: Bool, tab: WebBrowserTab, media: WebBrowserDetectedMedia) {
        isHoveringButton = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
            present(tab: tab, media: media)
        } else {
            scheduleCloseIfNotHovered()
        }
    }

    func relayoutIfNeeded(tab: WebBrowserTab, media: WebBrowserDetectedMedia) {
        guard isPresented, let panel, let hostingView else { return }
        let placement = resolvedPlacement(for: tab, expectedCount: media.sourceCount)
        let content = makeContentView(tab: tab, expectedCount: media.sourceCount, opensAbove: placement.opensAbove)
        hostingView.rootView = content
        applyPanelFrame(panel, frame: placement.frame)
    }

    func dismissImmediately() {
        closeTask?.cancel()
        closeTask = nil
        isHoveringPanel = false

        activeTab?.stopDetectedSourcePreview()
        activeTab = nil
        renderHub.stop()

        removeObserversAndMonitors()

        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        if isPresented {
            isPresented = false
        }
    }

    private func present(tab: WebBrowserTab, media: WebBrowserDetectedMedia) {
        guard media.sourceCount > 1,
              let anchorView,
              let parentWindow = anchorView.window else { return }

        let tabChanged = activeTab !== tab
        if tabChanged {
            activeTab?.stopDetectedSourcePreview()
        }
        activeTab = tab

        let placement = resolvedPlacement(for: tab, expectedCount: media.sourceCount)
        let content = makeContentView(tab: tab, expectedCount: media.sourceCount, opensAbove: placement.opensAbove)
        if panel == nil {
            createPanel(content: content)
        } else if let hostingView {
            hostingView.rootView = content
        }

        guard let panel, let containerView else { return }

        applyPanelFrame(panel, frame: placement.frame)

        if !isPresented || tabChanged || panel.parent !== parentWindow {
            panel.parent?.removeChildWindow(panel)
            parentWindow.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
            isPresented = true
            installObserversAndMonitors(for: parentWindow)
        }

        renderHub.start(for: containerView)
        tab.startDetectedSourcePreview()
    }

    private func createPanel(content: WebBrowserSourcePickerPanelContent) {
        let newPanel = SourcePickerPanel(
            contentRect: NSRect(origin: .zero, size: content.preferredPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.isReleasedWhenClosed = false
        newPanel.hidesOnDeactivate = true
        newPanel.acceptsMouseMovedEvents = true
        newPanel.ignoresMouseEvents = false

        let hosting = NSHostingView(rootView: content)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let container = HoverTrackingContainerView(frame: .zero)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.onHoverChange = { [weak self] hovering in
            Task { @MainActor [weak self] in
                self?.setPanelHovering(hovering)
            }
        }
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        newPanel.contentView = container
        self.panel = newPanel
        self.containerView = container
        self.hostingView = hosting
    }

    private func makeContentView(
        tab: WebBrowserTab,
        expectedCount: Int,
        opensAbove: Bool
    ) -> WebBrowserSourcePickerPanelContent {
        WebBrowserSourcePickerPanelContent(
            tab: tab,
            expectedCount: expectedCount,
            opensAbove: opensAbove,
            renderHub: renderHub,
            onSelect: { [weak self] item in
                tab.selectDetectedSource(id: item.id)
                self?.dismissImmediately()
            }
        )
    }

    private func resolvedPlacement(
        for tab: WebBrowserTab,
        expectedCount: Int
    ) -> (frame: NSRect, opensAbove: Bool) {
        let probe = makeContentView(tab: tab, expectedCount: expectedCount, opensAbove: false)
        let size = probe.preferredPanelSize
        guard let anchorView, let parentWindow = anchorView.window, size.width > 0, size.height > 0 else {
            return (.zero, false)
        }

        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorOnScreen = parentWindow.convertToScreen(anchorInWindow)

        let windowBounds = parentWindow.frame.insetBy(dx: 8, dy: 8)
        let screenBounds = (parentWindow.screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 8, dy: 8) ?? windowBounds

        // Prefer staying within both the window and the visible screen; never push left edge offscreen.
        let maxRight = min(windowBounds.maxX, screenBounds.maxX)
        let minLeft = max(screenBounds.minX, min(windowBounds.minX, maxRight - size.width))
        let maxOriginX = max(screenBounds.minX, min(maxRight - size.width, screenBounds.maxX - size.width))
        var x = anchorOnScreen.maxX - size.width
        x = min(max(x, minLeft), maxOriginX)

        let availableBelow = anchorOnScreen.minY - screenBounds.minY
        let availableAbove = screenBounds.maxY - anchorOnScreen.maxY
        let opensAbove = availableBelow < size.height && availableAbove > availableBelow
        let y: CGFloat
        if opensAbove {
            y = min(anchorOnScreen.maxY, max(screenBounds.minY, screenBounds.maxY - size.height))
        } else {
            y = max(screenBounds.minY, anchorOnScreen.minY - size.height)
        }
        return (NSRect(origin: NSPoint(x: floor(x), y: floor(y)), size: size), opensAbove)
    }

    private func applyPanelFrame(_ panel: SourcePickerPanel, frame: NSRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
    }

    private func setPanelHovering(_ hovering: Bool) {
        isHoveringPanel = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
        } else {
            scheduleCloseIfNotHovered()
        }
    }

    private func scheduleCloseIfNotHovered() {
        closeTask?.cancel()
        closeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hoverCloseDelay)
            guard let self, !Task.isCancelled else { return }
            if !self.isHoveringButton && !self.isHoveringPanel {
                self.dismissImmediately()
            }
        }
    }

    private func installObserversAndMonitors(for parentWindow: NSWindow) {
        removeObserversAndMonitors()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.didResizeNotification,
        ]
        for name in names {
            let obs = center.addObserver(forName: name, object: parentWindow, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.dismissImmediately()
                }
            }
            windowObservers.append(obs)
        }
        let appObs = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissImmediately()
            }
        }
        windowObservers.append(appObs)

        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            var consumeEvent = false
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                if event.type == .keyDown {
                    if event.keyCode == 53 { // Escape
                        self.dismissImmediately()
                        consumeEvent = true
                    }
                    return
                }
                if let panel = self.panel, event.window === panel {
                    return
                }
                if let anchorView = self.anchorView,
                   let anchorWindow = anchorView.window,
                   event.window === anchorWindow {
                    let pt = anchorView.convert(event.locationInWindow, from: nil)
                    if anchorView.bounds.contains(pt) {
                        return
                    }
                }
                self.dismissImmediately()
            }
            return consumeEvent ? nil : event
        }
    }

    private func removeObserversAndMonitors() {
        let center = NotificationCenter.default
        for obs in windowObservers {
            center.removeObserver(obs)
        }
        windowObservers.removeAll()

        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    deinit {
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
    }
}

private final class SourcePickerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class HoverTrackingContainerView: NSView {
    var onHoverChange: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChange?(false)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

private struct SourcePickerAnchorView: NSViewRepresentable {
    let controller: SourcePickerPanelController

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        controller.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        controller.anchorView = nsView
    }
}

// MARK: - Floating Thumbnail Grid Content

private struct WebBrowserSourcePickerPanelContent: View {
    @ObservedObject var tab: WebBrowserTab
    let expectedCount: Int
    let opensAbove: Bool
    let renderHub: SourcePreviewRenderHub
    let onSelect: (WebBrowserDetectedSourceItem) -> Void

    private static let thumbWidth: CGFloat = 132
    private static let thumbHeight: CGFloat = 74
    private static let cardPadding: CGFloat = 5
    private static let footerSpacing: CGFloat = 5
    private static let footerHeight: CGFloat = 14
    private static let gridSpacing: CGFloat = 8
    private static let panelPadding: CGFloat = 10
    private static let headerHeight: CGFloat = 16
    private static let headerSpacing: CGFloat = 8
    private static let topBridgeHeight: CGFloat = 5
    private static let maxVisibleRows: Int = 3

    private static let cardWidth: CGFloat = thumbWidth + cardPadding * 2
    private static let cardHeight: CGFloat = thumbHeight + footerSpacing + footerHeight + cardPadding * 2

    private enum CardSlot: Identifiable {
        case source(WebBrowserDetectedSourceItem)
        case placeholder(index: Int, isActive: Bool)

        var id: String {
            switch self {
            case .source(let item): return "src-\(item.id)"
            case .placeholder(let index, _): return "ph-\(index)"
            }
        }
    }

    private var slots: [CardSlot] {
        if tab.detectedSources.isEmpty {
            let activeIdx = tab.detectedMedia?.activeIndex ?? 0
            return (0..<max(expectedCount, 2)).map { idx in
                .placeholder(index: idx, isActive: idx == activeIdx)
            }
        }
        return tab.detectedSources.map { .source($0) }
    }

    private var itemCount: Int {
        slots.count
    }

    private var columnCount: Int {
        switch itemCount {
        case ...1: return 1
        case 2: return 2
        case 3: return 3
        case 4: return 4
        case 5, 6: return 3
        default: return 4
        }
    }

    private var rowCount: Int {
        max(1, Int(ceil(Double(itemCount) / Double(columnCount))))
    }

    private var visibleRows: Int {
        min(rowCount, Self.maxVisibleRows)
    }

    private var visibleGridHeight: CGFloat {
        CGFloat(visibleRows) * Self.cardHeight + CGFloat(max(0, visibleRows - 1)) * Self.gridSpacing
    }

    var preferredPanelSize: NSSize {
        let gridW = CGFloat(columnCount) * Self.cardWidth + CGFloat(max(0, columnCount - 1)) * Self.gridSpacing
        let totalW = Self.panelPadding * 2 + gridW
        let totalH = Self.topBridgeHeight
            + Self.panelPadding * 2
            + Self.headerHeight
            + Self.headerSpacing
            + visibleGridHeight
        return NSSize(width: ceil(totalW), height: ceil(totalH))
    }

    private var headerTitle: String {
        tab.sourceMode == .canvas ? "DETECTED CANVASES" : "DETECTED MEDIA"
    }

    private var chunkedRows: [[CardSlot]] {
        let all = slots
        let cols = columnCount
        return stride(from: 0, to: all.count, by: cols).map { start in
            Array(all[start..<min(start + cols, all.count)])
        }
    }

    private var headerBadgeText: String {
        let total = max(expectedCount, itemCount)
        return total > itemCount ? "\(itemCount)/\(total)" : "\(total)"
    }

    var body: some View {
        let size = preferredPanelSize
        VStack(spacing: 0) {
            if !opensAbove {
                Color.clear
                    .frame(height: Self.topBridgeHeight)
            }

            VStack(alignment: .leading, spacing: Self.headerSpacing) {
                HStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.4)
                        .foregroundColor(.white.opacity(0.65))
                    Text(headerBadgeText)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundColor(.cyan)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.cyan.opacity(0.16), in: Capsule())
                    Spacer(minLength: 8)
                    Text("Click to select")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.38))
                }
                .frame(height: Self.headerHeight)

                if rowCount > Self.maxVisibleRows {
                    ScrollView(.vertical, showsIndicators: true) {
                        rowsStack
                    }
                    .frame(height: visibleGridHeight)
                } else {
                    rowsStack
                }
            }
            .padding(Self.panelPadding)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(red: 0.09, green: 0.09, blue: 0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )

            if opensAbove {
                Color.clear
                    .frame(height: Self.topBridgeHeight)
            }
        }
        .frame(width: size.width, height: size.height, alignment: opensAbove ? .bottom : .top)
        .contentShape(Rectangle())
        .preferredColorScheme(.dark)
    }

    private var rowsStack: some View {
        VStack(alignment: .leading, spacing: Self.gridSpacing) {
            ForEach(Array(chunkedRows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: Self.gridSpacing) {
                    ForEach(row) { slot in
                        switch slot {
                        case .source(let item):
                            SourceThumbnailCard(
                                tabID: tab.id,
                                activeDeckSourceID: tab.detectedMedia?.activeSourceID ?? 0,
                                expectedAtlasSize: tab.expectedPreviewAtlasPixelSize,
                                item: item,
                                renderHub: renderHub,
                                thumbSize: CGSize(width: Self.thumbWidth, height: Self.thumbHeight),
                                cardPadding: Self.cardPadding,
                                footerSpacing: Self.footerSpacing,
                                footerHeight: Self.footerHeight
                            ) {
                                onSelect(item)
                            }
                        case .placeholder(let index, let isActive):
                            PlaceholderSourceCard(
                                tabID: tab.id,
                                index: index,
                                isActive: isActive,
                                sourceMode: tab.sourceMode,
                                renderHub: renderHub,
                                thumbSize: CGSize(width: Self.thumbWidth, height: Self.thumbHeight),
                                cardPadding: Self.cardPadding,
                                footerSpacing: Self.footerSpacing,
                                footerHeight: Self.footerHeight
                            )
                        }
                    }
                }
            }
        }
    }
}

private struct SourceThumbnailCard: View {
    let tabID: UUID
    let activeDeckSourceID: Int
    let expectedAtlasSize: CGSize
    let item: WebBrowserDetectedSourceItem
    let renderHub: SourcePreviewRenderHub
    let thumbSize: CGSize
    let cardPadding: CGFloat
    let footerSpacing: CGFloat
    let footerHeight: CGFloat
    let action: () -> Void

    @State private var isHovering = false

    private var borderColor: Color {
        if item.isActive { return Color.cyan.opacity(0.9) }
        return isHovering ? Color.white.opacity(0.45) : Color.white.opacity(0.10)
    }

    private var fillColor: Color {
        if item.isActive { return Color.cyan.opacity(isHovering ? 0.18 : 0.12) }
        return isHovering ? Color.white.opacity(0.10) : Color.white.opacity(0.04)
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: footerSpacing) {
                thumbnailBox
                footerRow
                    .frame(height: footerHeight)
            }
            .padding(cardPadding)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: item.isActive ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var thumbnailBox: some View {
        ZStack {
            Color.black

            if item.isCORSBlocked {
                VStack(spacing: 3) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.orange.opacity(0.85))
                    Text("CORS")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.65))
                }
            } else if item.isActive || item.hasFrame {
                SourcePreviewMetalView(
                    hub: renderHub,
                    config: SourcePreviewRenderHub.TileConfig(
                        tabID: tabID,
                        sourceID: item.id,
                        activeDeckSourceID: activeDeckSourceID,
                        isActive: item.isActive,
                        uvRect: item.atlasUVRect,
                        expectedAtlasSize: expectedAtlasSize,
                        hasAtlasFrame: item.hasFrame,
                        isCORSBlocked: item.isCORSBlocked
                    )
                )
                .allowsHitTesting(false)
            } else {
                Image(systemName: item.sourceMode == .canvas ? "sparkles.rectangle.stack" : "film")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundColor(.white.opacity(0.28))
            }
        }
        .frame(width: thumbSize.width, height: thumbSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(alignment: .topLeading) {
            Text("\(item.index + 1)")
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundColor(item.isActive ? .black : .white.opacity(0.92))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(item.isActive ? Color.cyan : Color.black.opacity(0.72))
                )
                .padding(4)
        }
        .overlay(alignment: .topTrailing) {
            if item.isPiP {
                badgePill(text: "PiP", foreground: .white.opacity(0.92))
                    .padding(4)
            } else if item.sourceMode == .video {
                Image(systemName: item.isPlaying ? "play.fill" : "pause.fill")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundColor(item.isPlaying ? .green : .white.opacity(0.65))
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(4)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if item.sourceMode == .video {
                if item.isLiveStream {
                    badgePill(text: "LIVE", foreground: Color(red: 1.0, green: 0.35, blue: 0.35))
                        .padding(4)
                } else if item.duration > 0 {
                    badgePill(text: TimeFormatter.format(seconds: item.duration), foreground: .white.opacity(0.9))
                        .padding(4)
                }
            }
        }
    }

    private var footerRow: some View {
        HStack(spacing: 4) {
            Text(item.resolutionLabel ?? "—")
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundColor(.white.opacity(item.isActive ? 0.92 : 0.65))
                .lineLimit(1)

            Spacer(minLength: 2)

            if item.isActive {
                Text("ACTIVE")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(.cyan)
            } else if item.sourceMode == .video && item.isAudible {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 8.5))
                    .foregroundColor(.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 2)
    }

    private func badgePill(text: String, foreground: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
            .foregroundColor(foreground)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

private struct PlaceholderSourceCard: View {
    let tabID: UUID
    let index: Int
    let isActive: Bool
    let sourceMode: WebBrowserSourceMode
    let renderHub: SourcePreviewRenderHub
    let thumbSize: CGSize
    let cardPadding: CGFloat
    let footerSpacing: CGFloat
    let footerHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: footerSpacing) {
            ZStack {
                Color.black
                if isActive {
                    SourcePreviewMetalView(
                        hub: renderHub,
                        config: SourcePreviewRenderHub.TileConfig(
                            tabID: tabID,
                            sourceID: 0,
                            activeDeckSourceID: 0,
                            isActive: true,
                            uvRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                            expectedAtlasSize: .zero,
                            hasAtlasFrame: false,
                            isCORSBlocked: false
                        )
                    )
                    .allowsHitTesting(false)
                } else {
                    Image(systemName: sourceMode == .canvas ? "sparkles.rectangle.stack" : "film")
                        .font(.system(size: 15))
                        .foregroundColor(.white.opacity(0.22))
                }
            }
            .frame(width: thumbSize.width, height: thumbSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text("\(index + 1)")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundColor(isActive ? .black : .white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isActive ? Color.cyan : Color.black.opacity(0.72))
                    )
                    .padding(4)
            }

            HStack {
                Text(isActive ? "ACTIVE" : "Loading…")
                    .font(.system(size: 9.5, weight: isActive ? .bold : .regular))
                    .foregroundColor(isActive ? .cyan : .white.opacity(0.4))
                Spacer()
            }
            .padding(.horizontal, 2)
            .frame(height: footerHeight)
        }
        .padding(cardPadding)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? Color.cyan.opacity(0.10) : Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isActive ? Color.cyan.opacity(0.7) : Color.white.opacity(0.10), lineWidth: isActive ? 1.5 : 1)
        )
    }
}
