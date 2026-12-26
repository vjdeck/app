import AppKit
import Combine

/// The deck's title row, where media comes in: Play on Load, what is loaded, which also drags the
/// window, then eject, the input menu, Web Browser, More and the close button at the trailing edge.
/// Effects sit with the video controls (`DeckControlsRowView`), and in More.
final class DeckTitleRowView: DeckModelView {
    static let height: CGFloat = 26
    private static let spacing: CGFloat = 6
    /// How far the close dot sits in from the trailing edge, so it doesn't hug the window's corner.
    private static let closeInset: CGFloat = 3

    /// A tool window More lists by name.
    struct ToolWindowEntry {
        let title: String
        let symbol: String
        let show: () -> Void
    }

    /// What the row asks the app to do; the deck fills these in.
    struct Actions {
        var toggleURLImport: () -> Void = {}
        /// The globe button: the deck's routed tab, or a fresh one.
        var showWebBrowser: () -> Void = {}
        /// More → Web Browser: brings the window forward as it is.
        var showWebBrowserWindow: () -> Void = {}
        var newDeck: () -> Void = {}
        var newMiniDeck: () -> Void = {}
        /// The Dual Deck window, listed with the decks.
        var deckWindows: [ToolWindowEntry] = []
        var showPlaylist: () -> Void = {}
        var showEffects: () -> Void = {}
        var showMasterOutput: () -> Void = {}
        var showMasterLayers: () -> Void = {}
        /// BPM Clock, Timecode and the like, in the Open menu's order.
        var toolWindows: [ToolWindowEntry] = []
        var showDashboard: () -> Void = {}
        var showSettings: () -> Void = {}
        var closeWindow: () -> Void = {}
    }

    private let player: PlayerViewModel
    private let updater: AppUpdater
    private var windowDrag = WindowHeaderDrag()
    var actions = Actions()
    /// Whether the URL importer is open; the deck owns the state.
    var isURLImportPresented = false {
        didSet { if isURLImportPresented != oldValue { setNeedsReconcile() } }
    }

    /// Off in the Dual Deck window, which closes as a whole.
    var showsCloseButton = true {
        didSet {
            closeButton.isHidden = !showsCloseButton
            needsLayout = true
        }
    }

    /// Off in the Dual Deck window, which has one for both decks.
    var showsMoreButton = true {
        didSet {
            moreButton.isHidden = !showsMoreButton
            needsLayout = true
        }
    }

    /// On in the Dual Deck window's minimal view: only the title, a little smaller. It has the whole
    /// row, and shows in full under the pointer when it does not fit.
    var showsTitleOnly = false {
        didSet {
            guard showsTitleOnly != oldValue else { return }
            for button in [playOnLoadButton, ejectButton, inputButton] { button.isHidden = showsTitleOnly }
            webBrowserButton.isHidden = showsTitleOnly || !WebBrowserFeature.isEnabled
            titleLabel.font = .systemFont(ofSize: showsTitleOnly ? 11 : 12, weight: .medium)
            titleLabel.allowsExpansionToolTips = showsTitleOnly
            needsLayout = true
        }
    }

    let playOnLoadButton: DeckPlayOnLoadButton
    let titleLabel = DeckWindowDragLabel()
    let ejectButton = DeckEjectButton()
    let inputButton: DeckInputMenuButton
    let webBrowserButton = ToolbarControlButton(symbol: "globe")
    let moreButton = DeckMoreMenuButton()
    let closeButton = DeckWindowCloseButton()

