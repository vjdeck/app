import AppKit
import Combine

/// The deck's video controls: play, CUE and loop (a PDF's page buttons in their place), the hot
/// cue disclosure, then Auto Sync and, at the trailing edge, the buttons that can't be mapped:
/// Effects, the media lock and input mapping last, as in every window.
final class DeckControlsRowView: DeckModelView {
    static let height: CGFloat = 26
    private static let spacing: CGFloat = 4

    private let player: PlayerViewModel
    private let midi: MIDIViewModel
    private let sync: SyncViewModel

    /// Whether the hot cue buttons are shown; the deck owns the state.
    var isHotCueExpanded = false {
        didSet { if isHotCueExpanded != oldValue { hotCueButton.isExpanded = isHotCueExpanded } }
    }
    /// Off in the Dual Deck window, which unfolds the hot cues of both decks at once.
    var showsHotCueButton = true {
        didSet {
            hotCueButton.isHidden = !showsHotCueButton
            needsLayout = true
        }
    }
    /// Off in the Dual Deck window, which has one for both decks.
    var showsMappingButton = true {
        didSet {
            mappingButton.isHidden = !showsMappingButton
            needsLayout = true
        }
    }
    /// On in the Dual Deck window's minimal view: only the buttons that can be mapped, side by side.
    var isMinimal = false {
        didSet { if isMinimal != oldValue { reconcile() } }
    }
    /// Leaves loop and Auto Sync out of the minimal row too.
    var isMinimalNarrow = false {
        didSet { if isMinimalNarrow != oldValue { reconcile() } }
    }
    var onToggleHotCues: () -> Void = {}
    /// Opens the Effects window on this deck's tab; the deck sets it.
    var onShowEffects: () -> Void = {}

    let playButton: MappableControlButton
    /// A still image's reset. It maps to Stop, which resets a still image the same way.
    let resetButton: MappableControlButton
    let previousPageButton = DeckPageButton(symbol: "chevron.left")
    let nextPageButton = DeckPageButton(symbol: "chevron.right")
    private static let pageFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
    let pageLabel = DeckPassiveLabel(font: pageFont, color: .systemCyan.withAlphaComponent(0.9))
    let pageSpinner = NSProgressIndicator()
    let cueButton: DeckCueButton
    let loopButton: MappableControlButton
    let hotCueButton = DeckHotCueDisclosureButton()
    /// Cyan while an effect is on.
    let effectsButton = ToolbarControlButton(symbol: "fx")
    /// The lock can't be mapped, so it is a borderless toolbar button too.
    let lockButton = ToolbarControlButton(symbol: "lock.open")
    let mappingButton: InputMappingButton
    let syncButton: MappableControlButton
    private let syncIcon = DeckAutoSyncIconView()

    /// `revealProgress` turns the hot cue chevron, 0 folded to 1 unfolded.
    init(player: PlayerViewModel, midi: MIDIViewModel, sync: SyncViewModel,
         revealProgress: AnyPublisher<CGFloat, Never>) {
        self.player = player
        self.midi = midi
        self.sync = sync
        mappingButton = InputMappingButton(midi: midi)
        playButton = MappableControlButton(action: .playPause, midi: midi) { [weak player] in
            guard let player else { return }
            if player.isCueHeld { player.cueLockPlay() } else { player.togglePlayPause() }
        }
        resetButton = MappableControlButton(action: .stop, midi: midi) { [weak player] in
            player?.resetStillImagePlayback()
        }
        cueButton = DeckCueButton(midi: midi)
        loopButton = MappableControlButton(action: .loopToggle, midi: midi) { [weak player] in
            player?.isLooping.toggle()
        }
        syncButton = MappableControlButton(action: .autoSync, midi: midi) { [weak player, weak sync] in
            guard let player, let sync else { return }
            DeckAutoSync.toggle(player: player, sync: sync)
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))

