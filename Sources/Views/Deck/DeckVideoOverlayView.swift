import AppKit
import Combine

/// The deck's video preview with what is drawn over it: the deck number, rate and audio badges,
/// and, under the pointer, the volume fader with the mute and audio output buttons.
final class DeckVideoOverlayView: DeckModelView {
    static let fadeDuration: TimeInterval = 0.2

    private let player: PlayerViewModel
    private let midi: MIDIViewModel
    let preview = MetalLayerView(frame: .zero)
    private let previewDriver: VideoPreviewView.Coordinator
    private let numberView = DeckInstanceNumberView()
    #if DEBUG
    private let debugBadge = DeckBadgeView(fill: .black.withAlphaComponent(0.65), border: .systemCyan.withAlphaComponent(0.75),
                                           cornerRadius: 3, padding: NSSize(width: 5, height: 2))
    #endif
    private let rateBadge = DeckBadgeView(fill: .black.withAlphaComponent(0.6), border: .systemOrange.withAlphaComponent(0.8),
                                          cornerRadius: 4, padding: NSSize(width: 6, height: 3))
    private let loadingBadge = DeckBadgeView(fill: .black.withAlphaComponent(0.6), border: nil,
                                             cornerRadius: 4, padding: NSSize(width: 6, height: 3))
    private let readyBadge = DeckBadgeView(fill: .black.withAlphaComponent(0.6), border: .systemGreen.withAlphaComponent(0.5),
                                           cornerRadius: 4, padding: NSSize(width: 6, height: 3))
    let volumeFader: DeckVolumeFaderView
    let muteButton: MappableControlButton
    let outputButton = DeckAudioOutputButton()
    private var outputPopover: NSPopover?
    /// The mouse-down that closed the transient popover, when it landed on the output button:
    /// that click's action must not open the popover again.
    private var outputClosingClick: TimeInterval?
    /// Makes the audio output picker; it calls its argument once a choice closes it.
    var makeAudioOutputPicker: (_ dismiss: @escaping () -> Void) -> NSViewController? = { _ in nil }

    /// A mini deck's: no number in the corner, as its title row shows it, and smaller buttons.
    let isCompact: Bool
    /// On in the Dual Deck window's minimal view, where the video is no larger than a thumbnail: over it
    /// are only the number and, under the pointer or while muted, a small mute button.
    var isThumbnail = false {
        didSet { if isThumbnail != oldValue { reconcile() } }
    }
    private(set) var isHovering = false
    private var hoverArea: NSTrackingArea?
    private var faderShown = false
    private var controlsShown = false
    private var outputShown = false

    init(player: PlayerViewModel, midi: MIDIViewModel, compact: Bool = false) {
        self.player = player
        self.midi = midi
        isCompact = compact
        previewDriver = VideoPreviewView.Coordinator(playerViewModel: player)
        volumeFader = DeckVolumeFaderView(player: player, midi: midi)
        muteButton = MappableControlButton(action: .muteToggle, midi: midi) { [weak player] in
            player?.isMuted.toggle()
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 135))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 4
        layer?.masksToBounds = true

        preview.metalLayer.device = player.renderer?.device
        preview.metalLayer.pixelFormat = .bgra8Unorm
        preview.metalLayer.framebufferOnly = false
        previewDriver.start(view: preview)

        rateBadge.setText("", font: .monospacedSystemFont(ofSize: 13, weight: .bold), color: .white)
        #if DEBUG
        debugBadge.setText("", font: .monospacedSystemFont(ofSize: 10, weight: .bold), color: .white)
        #endif
        loadingBadge.setSpinner(text: "Loading", font: .systemFont(ofSize: 9, weight: .medium),
                                color: .white.withAlphaComponent(0.9))
        readyBadge.setSymbol("checkmark", pointSize: 8, weight: .bold, text: "Ready",
                             font: .systemFont(ofSize: 9, weight: .medium), color: .systemGreen)

        muteButton.activeBorderColor = .white
        muteButton.isOverVideo = true
        numberView.isHidden = compact
        outputButton.onPress = { [weak self] in self?.toggleOutputPopover() }

        addSubview(preview)
        var overlays: [NSView] = [numberView, rateBadge, loadingBadge, readyBadge, volumeFader, outputButton, muteButton]
        #if DEBUG
        overlays.insert(debugBadge, at: 1)
        #endif
        for view in overlays { addSubview(view) }
        for view in [volumeFader, outputButton, muteButton] as [NSView] {
            view.isHidden = true
            view.alphaValue = 0
        }