    init(player: PlayerViewModel, servers: AnyPublisher<[SyphonServerInfo], Never>, updater: AppUpdater) {
        self.player = player
        self.updater = updater
        inputButton = DeckInputMenuButton(player: player)
        playOnLoadButton = DeckPlayOnLoadButton(player: player, pointSize: 12, size: NSSize(width: 20, height: 22))
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))

        ejectButton.onPress = { [weak player] in
            guard let player else { return }
            if player.syphonInputActive { player.disconnectSyphonInput() }
            if player.browserInputActive { player.disconnectBrowserInput() }
            player.unloadVideo()
        }
        inputButton.toggleURLImport = { [weak self] in self?.actions.toggleURLImport() }
        webBrowserButton.onPress = { [weak self] in self?.actions.showWebBrowser() }
        webBrowserButton.isHidden = !WebBrowserFeature.isEnabled
        moreButton.updater = updater
        moreButton.actions = { [weak self] in self?.actions ?? Actions() }
        moreButton.hasEffects = { [weak player] in player?.isFXDisabled != true }
        closeButton.button.target = self
        closeButton.button.action = #selector(closeWindow)

        for view in [playOnLoadButton, titleLabel, ejectButton, inputButton, webBrowserButton, moreButton, closeButton] as [NSView] {
            addSubview(view)
        }

        servers
            .sink { [weak self] servers in
                self?.inputButton.servers = servers
            }
            .store(in: &subscriptions)
        observe(player.$videoTitle)
        observe(player.$syphonInputActive)
        observe(player.$syphonInputServerName)
        observe(player.$browserInputActive)
        observe(player.$browserInputTitle)
        observe(player.$isVideoLoaded)
        observe(player.$isOpeningFile)
        observe(player.$isMediaLoadLocked)
        observe(player.$playbackState)
        observe(player.$webVideoDownloadState)
        observe(player.$syphonInstanceNumber)
        observe(updater.$availableRelease)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func closeWindow() { actions.closeWindow() }

    override func reconcile() {
        super.reconcile()
        let title: String
        if player.syphonInputActive {
            title = "[Syphon] \(player.syphonInputServerName ?? "")"
        } else if player.browserInputActive {
            title = "[Browser] \(player.browserInputTitle)"
        } else {
            title = player.videoTitle
        }
        if titleLabel.stringValue != title {
            titleLabel.stringValue = title
            needsLayout = true
        }

        let blocked = player.isMediaChangeBlocked
        ejectButton.isEnabled = (player.isVideoLoaded || player.isOpeningFile
            || player.syphonInputActive || player.browserInputActive) && !blocked
        ejectButton.toolTip = blocked ? "Pause playback or unlock to eject" : "Eject media"

        inputButton.isURLImportPresented = isURLImportPresented
        inputButton.update()

        let browserActive = player.browserInputActive
        webBrowserButton.isActive = browserActive
        webBrowserButton.toolTip = browserActive ? "Show Connected Web Browser Tab" : "Open Web Browser in New Tab"

        moreButton.hasUpdate = updater.availableVersion != nil
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        guard !showsTitleOnly else {
            let size = titleLabel.textSize
            return placeLabel(titleLabel, textRect: NSRect(x: 0, y: (height - size.height) / 2,
                                                           width: min(size.width, bounds.width), height: size.height))
        }
        var x = bounds.width
        func placeTrailing(_ view: NSView, size: NSSize) {
            x -= size.width
            view.setFrame(shape: NSRect(x: x, y: ((height - size.height) / 2).rounded(), width: size.width, height: size.height))
        }
        if showsCloseButton {
            x -= Self.closeInset
            placeTrailing(closeButton, size: DeckWindowCloseButton.size)
            x -= Self.spacing
        }
        // Borderless toolbar buttons, spaced as in the Web Browser's toolbar: none of them can be mapped.
        for (index, button) in [moreButton, webBrowserButton, inputButton, ejectButton].filter({ !$0.isHidden }).enumerated() {
            if index > 0 { x -= ToolbarButtonLook.spacing }
            placeTrailing(button, size: ToolbarControlButton.size)
        }
        x -= Self.spacing

        // The title takes what is left after a spacer, truncating in the middle.
        let button = playOnLoadButton.size
        playOnLoadButton.setFrame(shape: NSRect(x: 0, y: ((height - button.height) / 2).rounded(),
                                                width: button.width, height: button.height))
        let titleX = button.width + DeckPlayOnLoadButton.titleGap
        let available = max(0, x - titleX - 8 - Self.spacing)
        let size = titleLabel.textSize
        let width = min(size.width, available)
        placeLabel(titleLabel, textRect: NSRect(x: titleX, y: (height - size.height) / 2, width: width, height: size.height))
    }
}

// MARK: - Window Dragging

extension DeckTitleRowView {
    /// The row's free space and the title move the window as the title bar does, snapping
    /// it as every window's header does, and a double-click runs the title-bar action.
    /// Like the title bar, the row takes the first click on an inactive window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        windowDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        _ = windowDrag.mouseDragged(with: event, in: window)
    }

    override func mouseUp(with event: NSEvent) {
        _ = windowDrag.mouseUp()
    }
}

// MARK: - Title