        // Play starts when the button goes down, as CUE does, not when it comes up.
        playButton.sendAction(on: [.leftMouseDown])
        loopButton.setSymbol("repeat", pointSize: 13, weight: .medium)
        resetButton.setSymbol("arrow.counterclockwise", pointSize: 13, weight: .medium)
        resetButton.help = "Reset playback, rotation, and zoom"
        previousPageButton.toolTip = "Previous PDF page"
        previousPageButton.onPress = { [weak player] in player?.showPreviousPDFPage() }
        nextPageButton.toolTip = "Next PDF page"
        nextPageButton.onPress = { [weak player] in player?.showNextPDFPage() }
        pageLabel.alignment = .center
        pageSpinner.style = .spinning
        pageSpinner.controlSize = .small
        pageSpinner.isDisplayedWhenStopped = false
        cueButton.onPress = { [weak player] in player?.cuePress() }
        cueButton.onRelease = { [weak player] in player?.cueRelease() }
        hotCueButton.onPress = { [weak self] in self?.onToggleHotCues() }
        effectsButton.toolTip = "Effects (⌘E)"
        effectsButton.onPress = { [weak self] in self?.onShowEffects() }
        lockButton.onPress = { [weak player] in player?.toggleMediaLoadLock() }
        syncButton.addSubview(syncIcon)

        for view in [playButton, resetButton, previousPageButton, pageLabel, pageSpinner, nextPageButton,
                     cueButton, loopButton, hotCueButton, syncButton, effectsButton, lockButton, mappingButton] {
            addSubview(view)
        }