        observe(player.$syphonInstanceNumber)
        #if DEBUG
        observe(player.$debugFrameSourceText)
        #endif
        observe(player.$currentRate)
        observe(player.$isVideoLoaded)
        observe(player.$isStillImage)
        observe(player.$browserVideoLinked)
        observe(player.$audioProcessing)
        observe(player.$isMuted)
        observe(player.$deckAudioOutput)
        observe(player.$browserInputActive)
        observe(midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Stops drawing video; the deck is closing.
    func stop() {
        previewDriver.stop()
        outputPopover?.close()
    }

    private var hasCustomOutput: Bool { player.deckAudioOutput != .appDefault }
    private var isOutputPopoverShown: Bool { outputPopover?.isShown ?? false }

    override func reconcile() {
        super.reconcile()
        numberView.text = "\(player.syphonInstanceNumber)"

        #if DEBUG
        let debugText = player.debugFrameSourceText
        debugBadge.isHidden = isThumbnail || !XcodeDebugMode.isEnabled || debugText.isEmpty
        debugBadge.text = debugText
        #endif
        let rate = player.currentRate
        rateBadge.isHidden = isThumbnail || !(player.hasPlayableTimeline && abs(rate - 1.0) > 0.0001)
        rateBadge.text = String(format: "x%.2f", rate)
        // The video plays before its sound is there.
        loadingBadge.isHidden = isThumbnail || player.audioProcessing != .processing || (player.isVideoLoaded && !player.mediaHasSound)
        loadingBadge.text = player.isVideoLoaded ? "Loading sound" : "Loading"
        readyBadge.isHidden = isThumbnail || player.audioProcessing != .ready

        let muted = player.isMuted
        muteButton.isActive = muted
        muteButton.image = DeckShadowedSymbols.mute(muted)
        muteButton.imagePosition = .imageOnly
        outputButton.isCustomOutput = hasCustomOutput
        outputButton.isPopoverShown = isOutputPopoverShown

        updateAudioControls(animated: true)
        needsLayout = true
    }

    /// The fader shows under the pointer and in input mapping mode; the buttons also stay while
    /// muted, routed to their own output, or choosing one.
    private func updateAudioControls(animated: Bool) {
        let isStill = player.isStillImage
        let mapping = midi.isMappingMode
        let popover = isOutputPopoverShown
        let fader = !isStill && !isThumbnail && (isHovering || mapping)
        let controls = !isStill && (isHovering || mapping || player.isMuted
            || !isThumbnail && (hasCustomOutput || popover))
        // A web page plays through the system output, not the Deck's.
        let output = !isStill && !isThumbnail && !player.browserInputActive && (isHovering || mapping || hasCustomOutput || popover)
        guard fader != faderShown || controls != controlsShown || output != outputShown else { return }
        let outputChanged = output != outputShown
        let rowWasShown = controlsShown
        faderShown = fader
        controlsShown = controls
        outputShown = output
        if !fader { volumeFader.endEditing() }

        let fades: [(NSView, Bool)] = [(volumeFader, fader), (muteButton, controls), (outputButton, controls && output)]
        guard animated, window != nil else {
            for (view, shown) in fades {
                view.isHidden = !shown
                view.alphaValue = shown ? 1 : 0
            }
            layoutAudioControls()
            return
        }
        // The output button joins or leaves a showing mute button's row at once; a row that appears
        // or goes fades with it.
        if outputChanged, rowWasShown, controls {
            outputButton.isHidden = !output
            outputButton.alphaValue = output ? 1 : 0
        }
        // Views already showing slide to the new layout; ones appearing fade in where they end up.
        let sliding = Set(fades.filter { view, shown in shown && !view.isHidden && view.alphaValue > 0 }
            .map { ObjectIdentifier($0.0) })
        for (view, shown) in fades where shown { view.isHidden = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            for (view, shown) in fades { view.animator().alphaValue = shown ? 1 : 0 }
            layoutAudioControls(sliding: sliding)
        } completionHandler: { [weak self] in
            guard let self else { return }
            for (view, shown) in self.audioControlStates where !shown && view.alphaValue == 0 {
                view.isHidden = true
            }
            self.needsLayout = true
        }
    }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }

    /// Whether the volume fader and the mute and audio output buttons are on screen, or fading in.
    var audioControlsShown: (fader: Bool, mute: Bool, output: Bool) {
        (faderShown, controlsShown, controlsShown && outputShown)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHovering(false) }
    }

    func setHovering(_ hovering: Bool) {
        guard hovering != isHovering else { return }
        isHovering = hovering
        updateAudioControls(animated: true)
    }

    // MARK: Audio output

    private func toggleOutputPopover() {
        if let outputPopover, outputPopover.isShown {
            outputPopover.performClose(nil)
            return
        }
        if let closingClick = outputClosingClick, closingClick == outputButton.pressTimestamp {
            outputClosingClick = nil
            return
        }
        let popover = NSPopover()
        guard let picker = makeAudioOutputPicker({ [weak popover] in popover?.performClose(nil) }) else { return }
        popover.behavior = .transient
        popover.contentViewController = picker
        popover.delegate = self
        outputPopover = popover
        popover.show(relativeTo: outputButton.bounds, of: outputButton, preferredEdge: .maxX)
        reconcile()
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        preview.frame = bounds
        let inset: CGFloat = 6
        let height = bounds.height
        numberView.pointSize = max(height * 0.1, 14)
        numberView.place(textAt: NSRect(origin: NSPoint(x: inset, y: inset), size: numberView.textBoxSize))

        // Badges line up from the trailing edge, top-aligned with the number.
        var x = bounds.width - inset
        var badges: [NSView] = [readyBadge, loadingBadge, rateBadge]
        #if DEBUG
        badges.append(debugBadge)
        #endif
        for badge in badges where !badge.isHidden {
            let size = badge.intrinsicContentSize
            x -= size.width
            badge.frame = pixelAlignedFrame(NSRect(x: x, y: inset, width: size.width, height: size.height))
            x -= 8
        }
        layoutAudioControls()
    }

    private var audioControlStates: [(NSView, Bool)] {
        [(volumeFader, faderShown), (muteButton, controlsShown), (outputButton, controlsShown && outputShown)]
    }

    /// The fader above the mute row, centered on the video's height, 8 points from its trailing edge.
    /// Views in `sliding` animate there; a view still fading out stays where it is.
    private func layoutAudioControls(sliding: Set<ObjectIdentifier> = []) {
        let faderHeight = min(bounds.height * (isCompact ? 0.45 : 0.55), 100)
        let isSmall = isCompact || isThumbnail
        let rowHeight: CGFloat = isSmall ? 20 : 26
        let muteWidth: CGFloat = isSmall ? 26 : 32
        let outputWidth = isCompact ? DeckAudioOutputButton.compactWidth : DeckAudioOutputButton.size.width
        let stackHeight = faderShown ? faderHeight + (controlsShown ? 4 + rowHeight : 0)
                                     : (controlsShown ? rowHeight : 0)
        let trailing = bounds.width - 8
        var y = ((bounds.height - stackHeight) / 2)
        let faderFrame = NSRect(x: trailing - DeckVolumeFaderView.width, y: y,
                                width: DeckVolumeFaderView.width, height: faderHeight)
        if faderShown { y += faderHeight + 4 }
        let muteFrame = NSRect(x: trailing - muteWidth, y: y, width: muteWidth, height: rowHeight)
        let outputFrame = NSRect(x: muteFrame.minX - 2 - outputWidth, y: y, width: outputWidth, height: rowHeight)
        let frames = [faderFrame, muteFrame, outputFrame]
        for ((view, shown), frame) in zip(audioControlStates, frames) where shown || view.isHidden {
            var aligned = pixelAlignedFrame(frame)
            if view is RoundedControlButton {
                aligned = aligned.insetBy(dx: -RoundedControlButton.outset, dy: -RoundedControlButton.outset)
            }
            if sliding.contains(ObjectIdentifier(view)) {
                view.animator().frame = aligned
            } else {
                view.frame = aligned
            }
        }
    }

    private func pixelAlignedFrame(_ rect: NSRect) -> NSRect {
        let scale = window?.backingScaleFactor ?? 2
        return NSRect(x: (rect.minX * scale).rounded() / scale, y: (rect.minY * scale).rounded() / scale,
                      width: rect.width, height: rect.height)
    }
}

