import AppKit
import Combine

/// The zoomed waveform that scrolls under a fixed playhead. Holding it nudges the speed while
/// playing; while paused its edges nudge and its middle scratches. A routed web video, which has
/// no waveform, shows speed controls in its place.
final class DeckWaveformStripView: NSView {
    static let minimumHeight: CGFloat = 15
    static let maximumHeight: CGFloat = 80
    private static let edgeWidth: CGFloat = 44
    private static let hintShownKey = DeckTutorialState.shownKey
    static let background = NSColor(srgbRed: 0.05, green: 0.05, blue: 0.07, alpha: 1)

    private let player: PlayerViewModel
    private let midi: MIDIViewModel
    private var subscriptions: Set<AnyCancellable> = []
    private var needsReconcile = false

    private(set) var waveform: WaveformData?
    /// Seconds of audio the strip spans at 1×.
    private(set) var visibleSeconds: Double
    /// Off in the Dual Deck window, whose header zooms both decks. In its minimal view one deck has
    /// them, for both (`onChangeZoom`).
    var showsZoomButtons = true {
        didSet { if showsZoomButtons != oldValue { reconcile() } }
    }
    /// What the zoom buttons do instead of zooming this waveform alone.
    var onChangeZoom: ((_ steps: Int) -> Void)?
    /// The speed controls came or went; the zoom buttons are not there with them.
    var onSpeedPadChange: () -> Void = {}
    private var wasSpeedPadShown = false
    /// How far the middle is from the strip's own: in the Dual Deck window it is the window's, where
    /// the deck's number takes room before the strip.
    var middleOffset: CGFloat = 0 {
        didSet {
            guard middleOffset != oldValue else { return }
            speedPad.middleOffset = middleOffset
            needsLayout = true
            reconcile()
        }
    }
    /// The nudge rate the strip's own drag holds; 1 when none.
    private(set) var currentRate: Float = 1
    private var scratchStartPosition: Double = 0
    private var scratchVisibleFraction: Double = 0
    private(set) var isScratchDragging = false
    private var dragStartX: CGFloat?
    private var wasWaveformEmpty: Bool?

    private var metalView: WaveformMetalView?
    private let playheadHost = DeckLayerHostView()
    let playheadLayer = CALayer()
    private(set) lazy var speedPad = DeckWebSpeedPadView(player: player)
    private(set) lazy var mappingOverlay = DeckJogMappingOverlayView(midi: midi)
    private let slowIndicator = DeckWaveformStripView.indicator("◀")
    private let fastIndicator = DeckWaveformStripView.indicator("▶")
    let hint = DeckHintOverlayView(cornerRadius: 4, opacity: 0.75)
    let zoomLabel = NSTextField(labelWithString: "")
    /// − and +, drawn like the Playlist window's toolbar buttons.
    let zoomOutButton = ToolbarControlButton(symbol: "minus", pointSize: 10, weight: .medium,
                                             size: DeckWaveformStripView.zoomButtonSize)
    let zoomInButton = ToolbarControlButton(symbol: "plus", pointSize: 10, weight: .medium,
                                            size: DeckWaveformStripView.zoomButtonSize)
    private var zoomLabelHide: DispatchWorkItem?