        revealProgress
            .sink { [weak self] progress in self?.hotCueButton.progress = progress }
            .store(in: &subscriptions)
        observe(player.$playbackState)
        observe(player.$isCueHeld)
        observe(player.$cuePlayLocked)
        observe(player.$isStillImage)
        observe(player.$isPDF)
        observe(player.$pdfPageIndex)
        observe(player.$pdfPageCount)
        observe(player.$isPDFPageLoading)
        observe(player.$isLooping)
        observe(player.$isMediaLoadLocked)
        observe(player.$hasActiveFX)
        observe(player.$isFXDisabled)
        observe(player.$isVideoLoaded)
        observe(player.$durationSeconds)
        // Only whether a range is set changes the Auto Sync help, not each drag of its brackets.
        observe(player.$playbackRange.map { $0 != nil }.removeDuplicates())
        observe(player.$syphonInputActive)
        observe(player.$browserInputActive)
        observe(player.$browserVideoLinked)
        observe(player.$browserVideoSeekable)
        observe(player.webSound.$syncAudioURL)
        observe(sync.$state)
        observe(sync.$referenceAudio)
        observe(midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func reconcile() {
        super.reconcile()
        let isStill = player.isStillImage
        let isPDF = player.isPDF

        let showsPause = player.playbackState == .playing && !player.isCuePreviewing
        playButton.setSymbol(showsPause ? "pause.fill" : "play.fill", pointSize: 13, weight: .medium)

        resetButton.isHidden = !isStill
        for view in [previousPageButton, nextPageButton] as [NSView] { view.isHidden = !isPDF }
        previousPageButton.isEnabled = player.canShowPreviousPDFPage
        nextPageButton.isEnabled = player.canShowNextPDFPage
        let pageLoading = isPDF && player.isPDFPageLoading
        pageLabel.isHidden = !isPDF || pageLoading
        pageLabel.stringValue = "\(player.pdfPageIndex + 1)/\(player.pdfPageCount)"
        if pageLoading { pageSpinner.startAnimation(nil) } else { pageSpinner.stopAnimation(nil) }

        cueButton.isHidden = isPDF
        cueButton.acceptsPresses = !isStill
        cueButton.isActive = player.isCueHeld
        cueButton.refresh()
        let isNarrow = isMinimal && isMinimalNarrow
        loopButton.isHidden = isPDF || isNarrow
        syncButton.isHidden = isNarrow
        loopButton.isEnabled = !isStill
        loopButton.contentTintColor = player.isLooping ? .systemCyan : .white.withAlphaComponent(0.5)

        hotCueButton.isExpanded = isHotCueExpanded
        effectsButton.isHidden = isMinimal || player.isFXDisabled
        effectsButton.isActive = player.hasActiveFX
        effectsButton.setText("FX", font: .systemFont(ofSize: 11, weight: .bold),
                              color: player.hasActiveFX ? .systemCyan : .white.withAlphaComponent(ToolbarButtonLook.iconAlpha))
        let locked = player.isMediaLoadLocked
        lockButton.setSymbol(locked ? "lock.fill" : "lock.open", pointSize: 13, weight: .regular)
        lockButton.isActive = locked
        lockButton.isHidden = isMinimal
        lockButton.refresh()
        lockButton.toolTip = locked ? "Media changes are locked during playback" : "Lock media changes during playback"

        let state = sync.state
        let accent = DeckAutoSync.accentColor(for: state)
        syncIcon.state = state
        syncButton.isActive = sync.isActive || sync.isFailed
        syncButton.activeBorderColor = accent
        syncButton.isEnabled = DeckAutoSync.canToggle(player: player, sync: sync)
        syncButton.help = DeckAutoSync.help(player: player, sync: sync)
        syncButton.refresh()
        needsLayout = true
    }

    /// The narrowest the row can be with nothing overlapping, its FX button shown or not.
    /// A still image or PDF adds the reset button, and a PDF its page controls in place of CUE and loop.
    static func minimumWidth(isPDF: Bool, isStillImage: Bool = true, pdfPageCount: Int = 1) -> CGFloat {
        let button = RoundedControlButton.defaultSize.width
        // Play, reset, then the page controls or CUE and loop, then the hot cue chevron.
        var leading: [CGFloat] = isPDF
            ? [button, button, 22, pageLabelWidth(pageCount: pdfPageCount), 22, 18]
            : [button, button, 36, button, 18]
        if !isStillImage && !isPDF { leading.remove(at: 1) }
        return leading.reduce(0, +) + spacing * CGFloat(leading.count) + spacing * 2 + trailingWidth
    }

    /// The minimal row's width with a video, loop and Auto Sync shown.
    static let minimalWidth = RoundedControlButton.defaultSize.width * 3 + cueWidth + spacing * 3
    private static let cueWidth: CGFloat = 36

    /// The minimal row's width with what it shows now.
    var minimalWidth: CGFloat {
        let button = RoundedControlButton.defaultSize.width
        var widths = [button]
        if player.isStillImage { widths.append(button) }
        if player.isPDF {
            widths += [22, Self.pageLabelWidth(pageCount: player.pdfPageCount), 22]
        } else {
            widths.append(Self.cueWidth)
            if !isMinimalNarrow { widths.append(button) }
        }
        if !isMinimalNarrow { widths.append(button) }
        return widths.reduce(0, +) + Self.spacing * CGFloat(widths.count - 1)
    }

    /// The page label's width for a PDF of `pageCount` pages: its widest "n/n", at least 36, so
    /// the row holds still as the pages turn. The digits are monospaced.
    static func pageLabelWidth(pageCount: Int) -> CGFloat {
        let digits = String(max(1, pageCount)).count
        if let width = pageLabelWidths[digits] { return width }
        let probe = DeckPassiveLabel(font: pageFont, color: .white)
        let number = String(repeating: "8", count: digits)
        probe.stringValue = "\(number)/\(number)"
        let width = max(36, ceil(probe.textSize.width))
        pageLabelWidths[digits] = width
        return width
    }
    private static var pageLabelWidths: [Int: CGFloat] = [:]

    /// Auto Sync, then Effects, the lock and input mapping side by side as in a toolbar.
    private static let trailingWidth = trailingWidth(toolbarButtons: 3)
    private static func trailingWidth(toolbarButtons count: Int) -> CGFloat {
        RoundedControlButton.defaultSize.width + spacing
            + ToolbarControlButton.size.width * CGFloat(count) + ToolbarButtonLook.spacing * CGFloat(count - 1)
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        var x: CGFloat = 0
        func place(_ view: NSView, width: CGFloat, height viewHeight: CGFloat = DeckControlsRowView.height) {
            guard !view.isHidden else { return }
            view.setFrame(shape: NSRect(x: x, y: ((height - viewHeight) / 2).rounded(), width: width, height: viewHeight))
            x += width + Self.spacing
        }
        let size = RoundedControlButton.defaultSize
        place(playButton, width: size.width)
        place(resetButton, width: size.width)
        if player.isPDF {
            place(previousPageButton, width: 22, height: 22)
            let pageWidth = Self.pageLabelWidth(pageCount: player.pdfPageCount)
            let pageRect = NSRect(x: x, y: 0, width: pageWidth, height: height)
            placeLabel(pageLabel, centeredIn: pageRect)
            pageSpinner.frame = NSRect(x: pageRect.midX - 8, y: (height - 16) / 2, width: 16, height: 16)
            x += pageWidth + Self.spacing
            place(nextPageButton, width: 22, height: 22)
        }
        place(cueButton, width: Self.cueWidth)
        place(loopButton, width: size.width)
        place(hotCueButton, width: 18)

        // A spacer at least 4 points wide, with the row's spacing either side, comes first.
        let toolbarButtons = [effectsButton, lockButton, mappingButton].filter { !$0.isHidden }
        if !isMinimal {
            x = max(x + Self.spacing * 2, bounds.width - Self.trailingWidth(toolbarButtons: toolbarButtons.count))
        }
        place(syncButton, width: size.width)
        let toolbar = ToolbarControlButton.size.width
        for (index, button) in toolbarButtons.enumerated() {
            if index > 0 { x += ToolbarButtonLook.spacing - Self.spacing }
            place(button, width: toolbar)
        }
        let iconBounds = syncButton.bounds
        syncIcon.frame = NSRect(x: (iconBounds.width - 16) / 2, y: (iconBounds.height - 16) / 2, width: 16, height: 16)
    }
}

// MARK: - Auto Sync

/// What the Auto Sync button does, shared by the button and its MIDI action.
@MainActor
enum DeckAutoSync {
    /// Auto Sync matches against the loaded file's audio, or a routed web video's once its
    /// waveform has been analyzed, after that audio is prepared. A running sync can always be stopped.
    static func canToggle(player: PlayerViewModel, sync: SyncViewModel) -> Bool {
        sync.isActive || (player.canAutoSync && sync.isReferenceReady)
    }