extension DeckVideoOverlayView: NSPopoverDelegate {
    /// A transient popover closes on the mouse-down outside it and lets the click through; remembers
    /// a click on the output button so its action closes the popover rather than reopening it.
    func popoverWillClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, popover === outputPopover else { return }
        if let event = NSApp.currentEvent, event.type == .leftMouseDown, event.window === window,
           outputButton.bounds.contains(outputButton.convert(event.locationInWindow, from: nil)) {
            outputClosingClick = event.timestamp
        } else {
            outputClosingClick = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, popover === outputPopover else { return }
        outputPopover = nil
        reconcile()
    }
}

// MARK: - Deck number

/// The deck's number in the video's corner, white on stacked black shadows so it reads on any frame.
final class DeckInstanceNumberView: NSView {
    /// How far the glow reaches past the text; the view is this much larger on every side.
    static let shadowMargin: CGFloat = 40
    /// SwiftUI's stacked shadows, innermost first: (radius, downward offset).
    private static let shadows: [(radius: CGFloat, offset: CGFloat)] = [(2, 1), (6, 0), (12, 0)]

    var text = "" {
        didSet { if text != oldValue { textChanged() } }
    }
    var pointSize: CGFloat = 14 {
        didSet { if pointSize != oldValue { textChanged() } }
    }
    private var attributedText = NSAttributedString()
    /// The text's own size, rounded up to half points as SwiftUI sizes it.
    private(set) var textBoxSize: NSSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        textChanged()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static func font(_ size: CGFloat) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: rounded, size: size) ?? base
    }

    private func textChanged() {
        attributedText = NSAttributedString(string: text, attributes: [
            .font: Self.font(pointSize), .foregroundColor: NSColor.white,
        ])
        let size = attributedText.size()
        textBoxSize = NSSize(width: ceil(size.width * 2) / 2, height: ceil(size.height * 2) / 2)
        needsDisplay = true
    }

    /// Places the text's own box at `rect`; the view reaches past it for the glow.
    func place(textAt rect: NSRect) {
        frame = rect.insetBy(dx: -Self.shadowMargin, dy: -Self.shadowMargin)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Each SwiftUI shadow falls from everything inside it, the shadows within included:
        // a transparency layer per shadow, outermost first. A SwiftUI radius blurs like an
        // NSShadow of twice that radius.
        for shadow in Self.shadows.reversed() {
            let nsShadow = NSShadow()
            nsShadow.shadowColor = .black
            nsShadow.shadowBlurRadius = shadow.radius * 2
            nsShadow.shadowOffset = NSSize(width: 0, height: isFlipped ? shadow.offset : -shadow.offset)
            nsShadow.set()
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        NSShadow().set()
        attributedText.draw(at: NSPoint(x: Self.shadowMargin, y: Self.shadowMargin))
        for _ in Self.shadows { context.endTransparencyLayer() }
    }
}

// MARK: - Badges

/// A small rounded badge over the video: text, optionally after a symbol or a spinner.
final class DeckBadgeView: NSView {
    private let fill: NSColor
    private let border: NSColor?
    private let radius: CGFloat
    private let padding: NSSize
    private let label = NSTextField(labelWithString: "")
    private var leading: NSView?
    private var leadingSpacing: CGFloat = 0
    private var spinner: NSProgressIndicator?

    /// A spinner turns only while its badge shows.
    override var isHidden: Bool {
        didSet {
            guard let spinner else { return }
            if isHidden { spinner.stopAnimation(nil) } else { spinner.startAnimation(nil) }
        }
    }

    var text: String {
        get { label.stringValue }
        set { if newValue != label.stringValue { label.stringValue = newValue; invalidateIntrinsicContentSize() } }
    }