    init(player: PlayerViewModel, midi: MIDIViewModel, waveform: AnyPublisher<WaveformData?, Never>) {
        self.player = player
        self.midi = midi
        visibleSeconds = WaveformZoom.stored()
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: Self.maximumHeight))
        wantsLayer = true
        layer?.backgroundColor = Self.background.cgColor
        layer?.cornerRadius = 4
        layer?.masksToBounds = true

        playheadLayer.backgroundColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor
        playheadLayer.shadowColor = NSColor.systemRed.cgColor
        playheadLayer.shadowOpacity = 0.5
        playheadLayer.shadowRadius = 3
        playheadLayer.shadowOffset = .zero
        playheadLayer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        playheadHost.layer?.addSublayer(playheadLayer)

        zoomLabel.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        zoomLabel.textColor = .white.withAlphaComponent(0.5)
        zoomLabel.alphaValue = 0
        zoomOutButton.onPress = { [weak self] in self?.pressZoom(steps: 1) }
        zoomInButton.onPress = { [weak self] in self?.pressZoom(steps: -1) }

        hint.setContent(DeckHintColumnsView(columns: [
            DeckHintColumnsView.column([
                ("◀ SLOW", .monospacedSystemFont(ofSize: 13, weight: .bold), .white),
                ("Hold to slow down", .systemFont(ofSize: 10), .white.withAlphaComponent(0.6)),
            ], spacing: 4),
            DeckHintColumnsView.column([
                ("Hold left/right while playing", .systemFont(ofSize: 11, weight: .semibold), .white),
            ], spacing: 6),
            DeckHintColumnsView.column([
                ("FAST ▶", .monospacedSystemFont(ofSize: 13, weight: .bold), .white),
                ("Hold to speed up", .systemFont(ofSize: 10), .white.withAlphaComponent(0.6)),
            ], spacing: 4),
        ]))
        hint.onClick = { [weak self] in self?.dismissHint() }

        for view in [playheadHost, speedPad, mappingOverlay, slowIndicator, fastIndicator, hint,
                     zoomLabel, zoomOutButton, zoomInButton] {
            addSubview(view)
        }
        hint.setShown(!UserDefaults.standard.bool(forKey: Self.hintShownKey), animated: false)

        subscribe(waveform: waveform)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    private static func indicator(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 10, weight: .bold)
        label.textColor = .white.withAlphaComponent(0.5)
        label.alignment = .center
        return label
    }

    private static let zoomButtonSize = PlaylistWindowLayout.toolbarButtonSize

    // MARK: Model

    private func subscribe(waveform: AnyPublisher<WaveformData?, Never>) {
        let changed: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        waveform.sink { [weak self] data in
            self?.waveform = data
            self?.setNeedsReconcile()
        }.store(in: &subscriptions)
        player.$playbackState.sink(receiveValue: changed).store(in: &subscriptions)
        player.$browserVideoLinked.sink(receiveValue: changed).store(in: &subscriptions)
        midi.mappingChanges.sink(receiveValue: changed).store(in: &subscriptions)
        AppSettings.shared.$waveformColorStyle.sink(receiveValue: changed).store(in: &subscriptions)
        AppSettings.shared.$waveformPlayheadPosition.sink { [weak self] _ in
            self?.needsLayout = true
            self?.setNeedsReconcile()
        }.store(in: &subscriptions)

        let center = NotificationCenter.default
        center.publisher(for: .showWaveformHint).sink { [weak self] _ in
            self?.hint.setShown(true, animated: true)
            self?.setNeedsReconcile()
        }.store(in: &subscriptions)
        center.publisher(for: .dismissWaveformHint).sink { [weak self] _ in
            self?.hint.setShown(false, animated: true)
            self?.setNeedsReconcile()
        }.store(in: &subscriptions)
    }

    /// `@Published` sends before the value is stored, so the strip reads it on the next turn.
    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    /// How far across the strip the playhead sits.
    private static var playheadFraction: Double { AppSettings.shared.waveformPlayheadPosition.fraction }
    /// In points from there. A playhead toward the left has no middle to keep to.
    private var playheadOffset: CGFloat { AppSettings.shared.waveformPlayheadPosition == .center ? middleOffset : 0 }
    private var middleX: CGFloat { bounds.width / 2 + middleOffset }

    private var hasWaveform: Bool { !(waveform?.isEmpty ?? true) }
    private var isPaused: Bool { player.playbackState != .playing }

    /// A routed web video has no waveform, so the strip shows its speed controls instead.
    var showsWebSpeedPad: Bool {
        (waveform?.samples.isEmpty ?? true) && player.browserVideoLinked && !midi.isMappingMode
    }

    func reconcile() {
        needsReconcile = false
        let isEmpty = waveform?.samples.isEmpty ?? true
        if let wasWaveformEmpty, wasWaveformEmpty != isEmpty, !isEmpty,
           !UserDefaults.standard.bool(forKey: Self.hintShownKey) {
            hint.setShown(true, animated: true)
        }
        wasWaveformEmpty = isEmpty

        if let renderer = player.renderer, let waveform, !waveform.isEmpty {
            if metalView == nil {
                let view = WaveformMetalView(renderer: renderer, player: player)
                view.frame = bounds
                addSubview(view, positioned: .below, relativeTo: playheadHost)
                metalView = view
            }
            metalView?.update(waveform: waveform, visibleSeconds: visibleSeconds,
                              colorStyle: AppSettings.shared.waveformColorStyle,
                              playheadFraction: Self.playheadFraction, playheadOffset: playheadOffset)
        } else if let metalView {
            metalView.removeFromSuperview()
            self.metalView = nil
        }
        playheadHost.isHidden = !hasWaveform

        let isMappingMode = midi.isMappingMode
        let padShown = showsWebSpeedPad
        speedPad.isHidden = !padShown
        speedPad.pressedRate = currentRate == 1 ? nil : currentRate
        mappingOverlay.isHidden = !isMappingMode
        let indicatorsShown = isPaused && !isMappingMode && !padShown
        slowIndicator.isHidden = !indicatorsShown
        fastIndicator.isHidden = !indicatorsShown
        let zoomShown = !padShown && !hint.isShown && !isMappingMode
        zoomLabel.isHidden = !zoomShown
        zoomOutButton.isHidden = !zoomShown || !showsZoomButtons
        zoomInButton.isHidden = !zoomShown || !showsZoomButtons
        if padShown != wasSpeedPadShown {
            wasSpeedPadShown = padShown
            onSpeedPadChange()
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height
        metalView?.frame = bounds
        playheadHost.frame = bounds
        playheadLayer.frame = CGRect(x: (width * Self.playheadFraction + playheadOffset - 1).rounded(), y: 0,
                                     width: 2, height: height)
        speedPad.frame = bounds
        mappingOverlay.frame = bounds
        hint.frame = bounds
        for (label, x) in [(slowIndicator, 0), (fastIndicator, width - Self.edgeWidth)] {
            let size = label.fittingSize
            label.frame = NSRect(x: x + ((Self.edgeWidth - size.width) / 2).rounded(),
                                 y: ((height - size.height) / 2).rounded(),
                                 width: size.width, height: size.height)
        }
        let button = Self.zoomButtonSize
        zoomInButton.frame = NSRect(x: width - button.width, y: 0, width: button.width, height: button.height)
        zoomOutButton.frame = NSRect(x: zoomInButton.frame.minX - ToolbarButtonLook.spacing - button.width, y: 0,
                                     width: button.width, height: button.height)
        layoutZoomLabel()
    }

    private func layoutZoomLabel() {
        let size = zoomLabel.fittingSize
        zoomLabel.frame = zoomLabel.frame(forAlignmentRect: NSRect(
            x: 6, y: ((Self.zoomButtonSize.height - size.height) / 2).rounded(),
            width: zoomLabel.alignmentRect(forFrame: NSRect(origin: .zero, size: size)).width,
            height: size.height))
    }

    // MARK: Zoom

    /// Zooms to `seconds` without the label, as when it joins another deck's strip.
    func show(seconds: Double) {
        visibleSeconds = seconds
        if let waveform, !waveform.isEmpty {
            metalView?.update(waveform: waveform, visibleSeconds: visibleSeconds,
                              colorStyle: AppSettings.shared.waveformColorStyle,
                              playheadFraction: Self.playheadFraction, playheadOffset: playheadOffset)
        }
    }

    private func pressZoom(steps: Int) {
        if let onChangeZoom { onChangeZoom(steps) } else { changeZoom(steps: steps) }
    }

    /// Positive steps show more seconds.
    func changeZoom(steps: Int) {
        show(seconds: WaveformZoom.step(visibleSeconds, by: steps))
        UserDefaults.standard.set(visibleSeconds, forKey: WaveformZoom.defaultsKey)
        zoomLabel.stringValue = WaveformZoom.label(visibleSeconds)
        layoutZoomLabel()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            zoomLabel.animator().alphaValue = 1
        }
        zoomLabelHide?.cancel()
        let hide = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self?.zoomLabel.animator().alphaValue = 0
            }
        }
        zoomLabelHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: hide)
    }

    // MARK: Hint

    private func dismissHint() {
        hint.setShown(false, animated: true)
        UserDefaults.standard.set(true, forKey: Self.hintShownKey)
        NotificationCenter.default.post(name: .dismissWaveformHint, object: nil)
        reconcile()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        beginDrag(atX: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseDragged(with event: NSEvent) {
        continueDrag(toX: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        finishInteraction()
    }

    func beginDrag(atX x: CGFloat) {
        // A drag whose mouse-up never came ends here.
        if dragStartX != nil { finishInteraction() }
        dragStartX = x
        continueDrag(toX: x)
    }

    func continueDrag(toX x: CGFloat) {
        guard let startX = dragStartX else { return }
        let width = bounds.width
        guard width > 0 else { return }
        let onEdge = startX < Self.edgeWidth || startX > width - Self.edgeWidth

        if isPaused && onEdge {
            // Paused + edge zone: rate change.
            hold(rate: startX < width / 2 ? AppSettings.shared.slowRate : AppSettings.shared.fastRate)
        } else if isPaused {
            // Paused + center: scratch with audio.
            if !isScratchDragging {
                isScratchDragging = true
                scratchStartPosition = player.normalizedPosition
                let mediaDuration = player.durationSeconds
                if let metalView, mediaDuration > 0 {
                    // The seconds the strip spans, more at a faster tempo, as a
                    // fraction of the media the position is a fraction of.
                    let span = metalView.drawnSpanSeconds
                    scratchVisibleFraction = (span > 0 ? span : visibleSeconds) / mediaDuration
                } else {
                    // No waveform (a routed web video): the strip spans about 10 seconds.
                    let duration = player.durationSeconds
                    scratchVisibleFraction = duration > 0 ? min(1, 10 / duration) : 0
                }
                player.startScratch()
            }
            let dragDelta = Double(x - startX) / Double(width)
            player.scratchSeek(toNormalized: max(0, min(1, scratchStartPosition - dragDelta * scratchVisibleFraction)))
        } else {
            // Playing: the half under the pointer nudges.
            hold(rate: x < middleX ? AppSettings.shared.slowRate : AppSettings.shared.fastRate)
        }
    }

    private func hold(rate: Float) {
        guard currentRate != rate else { return }
        currentRate = rate
        player.setRate(rate)
        speedPad.pressedRate = rate == 1 ? nil : rate
    }

    func finishInteraction() {
        dragStartX = nil
        if isScratchDragging { player.endScratch() }
        isScratchDragging = false
        scratchVisibleFraction = 0
        if currentRate != 1 {
            currentRate = 1
            player.setRate(1)
            speedPad.pressedRate = nil
        }
    }

    /// Right-click anywhere toggles a marker at the playhead.
    override func rightMouseDown(with event: NSEvent) { rightClick() }

    func rightClick() {
        player.toggleMarker(at: player.normalizedPosition)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            finishInteraction()
            // The deck keeps the strip while another scene shows; it comes back without the
            // zoom it last showed.
            zoomLabelHide?.cancel()
            zoomLabelHide = nil
            zoomLabel.layer?.removeAllAnimations()
            zoomLabel.alphaValue = 0
        }
    }
}

// MARK: - Web video speed pad

/// Speed controls drawn where a routed web video's waveform would be. The zones match the strip's
/// gestures: while playing, holding the left or right half nudges slower or faster; while paused,
/// the edges nudge and dragging the middle scrubs.
final class DeckWebSpeedPadView: NSView {
    private let player: PlayerViewModel
    private var subscriptions: Set<AnyCancellable> = []
    private var needsRefresh = false
    /// The nudge the strip's own drag is holding, if any.
    var pressedRate: Float? {
        didSet { if pressedRate != oldValue { needsDisplay = true } }
    }
    /// As the strip's.
    var middleOffset: CGFloat = 0 {
        didSet { if middleOffset != oldValue { needsDisplay = true } }
    }
    private var tintedSymbols: [String: NSImage] = [:]

    init(player: PlayerViewModel) {
        self.player = player
        super.init(frame: .zero)
        let changed: (Any) -> Void = { [weak self] _ in self?.setNeedsRefresh() }
        player.$playbackState.sink(receiveValue: changed).store(in: &subscriptions)
        player.$activeNudgeRate.sink(receiveValue: changed).store(in: &subscriptions)
        player.$currentRate.sink(receiveValue: changed).store(in: &subscriptions)
        player.$durationSeconds.sink(receiveValue: changed).store(in: &subscriptions)
        player.$browserVideoSeekable.sink(receiveValue: changed).store(in: &subscriptions)
        player.$isVideoLoaded.sink(receiveValue: changed).store(in: &subscriptions)
        AppSettings.shared.$slowRate.sink(receiveValue: changed).store(in: &subscriptions)
        AppSettings.shared.$fastRate.sink(receiveValue: changed).store(in: &subscriptions)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    // Clicks belong to the strip.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func setNeedsRefresh() {
        guard !needsRefresh else { return }
        needsRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsRefresh else { return }
            self.needsRefresh = false
            self.needsDisplay = true
        }
    }

    private enum Side { case slow, fast }

    private var isPlaying: Bool { player.playbackState == .playing }
    private var nudgeRate: Float? { pressedRate ?? player.activeNudgeRate }

    private func isActive(_ side: Side) -> Bool {
        guard let rate = nudgeRate else { return false }
        return side == .slow ? rate < 1 : rate > 1
    }

    private static func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = font.fontDescriptor.withDesign(.rounded) else { return font }
        return NSFont(descriptor: descriptor, size: size) ?? font
    }

    private func symbol(_ name: String, color: NSColor) -> NSImage? {
        let key = "\(name)|\(color)"
        if let image = tintedSymbols[key] { return image }
        guard let base = SymbolImageCache.image(name, pointSize: 10, weight: .bold) else { return nil }
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        tintedSymbols[key] = image
        return image
    }

    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width
        let height = bounds.height
        let edgeWidth = min(44, width / 3)
        let slowWidth = isPlaying ? width / 2 + middleOffset : edgeWidth
        let fastWidth = isPlaying ? width - slowWidth : edgeWidth
        let compact = height < 40
        drawZone(.slow, rect: NSRect(x: 0, y: 0, width: slowWidth, height: height), compact: compact)
        drawZone(.fast, rect: NSRect(x: width - fastWidth, y: 0, width: fastWidth, height: height), compact: compact)
        drawReadout(maxWidth: isPlaying ? width * 0.4 : max(0, width - edgeWidth * 2 - 8), compact: compact)
    }

    private func drawZone(_ side: Side, rect: NSRect, compact: Bool) {
        let active = isActive(side)
        (active ? NSColor.systemOrange.withAlphaComponent(0.28) : NSColor.white.withAlphaComponent(0.035)).setFill()
        rect.fill()
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSRect(x: side == .slow ? rect.maxX - 1 : rect.minX, y: 0, width: 1, height: rect.height).fill()

        let color: NSColor = active ? .systemOrange : .white.withAlphaComponent(0.45)
        guard let icon = symbol(side == .slow ? "backward.fill" : "forward.fill", color: color) else { return }
        guard isPlaying else {
            icon.draw(in: NSRect(x: (rect.midX - icon.size.width / 2).rounded(),
                                 y: (rect.midY - icon.size.height / 2).rounded(),
                                 width: icon.size.width, height: icon.size.height))
            return
        }
        let settings = AppSettings.shared
        let title = NSAttributedString(string: side == .slow ? "SLOW" : "FAST", attributes: [
            .font: Self.rounded(10, .bold), .foregroundColor: color,
        ])
        let rate = NSAttributedString(
            string: String(format: "%.2f×", side == .slow ? settings.slowRate : settings.fastRate),
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 9, weight: .medium),
                         .foregroundColor: color.withAlphaComponent(color.alphaComponent * 0.7)])
        let titleSize = title.size()
        let rateSize = compact ? .zero : rate.size()
        let textWidth = max(titleSize.width, rateSize.width)
        let textHeight = titleSize.height + (compact ? 0 : 1 + rateSize.height)
        let contentWidth = icon.size.width + 5 + textWidth
        let inner = rect.insetBy(dx: 10, dy: 0)
        let startX = side == .slow ? inner.minX : inner.maxX - contentWidth
        let iconX = side == .slow ? startX : startX + textWidth + 5
        let textX = side == .slow ? startX + icon.size.width + 5 : startX
        icon.draw(in: NSRect(x: iconX, y: (rect.midY - icon.size.height / 2).rounded(),
                             width: icon.size.width, height: icon.size.height))
        var y = (rect.midY - textHeight / 2).rounded()
        let alignX: (CGFloat) -> CGFloat = { side == .slow ? textX : textX + textWidth - $0 }
        title.draw(at: NSPoint(x: alignX(titleSize.width), y: y))
        if !compact {
            y += titleSize.height + 1
            rate.draw(at: NSPoint(x: alignX(rateSize.width), y: y))
        }
    }

    private var hintText: String {
        if isPlaying { return "HOLD ◀ ▶ TO NUDGE" }
        return player.hasSeekableTimeline ? "DRAG TO SCRUB" : "PAUSED"
    }

    private func drawReadout(maxWidth: CGFloat, compact: Bool) {
        let rate = player.currentRate
        let isShifted = abs(rate - 1) > 0.0001
        let rateText = String(format: "%.2f×", rate)
        let rateSize: CGFloat = compact ? 11 : 17
        let padding: CGFloat = 8
        let monoFont = NSFont.monospacedSystemFont(ofSize: rateSize, weight: .bold)
        let rateColor: NSColor = isShifted ? .systemOrange : .white.withAlphaComponent(0.85)
        var rateString = NSAttributedString(string: rateText, attributes: [.font: monoFont, .foregroundColor: rateColor])
        var hintString = NSAttributedString(string: hintText, attributes: [
            .font: Self.rounded(8, .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.4),
        ])
        // Shrink to fit, down to 60%.
        let natural = max(rateString.size().width, compact ? 0 : hintString.size().width)
        let room = maxWidth - padding * 2
        let scale = natural > 0 && room < natural ? max(0.6, room / natural) : 1
        if scale < 1 {
            rateString = NSAttributedString(string: rateText, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: rateSize * scale, weight: .bold), .foregroundColor: rateColor,
            ])
            hintString = NSAttributedString(string: hintText, attributes: [
                .font: Self.rounded(8 * scale, .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.4),
            ])
        }
        let rateBox = rateString.size()
        let hintBox = compact ? .zero : hintString.size()
        let contentWidth = min(room, max(rateBox.width, hintBox.width))
        let contentHeight = rateBox.height + (compact ? 0 : 2 + hintBox.height)
        let verticalPadding: CGFloat = compact ? 1 : 4
        let box = NSRect(x: (bounds.width / 2 + middleOffset - contentWidth / 2 - padding).rounded(),
                         y: ((bounds.height - contentHeight) / 2 - verticalPadding).rounded(),
                         width: contentWidth + padding * 2, height: contentHeight + verticalPadding * 2)
        let path = NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5)
        DeckWaveformStripView.background.withAlphaComponent(0.92).setFill()
        path.fill()
        (isShifted ? NSColor.systemOrange.withAlphaComponent(0.5) : NSColor.white.withAlphaComponent(0.1)).setStroke()
        let stroke = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        stroke.lineWidth = 1
        stroke.stroke()
        NSGraphicsContext.saveGraphicsState()
        box.insetBy(dx: padding, dy: 0).clip()
        rateString.draw(at: NSPoint(x: (box.midX - rateBox.width / 2).rounded(), y: box.minY + verticalPadding))
        if !compact {
            hintString.draw(at: NSPoint(x: (box.midX - hintBox.width / 2).rounded(),
                                        y: box.minY + verticalPadding + rateBox.height + 2))
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Mapping overlay

/// Shown over the strip in input mapping mode: SLOW, the two jog wheels and FAST.
final class DeckJogMappingOverlayView: NSView {
    let slowButton: MappableControlButton
    let fastButton: MappableControlButton
    let jogButtons: [DeckJogMappingButton]

    init(midi: MIDIViewModel) {
        slowButton = MappableControlButton(action: .nudgeSlow, midi: midi) {}
        fastButton = MappableControlButton(action: .nudgeFast, midi: midi) {}
        jogButtons = [
            DeckJogMappingButton(action: .jogWheel, title: "JOG (NORMAL)", midi: midi),
            DeckJogMappingButton(action: .jogRing, title: "JOG (RING)", midi: midi),
        ]
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        layer?.cornerRadius = 4
        slowButton.setText("◀ SLOW", font: .systemFont(ofSize: 11, weight: .bold))
        fastButton.setText("FAST ▶", font: .systemFont(ofSize: 11, weight: .bold))
        // These buttons fill their frames, border included.
        slowButton.bordersInside = true
        fastButton.bordersInside = true
        ([slowButton, fastButton] + jogButtons).forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Only the buttons take clicks; the gaps belong to the strip.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func layout() {
        super.layout()
        let inner = bounds.insetBy(dx: 6, dy: 2)
        let jogWidth = max(72, min(110, bounds.width * 0.24))
        let sideWidth = max(24, (inner.width - jogWidth - 16) / 2)
        let buttonHeight = max(26, inner.height)
        let buttonY = (inner.midY - buttonHeight / 2).rounded()
        slowButton.frame = NSRect(x: inner.minX, y: buttonY, width: sideWidth, height: buttonHeight)
        fastButton.frame = NSRect(x: inner.maxX - sideWidth, y: buttonY, width: sideWidth, height: buttonHeight)
        let jogX = inner.minX + sideWidth + 8
        var y = (inner.midY - (18 * 2 + 2) / 2).rounded()
        for button in jogButtons {
            button.frame = NSRect(x: jogX, y: y, width: jogWidth, height: 18)
            y += 18 + 2
        }
    }
}

/// Picks a jog wheel for mapping along with how the controller encodes its turns.
final class DeckJogMappingButton: RoundedControlButton {
    let mappingAction: MIDIAction
    let titleText: String
    let midi: MIDIViewModel
    private var subscriptions: Set<AnyCancellable> = []
    private var needsRefresh = false

    init(action: MIDIAction, title: String, midi: MIDIViewModel) {
        mappingAction = action
        titleText = title
        self.midi = midi
        super.init(frame: NSRect(x: 0, y: 0, width: 72, height: 18))
        bordersInside = true
        midi.mappingChanges
            .sink { [weak self] in self?.setNeedsRefresh() }
            .store(in: &subscriptions)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setNeedsRefresh() {
        guard !needsRefresh else { return }
        needsRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsRefresh else { return }
            self.refresh()
        }
    }

    override func hoverDidChange() { refresh() }

    func refresh() {
        needsRefresh = false
        let store = midi.store
        let isPending = store.pendingAction == mappingAction
        let hasMapping = store.hasMapping(for: mappingAction)
        if isPending {
            fillColor = .systemOrange.withAlphaComponent(0.3)
            borderColor = .systemOrange
        } else if hasMapping {
            fillColor = .systemGreen.withAlphaComponent(isHovering ? 0.25 : 0.12)
            borderColor = .systemGreen.withAlphaComponent(0.6)
        } else {
            fillColor = .systemOrange.withAlphaComponent(isHovering ? 0.15 : 0.08)
            borderColor = .systemOrange.withAlphaComponent(0.4)
        }
        borderWidth = isPending ? 2 : 1
        updateTitle(isPending ? "TURN SLOW ↻" : titleText)
        let help: String
        if isPending {
            help = "Turn the MIDI jog wheel clockwise slowly to assign..."
        } else if let mode = store.midiMapping(for: mappingAction)?.relativeMode {
            help = "\(titleText) — \(mode.displayName)"
        } else {
            help = "CDJ: choose Pioneer CDJ; other devices: try Common DJ controller"
        }
        if toolTip != help { toolTip = help }
    }

    private var shownTitle = ""

    /// Shrinks the text down to 75% when the button is narrow.
    private func updateTitle(_ text: String) {
        shownTitle = text
        let room = bounds.width - 8
        let natural = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold)]).width
        let scale = room > 0 && natural > room ? max(0.75, room / natural) : 1
        setText(text, font: .systemFont(ofSize: 10 * scale, weight: .bold))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged, !shownTitle.isEmpty { updateTitle(shownTitle) }
    }

    private static let modes: [(section: String, items: [(String, MIDIRelativeMode)])] = [
        ("Recommended", [
            ("Pioneer CDJ (NXS / NXS2 / 3000)", .centeredVelocity),
            ("Common DJ controller (65 / 63)", .binaryOffset),
        ]),
        ("Other MIDI formats", [
            ("Relative encoder (1 / 127)", .twosComplement),
            ("Signed encoder (1 / 65)", .signedBit),
            ("Absolute position (0…127)", .absolute),
        ]),
    ]

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for (index, section) in Self.modes.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            menu.addItem(.sectionHeader(title: section.section))
            for (title, mode) in section.items {
                let item = NSMenuItem(title: title, action: #selector(pickMode(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = mode.rawValue
                menu.addItem(item)
            }
        }
        return menu
    }

    override func pressed() {
        makeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
    }

    @objc private func pickMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = MIDIRelativeMode(rawValue: raw) else { return }
        midi.selectJogForMapping(mappingAction, mode: mode)
    }
}