    static func help(player: PlayerViewModel, sync: SyncViewModel) -> String {
        if sync.isOutsideRange {
            guard player.playbackRangeSeconds != nil else {
                return "Auto Sync: the audio is near or past the end of the media"
            }
            return "Auto Sync: the audio is outside the playback range, which keeps looping until the audio returns"
        }
        guard !canToggle(player: player, sync: sync) else { return "Auto Sync" }
        switch sync.referenceAudio {
        case .preparing:
            return "Auto Sync: preparing the audio to match against"
        case .ready:
            // Only a routed web video can have its audio ready without a timeline to seek.
            return "Auto Sync: this video can't seek"
        case .none, .failed:
            return "Auto Sync: no audio to match against"
        }
    }

    /// Starts or stops Auto Sync on this Deck's file or routed web video.
    static func toggle(player: PlayerViewModel, sync: SyncViewModel) {
        if sync.isActive {
            sync.stopSync()
            return
        }
        sync.startSync(
            currentTime: { [weak player] in player?.autoSyncPlaybackTime ?? 0 },
            playbackRange: { [weak player] in player?.playbackRangeSeconds },
            duration: { [weak player] in player?.durationSeconds },
            onSeek: { [weak player] time in player?.autoSyncSeek(to: time) ?? false },
            onRateAdjust: { [weak player, weak sync] rate in
                player?.setSyncPlaybackRate(rate, tempo: sync?.matchedTempo)
            }
        )
    }

    static func accentColor(for state: SyncState) -> NSColor {
        switch state {
        case .listening: return .systemOrange
        case .synced: return .systemGreen
        case .outsideRange: return .systemYellow
        case .resyncing, .failed: return .systemRed
        case .idle: return .white.withAlphaComponent(0.75)
        }
    }
}

/// The Auto Sync glyph: circling arrows around an "A" that spin while listening, a waveform once synced.
final class DeckAutoSyncIconView: NSView {
    private let arrows = CALayer()
    private let letter = CATextLayer()
    private let waveform = CALayer()
    private var isSpinning = false
    private var arrowsImage: NSImage?
    private var waveformImage: NSImage?