    init(fill: NSColor, border: NSColor?, cornerRadius: CGFloat, padding: NSSize) {
        self.fill = fill
        self.border = border
        radius = cornerRadius
        self.padding = padding
        super.init(frame: .zero)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setText(_ text: String, font: NSFont, color: NSColor) {
        label.font = font
        label.textColor = color
        self.text = text
    }

    func setSpinner(text: String, font: NSFont, color: NSColor) {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.sizeToFit()
        spinner.isDisplayedWhenStopped = true
        if !isHidden { spinner.startAnimation(nil) }
        self.spinner = spinner
        setLeading(spinner, spacing: 4)
        setText(text, font: font, color: color)
    }

    func setSymbol(_ symbol: String, pointSize: CGFloat, weight: NSFont.Weight, text: String, font: NSFont, color: NSColor) {
        let image = NSImageView()
        image.image = SymbolImageCache.image(symbol, pointSize: pointSize, weight: weight)
        image.contentTintColor = color
        image.frame.size = image.image?.size ?? .zero
        // SwiftUI lays a symbol out by its alignment width, which can be narrower than the image.
        setLeading(image, spacing: 3, width: image.image.map { $0.alignmentRect.width })
        setText(text, font: font, color: color)
    }

    private func setLeading(_ view: NSView, spacing: CGFloat, width: CGFloat? = nil) {
        leading?.removeFromSuperview()
        leading = view
        leadingSpacing = spacing
        leadingLayoutWidth = width ?? view.frame.width
        addSubview(view)
    }

    private var leadingLayoutWidth: CGFloat = 0
    private var leadingSize: NSSize { leading.map { NSSize(width: leadingLayoutWidth, height: $0.frame.height) } ?? .zero }

    override var intrinsicContentSize: NSSize {
        let textSize = label.textSize
        let leadingWidth = leading == nil ? 0 : leadingSize.width + leadingSpacing
        let height = max(textSize.height, leadingSize.height)
        return NSSize(width: ceil((leadingWidth + textSize.width + padding.width * 2) * 2) / 2,
                      height: ceil((height + padding.height * 2) * 2) / 2)
    }

    override func layout() {
        super.layout()
        var x = padding.width
        if let leading {
            leading.frame.origin = NSPoint(x: x, y: ((bounds.height - leadingSize.height) / 2))
            x += leadingSize.width + leadingSpacing
        }
        let size = label.textSize
        placeLabel(label, textRect: NSRect(x: x, y: (bounds.height - size.height) / 2, width: size.width, height: size.height))
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        if let border {
            // SwiftUI strokes on the edge and then clips to the rounded corners: half the line shows.
            path.addClip()
            path.lineWidth = 1
            border.setStroke()
            path.stroke()
        }
    }
}

// MARK: - Volume

/// The vertical volume fader: fills from the bottom; a drag anywhere sets the volume.
/// In input mapping mode a click picks the volume control for the next MIDI or OSC input.
final class DeckVolumeFaderView: DeckModelView {
    static let width: CGFloat = 18

    private let player: PlayerViewModel
    private let midi: MIDIViewModel
    private var hoverArea: NSTrackingArea?
    private var isHovering = false
    private(set) var isEditing = false
    /// Stroked on the fader's edge, half outside it.
    let mappingOutline = DeckPanelBackgroundView(cornerRadius: 4, fill: .clear, border: .clear)