/// The deck's title. Dragging it moves the window: the row beneath it does that.
final class DeckWindowDragLabel: NSTextField {
    convenience init() {
        self.init(labelWithString: "")
        font = .systemFont(ofSize: 12, weight: .medium)
        textColor = .white.withAlphaComponent(0.7)
        lineBreakMode = .byTruncatingMiddle
        cell?.truncatesLastVisibleLine = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    override func mouseDown(with event: NSEvent) {
        nextResponder?.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        nextResponder?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        nextResponder?.mouseUp(with: event)
    }

    override var mouseDownCanMoveWindow: Bool { true }
}

// MARK: - Buttons

/// Play on Load, before the title: while it is on, a video opened on the deck plays right away.
/// It can't be mapped, so it is a borderless toolbar button: dim while off, cyan while on.
final class DeckPlayOnLoadButton: ToolbarControlButton {
    /// From the button to the title after it.
    static let titleGap: CGFloat = 4
    private var subscription: AnyCancellable?

    init(player: PlayerViewModel, pointSize: CGFloat, size: NSSize) {
        super.init(symbol: "bolt.fill", pointSize: pointSize, weight: .medium, size: size)
        restingTint = .white.withAlphaComponent(0.4)
        cornerRadius = 5
        onPress = { [weak player] in player?.togglePlaysOnLoad() }
        // `$playsOnLoad` sends the new value, so no next-turn read.
        subscription = player.$playsOnLoad.sink { [weak self] isOn in
            self?.isActive = isOn
            self?.toolTip = isOn ? "Play on Load is on: videos play as soon as they open"
                : "Play on Load: play videos as soon as they open"
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Ejects what the deck holds: a file, a Syphon input or a Web Browser tab.
final class DeckEjectButton: ToolbarControlButton {
    init(pointSize: CGFloat = 11, size: NSSize = ToolbarControlButton.size) {
        super.init(symbol: "eject", pointSize: pointSize, weight: .medium, size: size)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Opens files, online video URLs and live Syphon inputs from a menu. It lights cyan while
/// the deck shows a live input or the URL importer, and shows a web video's download progress.
final class DeckInputMenuButton: ToolbarControlButton {
    private let player: PlayerViewModel
    var servers: [SyphonServerInfo] = []
    var isURLImportPresented = false
    var toggleURLImport: () -> Void = {}
    private let progressTrack = CALayer()
    private let progressFill = CALayer()
    /// nil when idle; a fraction for determinate downloads, -1 for indeterminate work.
    private(set) var loadProgress: Double?

    init(player: PlayerViewModel) {
        self.player = player
        super.init(symbol: "folder")
        wantsLayer = true
        toolTip = "Open File, URL or Syphon"
        progressTrack.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
        progressFill.backgroundColor = NSColor.systemCyan.cgColor
        for layer in [progressTrack, progressFill] {
            layer.cornerRadius = 1
            layer.isHidden = true
            self.layer?.addSublayer(layer)
        }
        progressTrack.actions = ["hidden": NSNull(), "position": NSNull(), "bounds": NSNull()]
        progressFill.actions = ["hidden": NSNull(), "position": NSNull(), "opacity": NSNull()]
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update() {
        switch player.webVideoDownloadState {
        case .downloading(let progress) where progress.fractionCompleted != nil:
            loadProgress = min(max(progress.fractionCompleted ?? 0, 0), 1)
        case .validating, .downloading, .processing:
            loadProgress = -1
        case .idle, .failed:
            loadProgress = nil
        }
        isActive = player.syphonInputActive || player.browserInputActive || isURLImportPresented
            || loadProgress != nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let loadProgress else {
            progressTrack.isHidden = true
            progressFill.isHidden = true
            return
        }
        let shape = shapeRect
        let inset: CGFloat = 4
        let width = shape.width - inset * 2
        // The button is flipped: the bar's middle sits 3 points above its bottom edge.
        let y = shape.maxY - 3 - 1
        progressTrack.isHidden = false
        progressFill.isHidden = false
        progressTrack.frame = CGRect(x: shape.minX + inset, y: y, width: width, height: 2)
        // Validating and processing have no fraction: a dimmed full bar.
        let fraction = loadProgress >= 0 ? loadProgress : 1
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.2)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        progressFill.frame = CGRect(x: shape.minX + inset, y: y, width: width * fraction, height: 2)
        CATransaction.commit()
        progressFill.opacity = loadProgress >= 0 ? 1 : 0.45
    }

    // MARK: Menu

    override func pressed() {
        popUp(menuForPopUp(), at: NSPoint(x: shapeRect.minX, y: shapeRect.maxY + 4))
    }

    /// Other decks' and other apps' Syphon servers: this deck's own output and Master are left out.
    var visibleServers: [SyphonServerInfo] {
        let ownApp = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "VJDeck"
        let ownName = player.syphonFullName
        return servers.filter { server in
            guard server.appName == ownApp else { return true }
            return server.serverName != ownName && server.serverName != "Master"
        }
    }

    func menuForPopUp() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let openFile = item("Open File…", symbol: "doc", action: #selector(openFile))
        openFile.keyEquivalent = "o"
        openFile.keyEquivalentModifierMask = .command
        menu.addItem(openFile)
        menu.addItem(item("Open URL…", symbol: "link", action: #selector(openURL)))
        if player.browserInputActive {
            menu.addItem(item("Disconnect Web Browser", symbol: "globe", action: #selector(disconnectBrowser)))
        }
        menu.addItem(.separator())

        let syphon = NSMenu()
        syphon.autoenablesItems = false
        let servers = visibleServers
        if servers.isEmpty {
            let empty = NSMenuItem(title: "No Syphon servers", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            syphon.addItem(empty)
        }
        let connectedID = player.syphonInputActive ? player.syphonInputServerUUID : nil
        for server in servers {
            let entry = item(server.displayName, symbol: nil, action: #selector(toggleServer(_:)))
            entry.representedObject = server
            if server.id == connectedID {
                entry.image = SymbolImageCache.image("checkmark", pointSize: 13)
            }
            syphon.addItem(entry)
        }
        if player.syphonInputActive {
            syphon.addItem(.separator())
            syphon.addItem(item("Disconnect", symbol: nil, action: #selector(disconnectSyphon)))
        }
        let syphonItem = NSMenuItem(title: "Syphon", action: nil, keyEquivalent: "")
        syphonItem.image = NSImage(named: "SyphonIcon")
        syphonItem.submenu = syphon
        menu.addItem(syphonItem)
        return menu
    }

    private func item(_ title: String, symbol: String?, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    /// ⌘O opens a file while the deck's window is key, as the menu's item says.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, Self.isOpenFileShortcut(event) else {
            return super.performKeyEquivalent(with: event)
        }
        openFile()
        return true
    }

    /// ⌘O with Caps Lock on or off. A non-Latin input source (Korean 2-Set types `ㅐ`) matches by the O key;
    /// Latin layouts match by the character, so a layout that moves O keeps its own key.
    static func isOpenFileShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard event.type == .keyDown, modifiers == .command else { return false }
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if typed == "o" { return true }
        return !typed.unicodeScalars.contains { $0.isASCII } && event.keyCode == 0x1F
    }

    @objc private func openFile() { player.openFile() }
    @objc private func openURL() { toggleURLImport() }
    @objc private func disconnectBrowser() { player.disconnectBrowserInput() }
    @objc private func disconnectSyphon() { player.disconnectSyphonInput() }

    @objc private func toggleServer(_ sender: NSMenuItem) {
        guard let server = sender.representedObject as? SyphonServerInfo else { return }
        if player.syphonInputActive, player.syphonInputServerUUID == server.id {
            player.disconnectSyphonInput()
        } else {
            player.connectSyphonInput(server)
        }
    }
}

/// The "⋮" menu: software update, everything in the menu bar's Open menu, and Settings. A red dot
/// marks an update.
final class DeckMoreMenuButton: ToolbarControlButton {
    var updater: AppUpdater?
    var actions: () -> DeckTitleRowView.Actions = { DeckTitleRowView.Actions() }
    /// Whether it lists Effects: not while FX is disabled.
    var hasEffects: () -> Bool = { true }
    private let badge = CALayer()
    var hasUpdate = false {
        didSet { badge.isHidden = !hasUpdate }
    }

    init(size: NSSize = ToolbarControlButton.size) {
        // A vertical "⋮" like the Web Browser's, a point smaller to suit the deck's row. SF Symbols
        // has no vertical ellipsis, so it turns the horizontal one.
        super.init(symbol: "ellipsis", weight: .bold, size: size)
        rotatesSymbolQuarterTurn = true
        toolTip = "More"
        wantsLayer = true
        layer?.masksToBounds = false
        badge.backgroundColor = NSColor.systemRed.cgColor
        badge.cornerRadius = 3.5
        badge.isHidden = true
        badge.actions = ["hidden": NSNull(), "position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(badge)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        // Beside the top dot: with no border there is no corner to sit on.
        let shape = shapeRect
        badge.frame = CGRect(x: (shape.midX + 2).rounded(), y: (shape.midY - 9).rounded(), width: 7, height: 7)
    }

    override func pressed() {
        popUp(menuForPopUp(), at: NSPoint(x: shapeRect.minX, y: shapeRect.maxY + 4))
    }

    func menuForPopUp() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let updater, let version = updater.availableVersion {
            if updater.readyVersion != nil {
                menu.addItem(item("Restart to Update (\(version))", symbol: "arrow.down.circle") { updater.restartToUpdate() })
            } else if updater.isDownloading {
                // The download installs itself; nothing to do until it finishes.
                let downloading = item("Downloading \(version)…", symbol: "arrow.down.circle") {}
                downloading.isEnabled = false
                menu.addItem(downloading)
            } else {
                menu.addItem(item("Download \(version)…", symbol: "arrow.down.circle") { updater.openDownloadPage() })
                // Why it isn't installing itself, e.g. VJDeck is not in Applications.
                if let message = updater.updateMessage {
                    let note = NSMenuItem(title: message, action: nil, keyEquivalent: "")
                    note.isEnabled = false
                    menu.addItem(note)
                }
            }
            menu.addItem(.separator())
        }
        let actions = actions()
        menu.addItem(.sectionHeader(title: "Decks"))
        menu.addItem(item("New Deck", symbol: "plus.rectangle", perform: actions.newDeck))
        menu.addItem(item("New Mini Deck", symbol: "plus.rectangle.on.rectangle", perform: actions.newMiniDeck))
        for window in actions.deckWindows {
            menu.addItem(item(window.title, symbol: window.symbol, perform: window.show))
        }
        menu.addItem(.sectionHeader(title: "Media"))
        menu.addItem(item("Playlist", symbol: "list.bullet", perform: actions.showPlaylist))
        if WebBrowserFeature.isEnabled {
            menu.addItem(item("Web Browser", symbol: "globe", perform: actions.showWebBrowserWindow))
        }
        menu.addItem(.sectionHeader(title: "Output"))
        if hasEffects() {
            menu.addItem(item("Effects", symbol: "slider.horizontal.3", perform: actions.showEffects))
        }
        menu.addItem(item("Master Output", symbol: "tv", perform: actions.showMasterOutput))
        menu.addItem(item("Layers", symbol: "square.3.layers.3d", perform: actions.showMasterLayers))
        menu.addItem(.sectionHeader(title: "Control"))
        for window in actions.toolWindows {
            menu.addItem(item(window.title, symbol: window.symbol, perform: window.show))
        }
        menu.addItem(item("Dashboard", symbol: "dial.medium", perform: actions.showDashboard))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", symbol: "gearshape", perform: actions.showSettings))
        return menu
    }

    private func item(_ title: String, symbol: String, perform: @escaping () -> Void) -> NSMenuItem {
        let item = DeckClosureMenuItem(title: title, perform: perform)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }
}

/// A menu item that runs a closure.
final class DeckClosureMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(title: String, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func run() { perform() }
}

/// The system's close button, in the row's trailing corner: it looks and dims as the title
/// bar's does. The button shows its × only while the pointer is over its group. It asks the
/// nearest superview that answers AppKit's private `_mouseInGroup:`, which otherwise is the
/// title bar's frame, and rereads it on the private `mouseEnteredOrExited`; this view holds
/// the button and does both for it alone. Without them the × never changes.
final class DeckWindowCloseButton: NSView {
    static let size = NSSize(width: 14, height: 14)
    static let mouseEnteredOrExited = NSSelectorFromString("mouseEnteredOrExited")

    let button = NSWindow.standardWindowButton(.closeButton, for: [.titled, .closable]) ?? {
        // Only if AppKit ever stops making one: a plain red × in its place.
        let button = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil) ?? NSImage(),
                              target: nil, action: nil)
        button.isBordered = false
        button.contentTintColor = .systemRed
        return button
    }()

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        button.frame = bounds
        button.autoresizingMask = [.width, .height]
        addSubview(button)
        // As over the title bar's buttons, in an inactive window too.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseEntered(with event: NSEvent) { pointerMoved() }
    override func mouseExited(with event: NSEvent) { pointerMoved() }

    private func pointerMoved() {
        if button.responds(to: Self.mouseEnteredOrExited) {
            button.perform(Self.mouseEnteredOrExited)
        } else {
            button.needsDisplay = true
        }
    }

    /// Read from the pointer itself, not from entered and exited events, which a window
    /// minimized or moved under a still pointer never gets: the button asks again whenever
    /// it redraws, as it does when the window's key state changes.
    @objc(_mouseInGroup:) func mouseInGroup(_ button: NSButton) -> Bool {
        guard let window else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }
}