    var state: SyncState = .idle {
        didSet { update() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for layer in [arrows, waveform] {
            layer.contentsGravity = .resize
            layer.actions = ["contents": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull(),
                             "opacity": NSNull()]
            self.layer?.addSublayer(layer)
        }
        letter.string = "A"
        letter.font = NSFont.systemFont(ofSize: 8, weight: .heavy)
        letter.fontSize = 8
        letter.alignmentMode = .center
        letter.actions = ["foregroundColor": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(letter)
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        update()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        update()
    }

    override func layout() {
        super.layout()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let scale = window?.backingScaleFactor ?? 2
        // Placed on device pixels as SwiftUI places an image, and spun about its own middle.
        for (layer, image) in [(arrows, arrowsImage), (waveform, waveformImage)] {
            guard let image else { continue }
            let origin = SymbolImageCache.centeredOrigin(of: image, in: bounds, scale: scale)
            layer.bounds = CGRect(origin: .zero, size: image.size)
            layer.position = CGPoint(x: origin.x + image.size.width / 2, y: origin.y + image.size.height / 2)
        }
        let letterSize = (letter.string as? String).map {
            ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 8, weight: .heavy)])
        } ?? .zero
        letter.bounds = CGRect(origin: .zero, size: CGSize(width: bounds.width, height: ceil(letterSize.height)))
        letter.position = CGPoint(x: center.x, y: center.y - 0.5)
    }

    private func update() {
        let synced: Bool
        if case .synced = state { synced = true } else { synced = false }
        let scale = window?.backingScaleFactor ?? 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = DeckAutoSync.accentColor(for: state).usingColorSpace(.sRGB) ?? .white
            // A translucent palette color comes out darker; the symbols are tinted opaque and
            // their layers carry the alpha.
            let opaque = color.withAlphaComponent(1)
            arrowsImage = Self.tinted("arrow.triangle.2.circlepath", color: opaque)
            waveformImage = Self.tinted("waveform", color: opaque)
            arrows.contents = arrowsImage?.layerContents(forContentsScale: scale)
            waveform.contents = waveformImage?.layerContents(forContentsScale: scale)
            arrows.opacity = Float(color.alphaComponent)
            waveform.opacity = Float(color.alphaComponent)
            letter.foregroundColor = color.cgColor
        }
        needsLayout = true
        for layer in [arrows, waveform, letter] { layer.contentsScale = scale }
        arrows.isHidden = synced
        letter.isHidden = synced
        waveform.isHidden = !synced

        let spinning: Bool
        switch state {
        case .listening, .resyncing: spinning = true
        default: spinning = false
        }
        guard spinning != isSpinning else { return }
        isSpinning = spinning
        if spinning {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            // Clockwise on screen, whichever way the layer tree is flipped.
            spin.byValue = (arrows.contentsAreFlipped() ? 1 : -1) * 2 * CGFloat.pi
            spin.duration = 0.9
            spin.repeatCount = .infinity
            arrows.add(spin, forKey: "spin")
        } else {
            arrows.removeAnimation(forKey: "spin")
        }
    }

    private static func tinted(_ symbol: String, color: NSColor) -> NSImage {
        SymbolImageCache.tinted(symbol, pointSize: 13, weight: .medium, color: color)
    }
}

// MARK: - Buttons

/// DJ-style CUE: plays while held, and on release pauses and returns to where the press began.
/// In input mapping mode a press picks the CUE action instead.
final class DeckCueButton: RoundedControlButton {
    let midi: MIDIViewModel
    var onRelease: () -> Void = {}
    var isActive = false
    /// Whether a press does anything. The SwiftUI CUE was a gesture view, so turning it off
    /// left its look alone; this does the same instead of disabling the button.
    var acceptsPresses = true
    private(set) var isPressed = false
    private var pressedInMappingMode = false

