import AppKit
import Combine

/// The Dual Deck window's content: Master Output's decks A and B in one panel, laid out as the top
/// of a DJ program. Its deck pickers and crossfader are Master Output's own, so the two windows
/// always agree. A deck shown here is not shown in its own window: its views move over
/// (`DualDeckGuest`), and go back when another deck takes its place or the window closes.
///
/// Its minimal view (`isMinimal`) is a thin strip: the waveforms, and all there is room for in the header.
final class DualDeckWindowView: HeaderMovedWindowView {
    nonisolated static let title = "Dual Deck"

    enum Side: CaseIterable { case a, b }

    /// One side: the deck there and what this window adds to it.
    @MainActor
    private final class Place {
        let color: NSColor
        let tag = NSView()
        let tagLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 12, weight: .heavy), color: .black)
        let nameLabel: DeckPassiveLabel
        /// In the minimal view, where the tag is the deck picker.
        let tagArrows = NSImageView()
        let popUp = NSPopUpButton()
        /// Where the waveform and the video would be, while no deck is there.
        let emptyStrip = NSView()
        let emptyVideo = NSView()
        let emptyLabel = DeckPassiveLabel(font: .systemFont(ofSize: 11, weight: .medium),
                                          color: .white.withAlphaComponent(0.45))
        /// Around the waveform and the panel a file dragged over the window would go to.
        let dropOutlines = [0, 1].map { _ in
            DeckPanelBackgroundView(cornerRadius: 6, fill: .clear, border: .clear)
        }
        var guest: (any DualDeckGuest)?
        var numbers: DualDeckNumbersView?
        var hotCues: DeckHotCueRowView?
        var stillImage: AnyCancellable?
        /// What the minimal view's row makes room for.
        var rowContent: AnyCancellable?
        var mappingMode: AnyCancellable?

        init(name: String, color: NSColor) {
            self.color = color
            nameLabel = DeckPassiveLabel(name, font: .monospacedSystemFont(ofSize: 11, weight: .bold), color: color)
        }
    }

    private let master: MasterOutputViewModel
    private let updater: AppUpdater
    /// Master Output's inputs, for the crossfader.
    private let masterMIDI: MIDIViewModel
    /// The open deck with a number.
    private let deck: (Int) -> (any DualDeckGuest)?
    /// Every deck there can be: choosing one that is not open opens it.
    private let deckNumbers: ClosedRange<Int>
    private let openDeck: (Int) -> Void
    private let places: [Side: Place] = [
        .a: Place(name: "A", color: .systemOrange),
        .b: Place(name: "B", color: .systemCyan),
    ]
    private let titleLabel = NSTextField(labelWithString: DualDeckWindowView.title)
    private let headerBackground = NSView()
    private let headerHairline = NSView()
    private static let toolSize = NSSize(width: ToolbarButtonLook.width, height: WindowChrome.headerControlHeight)
    let zoomOutButton = ToolbarControlButton(symbol: "minus", pointSize: 11, weight: .medium, size: toolSize)
    let zoomInButton = ToolbarControlButton(symbol: "plus", pointSize: 11, weight: .medium, size: toolSize)
    /// Changes between the full and the minimal view.
    let viewButton = ToolbarControlButton(symbol: nil, size: toolSize)
    private(set) var isMinimal = false
    /// The window's one More menu, instead of one per deck.
    let moreButton = DeckMoreMenuButton(size: toolSize)
    /// The window's one input mapping button: for both decks and the crossfader.
    let mappingButton = ToolbarControlButton(symbol: "link", size: toolSize)
    /// Unfolds the hot cues and the crossfader: one for both decks too.
    let rowButton = DeckHotCueDisclosureButton(
        size: toolSize, showHelp: "Show the hot cues and the crossfader",
        hideHelp: "Hide the hot cues and the crossfader. Their mapped controls remain active."
    )
    let crossfader: MasterFaderView
    /// The hot cues and the crossfader, folded away until `rowButton` shows them.
    let row = DualDeckRowView()
    private let resizer = DeckHotCueWindowResizer { window, rowHeight in
        let size = (window.contentView as? DualDeckWindowView)?.minimumSize ?? DualDeckLayout.minimumSize
        return NSSize(width: size.width, height: size.height + rowHeight)
    }
    private let presentation = HotCuePresentation()
    /// Held by the resizer while the row unfolds.
    private var panelHeight: CGFloat?

    /// Whether the window is open: closed, it gives its decks back.
    private(set) var isActive = false
    /// The decks that came in and went out: their own windows hide and show.
    var onDecksChange: (_ arrived: [any DualDeckGuest], _ left: [any DualDeckGuest]) -> Void = { _, _ in }
    private var dropSide: Side? {
        didSet { if dropSide != oldValue { needsLayout = true } }
    }

    init(master: MasterOutputViewModel, masterMIDI: MIDIViewModel, deckNumbers: ClosedRange<Int>,
         deck: @escaping (Int) -> (any DualDeckGuest)?, openDeck: @escaping (Int) -> Void,
         updater: AppUpdater, moreActions: DeckTitleRowView.Actions) {
        self.master = master
        self.updater = updater
        self.masterMIDI = masterMIDI
        self.deck = deck
        self.deckNumbers = deckNumbers
        self.openDeck = openDeck
        crossfader = MasterFaderView(kind: .crossfade, viewModel: master, midi: masterMIDI)
        super.init(frame: NSRect(origin: .zero, size: DualDeckLayout.defaultSize))
        wantsLayer = true
        layer?.backgroundColor = DeckLayout.background.cgColor
        headerBackground.wantsLayer = true
        headerBackground.layer?.backgroundColor = FXLook.background.cgColor
        headerHairline.wantsLayer = true
        headerHairline.layer?.backgroundColor = FXLook.hairline.cgColor
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)
        zoomOutButton.toolTip = "Zoom both waveforms out"
        zoomOutButton.onPress = { [weak self] in self?.zoom(steps: 1) }
        zoomInButton.toolTip = "Zoom both waveforms in"
        zoomInButton.onPress = { [weak self] in self?.zoom(steps: -1) }
        viewButton.onPress = { [weak self] in self?.changeView() }
        moreButton.updater = updater
        moreButton.actions = { moreActions }
        moreButton.hasEffects = { [weak master] in master?.isFXDisabled != true }
        mappingButton.activeColor = .systemOrange
        mappingButton.toolTip = InputMappingButton.defaultHelp
        mappingButton.onPress = { [weak self] in self?.toggleMapping() }
        rowButton.onPress = { [weak self] in
            guard let self else { return }
            self.setRowShown(!self.row.isExpanded)
            DualDeckViewMode.showsRow = self.row.isExpanded
        }
        for view in [resizer, headerBackground, headerHairline, titleLabel, rowButton, zoomOutButton, zoomInButton,
                     viewButton, moreButton, mappingButton, row] {
            addSubview(view)
        }
        row.addSubview(crossfader)
        resizer.onPanelHeightChange = { [weak self] height in
            self?.panelHeight = height
            self?.needsLayout = true
        }
        resizer.onRevealHeightChange = { [weak self] height in
            guard let self else { return }
            self.presentation.reveal(to: height)
            self.rowButton.progress = self.presentation.progress
            self.needsLayout = true
        }

        for side in Side.allCases {
            let place = place(side)
            for (view, color, radius) in [(place.tag, place.color, CGFloat(4)),
                                          (place.emptyStrip, DeckWaveformStripView.background, 4),
                                          (place.emptyVideo, .black, 4)] {
                view.wantsLayer = true
                view.layer?.backgroundColor = color.cgColor
                view.layer?.cornerRadius = radius
            }
            place.tag.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            place.tag.addSubview(place.tagLabel)
            place.tagArrows.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
            place.tagArrows.contentTintColor = .black
            place.tagArrows.isHidden = true
            place.tag.addSubview(place.tagArrows)
            place.popUp.refusesFirstResponder = true
            place.popUp.autoenablesItems = false
            place.popUp.toolTip = "The deck on this side, which is Master Output's \(place.nameLabel.stringValue)"
            place.popUp.target = self
            place.popUp.action = #selector(chooseDeck(_:))
            for view in [place.tag, place.emptyStrip, place.emptyVideo, place.emptyLabel, place.nameLabel, place.popUp] {
                addSubview(view)
            }
        }

        registerForDraggedTypes(NSPasteboard.deckMediaTypes)
        observe(master.$deckA)
        observe(master.$deckB)
        observe(masterMIDI.mappingModeChanges)
        observe(updater.$availableRelease)
        setMinimal(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func place(_ side: Side) -> Place { places[side]! }

    /// The deck on a side, if one is there.
    func guest(on side: Side) -> (any DualDeckGuest)? { place(side).guest }
    func popUp(for side: Side) -> NSPopUpButton { place(side).popUp }
    func numbers(for side: Side) -> DualDeckNumbersView? { place(side).numbers }
    func hotCues(for side: Side) -> DeckHotCueRowView? { place(side).hotCues }
    func emptyText(on side: Side) -> String { place(side).emptyLabel.isHidden ? "" : place(side).emptyLabel.stringValue }

    // MARK: Decks

    /// Opening the window takes in A and B, closing it gives them back.
    func setActive(_ active: Bool) {
        isActive = active
        reconcile()
    }

    override func reconcile() {
        super.reconcile()
        updateDecks()
        moreButton.hasUpdate = updater.availableVersion != nil
        // Ended for one of them, by another window's button or a deck closing, it ends for all. It ends
        // with the window too, also when no deck was there to leave.
        if mappingButton.isActive, !isActive || !mappingHandlers.allSatisfy(\.isMappingMode) { endMapping() }
        for side in Side.allCases {
            let place = place(side)
            let number = side == .a ? master.deckA : master.deckB
            place.popUp.showMasterDeck(number, available: Array(deckNumbers))
            // A deck is on one side only.
            let other = side == .a ? master.deckB : master.deckA
            for item in place.popUp.itemArray { item.isEnabled = item.tag != other }
            place.tagLabel.stringValue = place.guest == nil ? place.nameLabel.stringValue : number.map(String.init) ?? ""
            for view in [place.emptyStrip, place.emptyVideo, place.emptyLabel] { view.isHidden = place.guest != nil }
            let picker = isMinimal ? "at the left" : "above"
            place.emptyLabel.stringValue = if let number, side == .b, number == master.deckA {
                "Deck \(number) is on A. Choose another deck for B \(picker)."
            } else {
                "No deck. Choose one for \(place.nameLabel.stringValue) \(picker)."
            }
        }
        updateZoomButtons()
        needsLayout = true
    }

    private func updateDecks() {
        let deckA = isActive ? master.deckA : nil
        // A deck's views can be in one place only.
        let deckB = isActive && master.deckB != master.deckA ? master.deckB : nil
        let wanted: [Side: any DualDeckGuest] = [.a: deckA.flatMap(deck), .b: deckB.flatMap(deck)].compactMapValues { $0 }
        let before = Side.allCases.compactMap { place($0).guest }
        // Both sides let go first: a deck may change sides.
        for side in Side.allCases where place(side).guest !== wanted[side] { release(side) }
        for side in Side.allCases {
            if let guest = wanted[side], place(side).guest == nil { take(guest, on: side) }
        }
        let after = Side.allCases.compactMap { place($0).guest }
        let arrived = after.filter { guest in !before.contains { $0 === guest } }
        let left = before.filter { guest in !after.contains { $0 === guest } }
        guard !arrived.isEmpty || !left.isEmpty else { return }
        if mappingButton.isActive {
            endMapping(of: left.map(\.midi))
            if isActive, masterMIDI.isMappingMode { startMapping() } else { endMapping() }
        } else {
            // Turned on in the deck's own window, whose button is hidden here.
            endMapping(of: arrived.map(\.midi))
        }
        onDecksChange(arrived, left)
    }

    private func take(_ guest: any DualDeckGuest, on side: Side) {
        let place = place(side)
        place.guest = guest
        guest.lendParts(to: self)
        guest.parts.setMinimal(isMinimal)
        // One zoom for both, so equal tempos have equally spaced beats.
        if let other = self.guest(on: side == .a ? .b : .a) {
            guest.parts.waveformStrip.show(seconds: other.parts.waveformStrip.visibleSeconds)
        }
        let numbers = DualDeckNumbersView(player: guest.player, rateFader: guest.parts.rateFader, isMirrored: side == .b)
        let hotCues = DeckHotCueRowView(player: guest.player, midi: guest.midi)
        numbers.isMinimal = isMinimal
        numbers.onTimesWidthChange = { [weak self] in
            if self?.isMinimal == true { self?.needsLayout = true }
        }
        // Only SHIFT before the pads: their colors say what they are.
        hotCues.labelWidth = DeckHotCueShiftButton.size.width
        addSubview(numbers, positioned: .below, relativeTo: guest.parts.controlsRow)
        row.addSubview(hotCues)
        place.numbers = numbers
        place.hotCues = hotCues
        // A still image has no timeline to show numbers of.
        place.stillImage = guest.player.$isStillImage.removeDuplicates().sink { [weak numbers] in numbers?.isHidden = $0 }
        place.rowContent = guest.player.$isStillImage.combineLatest(guest.player.$isPDF, guest.player.$pdfPageCount)
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] _ in self?.setNeedsReconcile() }
        place.mappingMode = guest.midi.mappingModeChanges.sink { [weak self] _ in self?.setNeedsReconcile() }
    }

    private func release(_ side: Side) {
        let place = place(side)
        guard let guest = place.guest else { return }
        place.guest = nil
        place.stillImage = nil
        place.rowContent = nil
        place.mappingMode = nil
        place.numbers?.removeFromSuperview()
        place.numbers = nil
        place.hotCues?.removeFromSuperview()
        place.hotCues = nil
        guest.takeBackParts()
    }

    @objc private func chooseDeck(_ popUp: NSPopUpButton) {
        let number = popUp.selectedTag() == 0 ? nil : popUp.selectedTag()
        let isA = popUp === place(.a).popUp
        if let number, deck(number) == nil { openDeck(number) }
        if number == nil || (number.flatMap(deck) != nil && number != (isA ? master.deckB : master.deckA)) {
            if isA { master.setDeckA(number) } else { master.setDeckB(number) }
        }
        // Right away: a deck just opened has no window on screen until it is here.
        reconcile()
    }

    private func zoom(steps: Int) {
        for side in Side.allCases { place(side).guest?.parts.waveformStrip.changeZoom(steps: steps) }
    }

    /// The minimal view has them on the first waveform there is, as a deck window does. A web video
    /// without one has its speed controls there.
    private func updateZoomButtons() {
        let guests = Side.allCases.compactMap { guest(on: $0) }
        let first = guests.first { !$0.player.isStillImage && !$0.parts.waveformStrip.showsWebSpeedPad }
        for guest in guests {
            let strip = guest.parts.waveformStrip
            strip.showsZoomButtons = isMinimal && guest === first
            strip.onChangeZoom = { [weak self] in self?.zoom(steps: $0) }
            strip.onSpeedPadChange = { [weak self] in self?.updateZoomButtons() }
        }
    }

    // MARK: Full and minimal view

    var minimumSize: NSSize { isMinimal ? DualDeckLayout.minimalMinimumSize : DualDeckLayout.minimumSize }

    /// Shows the other view, at the height the window last had with it: the top edge stays.
    private func changeView() {
        guard let window else { return }
        setRowShown(false, animated: false)
        DualDeckViewMode.keep(height: window.frame.height, minimal: isMinimal)
        setMinimal(!isMinimal)
        DualDeckViewMode.isMinimal = isMinimal
        let usual = isMinimal ? DualDeckLayout.minimalDefaultHeight : DualDeckLayout.defaultSize.height
        var frame = window.frame
        frame.size.height = max(minimumSize.height, DualDeckViewMode.height(minimal: isMinimal) ?? usual)
        frame.origin.y = window.frame.maxY - frame.height
        if let visible = window.screen?.visibleFrame {
            frame.size.height = min(frame.height, max(minimumSize.height, visible.height))
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        window.setFrame(frame, display: true)
        showSavedRow()
    }

    /// Lays the window out for one view, but leaves its size as it is.
    func setMinimal(_ minimal: Bool) {
        isMinimal = minimal
        if minimal { setRowShown(false, animated: false) }
        for view in [titleLabel, headerHairline, rowButton, zoomOutButton, zoomInButton] { view.isHidden = minimal }
        viewButton.isActive = minimal
        viewButton.setSymbol(minimal ? "rectangle.expand.vertical" : "rectangle.compress.vertical", pointSize: 13, weight: .regular)
        viewButton.toolTip = minimal ? "Show everything" : "Show a thin strip: the waveforms and the main controls"
        for side in Side.allCases {
            let place = place(side)
            place.nameLabel.isHidden = minimal
            place.tagArrows.isHidden = !minimal
            // Over the tag it only takes the clicks.
            place.popUp.alphaValue = minimal ? 0 : 1
            place.numbers?.isMinimal = minimal
            place.guest?.parts.setMinimal(minimal)
        }
        window?.minSize = minimumSize
        reconcile()
    }

    // MARK: Hot cues and crossfader

    /// Unfolds or folds the row: the window grows or shrinks by it.
    func setRowShown(_ shown: Bool, animated: Bool = true) {
        row.isExpanded = shown
        rowButton.isExpanded = shown
        resizer.setExpanded(shown, animated: animated)
        needsLayout = true
        // Folding the row lets go of SHIFT, which only the row shows, and of the crossfader, which a
        // closed window may not tell that the mouse is up.
        if !shown {
            crossfader.endEditing()
            for side in Side.allCases { guest(on: side)?.midi.setLocalHotCueShiftHeld(false) }
        }
    }

    /// Unfolds the row in the full view if the user left it so. The window has its folded size.
    func showSavedRow() {
        if !isMinimal, DualDeckViewMode.showsRow { setRowShown(true, animated: false) }
    }

    // MARK: Input mapping

    private var mappingHandlers: [MIDIViewModel] {
        [masterMIDI] + Side.allCases.compactMap { place($0).guest?.midi }
    }

    private func toggleMapping() {
        if mappingButton.isActive { endMapping() } else { startMapping() }
    }

    private func startMapping() {
        MIDIViewModel.startMapping(together: mappingHandlers)
        mappingButton.isActive = true
    }

    private func endMapping() {
        mappingButton.isActive = false
        endMapping(of: mappingHandlers)
    }

    private func endMapping(of handlers: [MIDIViewModel]) {
        for midi in handlers where midi.isMappingMode { midi.cancelMapping() }
    }

    // MARK: The deck under the pointer

    /// Each waveform is its deck's; under them, each half of the window.
    func side(at point: NSPoint) -> Side {
        let layout = currentLayout()
        let isOverWaveforms = isMinimal ? point.y > DualDeckLayout.minimalHeaderHeight
            : point.y < layout.a.rateFader.minY - DualDeckLayout.padding / 2
        if isOverWaveforms {
            return point.y < layout.b.strip.minY ? .a : .b
        }
        return point.x < bounds.midX ? .a : .b
    }

    /// The deck a shortcut is for: the one under the pointer.
    var pointedDeck: (any DualDeckGuest)? {
        guard let window else { return nil }
        return place(side(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))).guest
    }

    /// ⌘O would otherwise always go to A, the first to hear it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard DeckInputMenuButton.isOpenFileShortcut(event), let deck = pointedDeck else {
            return super.performKeyEquivalent(with: event)
        }
        return deck.parts.titleRow.inputButton.performKeyEquivalent(with: event)
    }

    // MARK: Dropping media

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let side = side(at: convert(sender.draggingLocation, from: nil))
        dropSide = sender.draggingPasteboard.deckMediaURL == nil || place(side).guest == nil ? nil : side
        return dropSide == nil ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropSide = nil }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropSide = nil }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let side = side(at: convert(sender.draggingLocation, from: nil))
        guard let url = sender.draggingPasteboard.deckMediaURL, let guest = place(side).guest else { return false }
        guest.openDropped(url)
        return true
    }

    // MARK: Layout

    override func isInHeader(_ point: NSPoint) -> Bool {
        isMinimal ? point.y < DualDeckLayout.minimalHeaderHeight : super.isInHeader(point)
    }

    override var headerDecorations: [NSView] { [titleLabel, headerBackground, headerHairline] }

    private func currentLayout() -> DualDeckLayout {
        // While the row unfolds, a frame rounded to pixels must not move what is above it.
        let height = if resizer.isAnimating, let panelHeight {
            panelHeight + DeckLayout.padding * 2
        } else {
            bounds.height - presentation.revealHeight
        }
        let size = NSSize(width: bounds.width, height: height), scale = window?.backingScaleFactor ?? 2
        guard isMinimal else { return DualDeckLayout(size: size, scale: scale) }
        func controlsWidth(_ side: Side) -> CGFloat {
            guest(on: side)?.parts.controlsRow.minimalWidth ?? DeckControlsRowView.minimalWidth
        }
        return DualDeckLayout(minimalSize: size, controls: (controlsWidth(.a), controlsWidth(.b)), scale: scale)
    }

    override func layout() {
        super.layout()
        layoutHeader()
        for side in Side.allCases {
            guest(on: side)?.parts.controlsRow.isMinimalNarrow = DualDeckLayout.isMinimalNarrow(width: bounds.width)
        }
        let layout = currentLayout()
        for side in Side.allCases { layoutSide(place(side), in: side == .a ? layout.a : layout.b, isDropTarget: side == dropSide) }
        layoutRow(in: layout)
        if resizer.frame != bounds {
            resizer.frame = bounds
            resizer.needsLayout = true
        }
    }

    private func layoutHeader() {
        let width = bounds.width
        let height = isMinimal ? DualDeckLayout.minimalHeaderHeight : WindowChrome.headerHeight
        headerBackground.frame = NSRect(x: 0, y: 0, width: width, height: isMinimal ? height : height + 1)
        headerHairline.frame = NSRect(x: 0, y: WindowChrome.headerHeight, width: width, height: 1)
        let midY = height / 2
        layoutTrafficLights(midY: isMinimal ? midY : nil)
        let size = titleLabel.textSize
        placeLabel(titleLabel, textRect: NSRect(x: WindowChrome.trafficLightInset,
                                                y: midY - size.height / 2 - PlaylistWindowLayout.toolbarTitleRaise,
                                                width: size.width, height: size.height))
        var x = width - 6
        for button in [mappingButton, moreButton, viewButton, zoomInButton, zoomOutButton, rowButton] where !button.isHidden {
            x -= button.size.width
            button.setFrame(shape: NSRect(origin: NSPoint(x: x, y: midY - button.size.height / 2), size: button.size))
            x -= ToolbarButtonLook.spacing
        }
        if !isMinimal { layoutPickers(midX: width / 2, midY: midY) }
    }

    /// Close and minimize: in the middle of the minimal view's higher header, or where the title bar has them.
    /// AppKit leaves them there until it lays the title bar out again, for a new title or appearance, which
    /// this window does not get while it is open.
    private func layoutTrafficLights(midY: CGFloat?) {
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton] {
            guard let button = window?.standardWindowButton(type), let titleBar = button.superview else { continue }
            let middle = midY.map { titleBar.isFlipped ? $0 : titleBar.bounds.height - $0 } ?? titleBar.bounds.midY
            let y = middle - button.frame.height / 2
            if button.frame.minY != y { button.setFrameOrigin(NSPoint(x: button.frame.minX, y: y)) }
        }
    }

    private func layoutSide(_ place: Place, in layout: DualDeckLayout.Side, isDropTarget: Bool) {
        place.tag.frame = layout.tag
        layoutTag(place)
        place.emptyStrip.frame = layout.strip
        place.emptyVideo.frame = layout.video
        placeLabel(place.emptyLabel, centeredIn: layout.strip)
        place.numbers?.frame = layout.numbers
        if let parts = place.guest?.parts {
            parts.scene.frame = layout.strip
            parts.videoOverlay.frame = layout.video
            parts.titleRow.frame = layout.titleRow
            if isMinimal, let numbers = place.numbers, !numbers.isHidden {
                parts.titleRow.frame.size.width = max(0, layout.titleRow.width - numbers.timesWidth - DualDeckLayout.minimalTimesGap)
            }
            parts.overviewBar.frame = layout.overviewBar
            parts.statusLine.frame = layout.status
            parts.controlsRow.frame = layout.controlsRow
            parts.rateFader.frame = layout.rateFader
        }
        for (outline, rect) in zip(place.dropOutlines, [layout.tag.union(layout.strip), layout.controlsRow.union(layout.titleRow).union(layout.overviewBar).union(layout.video)]) {
            if isDropTarget {
                outline.setColors(fill: place.color.withAlphaComponent(0.08), border: place.color, lineWidth: 2)
                outline.frame = rect
                if outline.superview == nil { addSubview(outline) }
            } else {
                outline.removeFromSuperview()
            }
        }
    }

    /// The deck's number, with the picker's arrows under it in the minimal view.
    private func layoutTag(_ place: Place) {
        let bounds = place.tag.bounds
        guard isMinimal else { return place.tag.placeLabel(place.tagLabel, centeredIn: bounds) }
        place.popUp.frame = place.tag.frame
        let label = place.tagLabel.textSize, arrows = place.tagArrows.fittingSize
        // The title bar's side is up in this view, but not in the tag.
        let bottom = bounds.midY - (label.height + arrows.height) / 2
        place.tagArrows.frame = NSRect(x: bounds.midX - arrows.width / 2, y: bottom, width: arrows.width, height: arrows.height)
        place.tag.placeLabel(place.tagLabel, textRect: NSRect(x: bounds.midX - label.width / 2, y: bottom + arrows.height,
                                                              width: label.width, height: label.height))
    }

    /// A and its deck, B's deck and B, in the middle of the title bar.
    private func layoutPickers(midX: CGFloat, midY: CGFloat) {
        let gap: CGFloat = 6, popUpWidth: CGFloat = 80
        func placePopUp(_ popUp: NSPopUpButton, x: CGFloat) {
            let height = popUp.alignmentRect(forFrame: NSRect(origin: .zero, size: popUp.intrinsicContentSize)).height
            popUp.frame = popUp.frame(forAlignmentRect: NSRect(x: x, y: midY - height / 2, width: popUpWidth, height: height))
        }
        let a = place(.a), b = place(.b)
        let labelWidth = a.nameLabel.textSize.width
        let left = (midX - gap - popUpWidth).rounded(), right = (midX + gap).rounded()
        placePopUp(a.popUp, x: left)
        placePopUp(b.popUp, x: right)
        placeLabel(a.nameLabel, centeredIn: NSRect(x: left - gap - labelWidth, y: midY, width: labelWidth, height: 0))
        placeLabel(b.nameLabel, centeredIn: NSRect(x: right + popUpWidth + gap, y: midY, width: labelWidth, height: 0))
    }

    /// The row slides down and fades in, clipped to the height shown so far, as a deck's hot cues do.
    private func layoutRow(in layout: DualDeckLayout) {
        let progress = presentation.progress
        row.isHidden = !row.isExpanded && progress == 0
        guard !row.isHidden else { return }
        let top = layout.a.hotCues.minY - DeckLayout.spacing
        // The crossfader is a point taller than the hot cues either way, and its mapping outline one more.
        row.frame = NSRect(x: 0, y: top, width: bounds.width, height: presentation.revealHeight + 2)
        row.alphaValue = progress
        let offset = -top - 8 * (1 - progress)
        crossfader.frame = layout.crossfader.offsetBy(dx: 0, dy: offset)
        place(.a).hotCues?.frame = layout.a.hotCues.offsetBy(dx: 0, dy: offset)
        place(.b).hotCues?.frame = layout.b.hotCues.offsetBy(dx: 0, dy: offset)
    }
}

/// Holds the hot cues and the crossfader. Folding, it lets clicks through.
final class DualDeckRowView: NSView {
    var isExpanded = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { isExpanded ? super.hitTest(point) : nil }
}