    init(player: PlayerViewModel, midi: MIDIViewModel) {
        self.player = player
        self.midi = midi
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 100))
        mappingOutline.frame = bounds
        addSubview(mappingOutline)
        player.$volume
            .sink { [weak self] _ in self?.needsDisplay = true }
            .store(in: &subscriptions)
        observe(midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func reconcile() {
        super.reconcile()
        let store = midi.store
        let action = MIDIAction.volume
        mappingOutline.showMappingOutline(for: action, store: store)
        let help = store.faderHelp(for: action)
        if toolTip != help { toolTip = help }
        needsDisplay = true
    }

    /// Ends a drag the fader can no longer finish, as when it hides.
    func endEditing() {
        guard isEditing else { return }
        isEditing = false
        midi.setLocalEditing(.volume, isEditing: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            endEditing()
            isHovering = false
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovering = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        if midi.isMappingMode {
            midi.selectActionForMapping(.volume)
            return
        }
        drag(to: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEditing else { return }
        drag(to: event)
    }

    override func mouseUp(with event: NSEvent) {
        endEditing()
    }

    private func drag(to event: NSEvent) {
        drag(toY: convert(event.locationInWindow, from: nil).y)
    }

    /// Sets the volume for a pointer `y` points from the top; the top is full volume.
    func drag(toY y: CGFloat) {
        if !isEditing {
            isEditing = true
            midi.setLocalEditing(.volume, isEditing: true)
        }
        player.volume = max(0, min(1, 1 - Float(y / max(bounds.height, 1))))
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width
        let h = bounds.height
        let fillHeight = h * CGFloat(player.volume)

        let track = NSRect(x: 2, y: 0, width: w - 4, height: h)
        let trackPath = NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.5).setFill()
        trackPath.fill()
        NSColor.white.withAlphaComponent(0.15).setStroke()
        trackPath.lineWidth = 1
        trackPath.stroke()

        NSColor.systemCyan.withAlphaComponent(0.4).setFill()
        NSBezierPath(roundedRect: NSRect(x: 2, y: h - fillHeight, width: w - 4, height: fillHeight),
                     xRadius: 3, yRadius: 3).fill()

        let knobY = max(1, min(h - 5, h - fillHeight))
        (isHovering ? NSColor.systemCyan : NSColor.white.withAlphaComponent(0.8)).setFill()
        NSBezierPath(roundedRect: NSRect(x: 1, y: knobY, width: w - 2, height: 4), xRadius: 2, yRadius: 2).fill()
    }
}

// MARK: - Audio output

/// Opens the deck's audio output picker: a speaker and a chevron, cyan once the deck has its own output.
/// It can't be mapped, so it has no border, but over the video it keeps the volume fader's dark backing.
final class DeckAudioOutputButton: RoundedControlButton {
    static let size = NSSize(width: 35, height: 26)
    /// The width on a mini deck, whose audio row is 20 points tall.
    static let compactWidth: CGFloat = 32

    var isCustomOutput = false { didSet { if isCustomOutput != oldValue { refresh() } } }
    var isPopoverShown = false { didSet { if isPopoverShown != oldValue { refresh() } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        imagePosition = .imageOnly
        borderWidth = 0
        borderColor = .clear
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { Self.size }

    /// When the current or last click on the button went down.
    private(set) var pressTimestamp: TimeInterval?

    override func mouseDown(with event: NSEvent) {
        pressTimestamp = event.timestamp
        super.mouseDown(with: event)
    }

    override func hoverDidChange() { refresh() }

    private func refresh() {
        let lit = isHovering || isPopoverShown
        image = DeckShadowedSymbols.output(custom: isCustomOutput)
        fillColor = .black.withAlphaComponent(lit ? 0.65 : 0.5)
    }
}

/// The audio buttons' symbols, each in its SwiftUI frame with a soft shadow below it.
@MainActor
enum DeckShadowedSymbols {
    private static var cache: [String: NSImage] = [:]
    /// Room around the frame for the shadow.
    private static let margin: CGFloat = 3

    static func mute(_ muted: Bool) -> NSImage {
        image(key: "mute-\(muted)", size: NSSize(width: 18, height: 14)) {
            draw(muted ? "speaker.slash.fill" : "speaker.fill", pointSize: 12, weight: .semibold,
                 color: muted ? .systemRed.withAlphaComponent(0.95) : .white.withAlphaComponent(0.85),
                 in: NSRect(x: 0, y: 0, width: 18, height: 14))
        }
    }

    static func output(custom: Bool) -> NSImage {
        image(key: "output-\(custom)", size: NSSize(width: 27, height: 14)) {
            draw(custom ? "hifispeaker.fill" : "hifispeaker", pointSize: 10, weight: .semibold,
                 color: custom ? .systemCyan.withAlphaComponent(0.95) : .white.withAlphaComponent(0.85),
                 in: NSRect(x: 0, y: 0, width: 18, height: 14))
            draw("chevron.down", pointSize: 7, weight: .bold,
                 color: custom ? .systemCyan.withAlphaComponent(0.9) : .white.withAlphaComponent(0.8),
                 in: NSRect(x: 20, y: 0, width: 7, height: 14))
        }
    }

    private static func image(key: String, size: NSSize, draw: @escaping () -> Void) -> NSImage {
        if let image = cache[key] { return image }
        let full = NSSize(width: size.width + margin * 2, height: size.height + margin * 2)
        let image = NSImage(size: full, flipped: true) { _ in
            NSGraphicsContext.current?.cgContext.translateBy(x: margin, y: margin)
            let shadow = NSShadow()
            shadow.shadowColor = .black.withAlphaComponent(0.45)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            draw()
            return true
        }
        cache[key] = image
        return image
    }

    private static func draw(_ symbol: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor, in frame: NSRect) {
        SymbolImageCache.draw(symbol, pointSize: pointSize, weight: weight, color: color, centeredIn: frame, scale: 2)
    }
}