    init(midi: MIDIViewModel) {
        self.midi = midi
        super.init(frame: NSRect(x: 0, y: 0, width: 36, height: 26))
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 36, height: 26) }

    override func mouseDown(with event: NSEvent) {
        guard acceptsPresses, !isPressed else { return }
        isPressed = true
        pressedInMappingMode = midi.isMappingMode
        if pressedInMappingMode {
            midi.selectActionForMapping(.cue)
        } else {
            onPress()
        }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        release()
    }

    /// Releases a held press, as when the button goes away mid-press.
    func release() {
        guard isPressed else { return }
        isPressed = false
        // The press already chose a mapping target; only a performed press has a release.
        if !pressedInMappingMode, !midi.isMappingMode { onRelease() }
        refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { release() }
    }

    override func hoverDidChange() { refresh() }

    func refresh() {
        let store = midi.store
        let isMappingMode = store.isMappingMode
        let isPending = store.pendingAction == .cue
        let hasMapping = store.hasMapping(for: .cue)
        let highlight = isPressed || isActive

        let textColor: NSColor = !isMappingMode && highlight ? .systemOrange : .white.withAlphaComponent(0.85)
        setText("CUE", font: .systemFont(ofSize: 11, weight: .bold), color: textColor)

        if isPending {
            fillColor = .systemOrange.withAlphaComponent(0.3)
        } else if isMappingMode && hasMapping {
            fillColor = .systemGreen.withAlphaComponent(isHovering ? 0.25 : 0.12)
        } else if isMappingMode {
            fillColor = .systemOrange.withAlphaComponent(isHovering ? 0.15 : 0.08)
        } else {
            fillColor = .white.withAlphaComponent(isHovering ? 0.12 : 0.06)
        }

        if isPending {
            borderColor = .systemOrange
        } else if isMappingMode && hasMapping {
            borderColor = .systemGreen.withAlphaComponent(0.6)
        } else if isMappingMode {
            borderColor = .systemOrange.withAlphaComponent(0.4)
        } else {
            borderColor = highlight ? .systemOrange.withAlphaComponent(0.6) : .white.withAlphaComponent(0.08)
        }
        borderWidth = isPending ? 2 : 1

        let help: String
        if isPending {
            help = "Press a MIDI button, OSC control, or keyboard key to assign..."
        } else if isMappingMode {
            help = "Click to assign MIDI/OSC/Key → \(MIDIAction.cue.rawValue)"
        } else if let mapping = store.displayString(for: .cue) {
            help = "CUE — \(mapping)"
        } else {
            help = "CUE — hold to preview, release to return to start position"
        }
        if toolTip != help { toolTip = help }
    }
}

/// A PDF page button: a small chevron on a dark square, faded while it can't turn the page.
final class DeckPageButton: RoundedControlButton {
    init(symbol: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        setSymbol(symbol, pointSize: 10, weight: .bold)
        contentTintColor = .labelColor
        // Faded to 0.3 on top of SwiftUI's half opacity for a disabled button.
        disabledAlpha = 0.15
        cornerRadius = 4
        borderColor = .clear
        borderWidth = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

}

/// Shows or hides the hot cue buttons; its chevron turns over as they unfold.
/// It can't be mapped, so it is a borderless toolbar button that draws its own turning chevron.
final class DeckHotCueDisclosureButton: ToolbarControlButton {
    var isExpanded = false {
        didSet {
            guard isExpanded != oldValue else { return }
            needsDisplay = true
            toolTip = isExpanded ? hideHelp : showHelp
        }
    }
    /// 0 folded, 1 unfolded.
    var progress: CGFloat = 0 {
        didSet { if progress != oldValue { needsDisplay = true } }
    }

    private let showHelp: String
    private let hideHelp: String

    init(size: NSSize = NSSize(width: 18, height: 26),
         showHelp: String = "Show 8 hot cue buttons. Markers are recommended for everyday use.",
         hideHelp: String = "Hide hot cue buttons. MIDI controls and timeline cues remain active.") {
        self.showHelp = showHelp
        self.hideHelp = hideHelp
        super.init(symbol: nil, size: size)
        toolTip = showHelp
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let color: NSColor = isExpanded ? .systemCyan : .white.withAlphaComponent(0.45)
        let scale = window?.backingScaleFactor ?? 2
        guard progress > 0, let context = NSGraphicsContext.current?.cgContext else {
            SymbolImageCache.draw("chevron.down", pointSize: 10, weight: .semibold, color: color,
                                  centeredIn: shapeRect, scale: scale)
            return
        }
        // Turning, the chevron spins about the button's middle.
        context.saveGState()
        context.translateBy(x: shapeRect.midX, y: shapeRect.midY)
        context.rotate(by: .pi * progress)
        SymbolImageCache.draw("chevron.down", pointSize: 10, weight: .semibold, color: color,
                              centeredIn: .zero, scale: scale)
        context.restoreGState()
    }

}
