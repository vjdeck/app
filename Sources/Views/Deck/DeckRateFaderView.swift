import AppKit
import Combine

/// The deck's pitch fader: the rate offset in percent over a vertical track, centered at 0%.
/// Where the system finds beats, the track's tempo at that rate sits above the percent, and
/// changes with the track; under the pointer the percent gives way to buttons that halve and
/// double a tempo found at twice or half the track's. A right-click resets the rate. In input mapping mode a RESET target replaces the readouts and a
/// click on the track picks the fader for the next MIDI or OSC input.
final class DeckRateFaderView: DeckModelView {
    static let width: CGFloat = 38
    private static let hintShownKey = DeckTutorialState.shownKey

    private let player: PlayerViewModel
    private let midi: MIDIViewModel
    private let settings: AppSettings
    let percentLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 8, weight: .semibold), color: .white)
    let bpmLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 9, weight: .bold),
                                    color: .white.withAlphaComponent(0.92))
    /// Keeps a line for the tempo whether or not the track has one, so the track never
    /// changes height when its beats arrive.
    private let showsTempo: Bool
    private var beatGrid: BeatGrid?
    /// The tempo at the deck's rate, which the Dual Deck window shows by itself; empty without beats.
    @Published private(set) var shownBPM = ""
    /// The rate, for the Dual Deck window's minimal view, which has no rate fader.
    @Published private(set) var shownPercent = ""
    /// Which steps the shown tempo has left; nil while it takes none.
    @Published private(set) var shownTempoSteps: TempoSteps?
    /// Off in the Dual Deck window, which has the tempo and its buttons in a place of their own.
    var showsTempoLine = true {
        didSet {
            tempoHoverArea.isHidden = !showsTempoLine
            reconcile()
        }
    }
    /// The track's tempo the readout was last made with.
    private var shownTrackBPM: Double?
    struct TempoSteps: Equatable {
        var halve = false
        var double = false
    }
    /// Whether the grid's tempo can be halved and doubled, worked out once for each grid.
    private var tempoSteps = TempoSteps()
    /// Over the tempo and percent lines: shows the tempo buttons while the pointer is in it.
    let tempoHoverArea = DeckHoverAreaView()
    let halveTempoButton = DeckTempoStepButton(text: "/2", help: "Halve the tempo")
    let doubleTempoButton = DeckTempoStepButton(text: "×2", help: "Double the tempo")
    /// Halves (false) or doubles (true) the shown track's tempo.
    var onStepTempo: (_ doubling: Bool) -> Void = { _ in }
    let resetTarget: DeckRateResetMappingButton
    let track: DeckRateTrackView
    let hint = DeckHintOverlayView(cornerRadius: 0, opacity: 0.88)
    /// Hides the hint in input mapping mode without changing whether it is shown.
    private let hintHost = DeckPassThroughView()
    private let background = DeckPanelBackgroundView(cornerRadius: 6, fill: .black.withAlphaComponent(0.22),
                                                     border: .white.withAlphaComponent(0.07))
    private var hoverArea: NSTrackingArea?

    init(player: PlayerViewModel, midi: MIDIViewModel, settings: AppSettings,
         beatGrid: AnyPublisher<BeatGrid?, Never> = Just(nil).eraseToAnyPublisher(),
         showsTempo: Bool = BeatAnalyzers.system != nil) {
        self.player = player
        self.midi = midi
        self.settings = settings
        self.showsTempo = showsTempo
        resetTarget = DeckRateResetMappingButton(midi: midi)
        track = DeckRateTrackView(player: player, midi: midi, settings: settings)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 100))

        percentLabel.alignment = .center
        bpmLabel.alignment = .center
        hint.setContent(Self.hintText())
        hint.onClick = { [weak self] in self?.dismissHint() }
        hint.onRightClick = { [weak self] in
            self?.resetRate()
            self?.dismissHint()
        }
        hintHost.addSubview(hint)
        halveTempoButton.onPress = { [weak self] in self?.onStepTempo(false) }
        doubleTempoButton.onPress = { [weak self] in self?.onStepTempo(true) }
        tempoHoverArea.addSubview(halveTempoButton)
        tempoHoverArea.addSubview(doubleTempoButton)
        tempoHoverArea.onHoverChange = { [weak self] _ in self?.reconcile() }
        // Under the labels, which take no clicks, so its highlight stays behind the tempo.
        for view in [background, tempoHoverArea, bpmLabel, percentLabel, resetTarget, track, hintHost] as [NSView] {
            addSubview(view)
        }
        hint.setShown(!UserDefaults.standard.bool(forKey: Self.hintShownKey), animated: false)

        observe(player.$basePlaybackRate)
        // Auto Sync moves the tempo in small steps: redraw only when the readout changes.
        player.$sustainedTempo.sink { [weak self] tempo in
            guard let self, self.bpmText(tempo: tempo) != self.bpmLabel.stringValue else { return }
            self.setNeedsReconcile()
        }.store(in: &subscriptions)
        // And as the track goes into a part at another tempo.
        player.playbackClock.changes.sink { [weak self] in
            guard let self, let bpm = self.trackBPM, bpm != self.shownTrackBPM else { return }
            self.setNeedsReconcile()
        }.store(in: &subscriptions)
        observe(settings.$playbackRateRangePercent)
        beatGrid.sink { [weak self] grid in
            self?.beatGrid = grid
            self?.tempoSteps = TempoSteps(halve: grid?.steppingTempo(doubling: false) != nil,
                                          double: grid?.steppingTempo(doubling: true) != nil)
            self?.setNeedsReconcile()
        }.store(in: &subscriptions)
        observe(midi.mappingChanges)
        let center = NotificationCenter.default
        center.publisher(for: .showWaveformHint).sink { [weak self] _ in
            self?.hint.setShown(true, animated: true)
            self?.setNeedsReconcile()
        }.store(in: &subscriptions)
        center.publisher(for: .dismissWaveformHint).sink { [weak self] _ in
            self?.hint.setShown(false, animated: true)
        }.store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// RATE FADER, a short rule, then RIGHT CLICK RESET with RESET in orange.
    private static func hintText() -> NSView {
        let font = NSFont.monospacedSystemFont(ofSize: 8, weight: .bold)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 1
        for (text, color) in [("RATE", NSColor.white), ("FADER", .white)] {
            stack.addArrangedSubview(DeckPassiveLabel(text, font: font, color: color))
        }
        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = .white.withAlphaComponent(0.25)
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.widthAnchor.constraint(equalToConstant: 18).isActive = true
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        stack.addArrangedSubview(rule)
        // The rule has 2 points of padding above and below.
        stack.setCustomSpacing(3, after: stack.arrangedSubviews[1])
        stack.setCustomSpacing(3, after: rule)
        for (text, color) in [("RIGHT", NSColor.white), ("CLICK", .white), ("RESET", .systemOrange)] {
            stack.addArrangedSubview(DeckPassiveLabel(text, font: font, color: color))
        }
        return stack
    }

    /// The track's own tempo where the deck is in it; nil without beats.
    private var trackBPM: Double? {
        guard showsTempo else { return nil }
        return beatGrid?.tempos.bpm(at: player.currentTimeSeconds)
    }

    /// The track's tempo at the deck's: empty without beats.
    private func bpmText(tempo: Double) -> String {
        trackBPM.map { String(format: "%.1f", $0 * tempo) } ?? ""
    }

    private var pitchPercent: Float {
        (player.basePlaybackRate - DeckPlaybackRate.defaultRate) * 100
    }

    private static func isDefault(_ percent: Float) -> Bool { abs(percent) < 0.05 }
    var isAtDefaultRate: Bool { Self.isDefault(pitchPercent) }

    override func reconcile() {
        super.reconcile()
        let isMappingMode = midi.isMappingMode
        let percent = pitchPercent
        let percentText = String(format: "%+.1f%%", percent)
        setPercentText(percentText)
        if shownPercent != percentText { shownPercent = percentText }
        percentLabel.textColor = Self.isDefault(percent) ? .white.withAlphaComponent(0.7) : .systemOrange
        shownTrackBPM = trackBPM
        let bpm = bpmText(tempo: player.sustainedTempo)
        setText(bpm, of: bpmLabel, fontSize: Self.bpmFontSize, weight: .bold)
        if shownBPM != bpm { shownBPM = bpm }
        let steps = isMappingMode || bpm.isEmpty || beatGrid?.record == nil ? nil : tempoSteps
        if shownTempoSteps != steps { shownTempoSteps = steps }
        bpmLabel.isHidden = !showsTempoLine || isMappingMode || bpm.isEmpty
        let showsTempoSteps = tempoHoverArea.isHovering && !bpmLabel.isHidden && steps != nil
        percentLabel.isHidden = isMappingMode || showsTempoSteps
        halveTempoButton.isHidden = !showsTempoSteps
        doubleTempoButton.isHidden = !showsTempoSteps
        halveTempoButton.isEnabled = tempoSteps.halve
        doubleTempoButton.isEnabled = tempoSteps.double
        tempoHoverArea.highlightsTop = showsTempoSteps
        resetTarget.isHidden = !isMappingMode
        resetTarget.refresh()
        hintHost.isHidden = isMappingMode
        track.refresh()
        let reach = DeckPlaybackRate.reachLabel(for: settings.playbackRateRange)
        let help = "Playback rate \(reach) · Right-click to reset to 0%"
        if toolTip != help { toolTip = help }
        needsLayout = true
    }

    private static let percentFontSize: CGFloat = 8
    private static let bpmFontSize: CGFloat = 9
    /// The height of a line of 9-point bold digits, whether or not one is shown.
    private static let bpmLineHeight: CGFloat = DeckPassiveLabel(
        "0", font: .monospacedSystemFont(ofSize: bpmFontSize, weight: .bold), color: .white).textSize.height
    /// The height of a line of 8-point semibold digits at full size: a readout shrunk to fit
    /// keeps this line, so the track never moves when the percent gains a digit.
    private static let percentLineHeight: CGFloat = DeckPassiveLabel(
        "0", font: .monospacedSystemFont(ofSize: percentFontSize, weight: .semibold), color: .white).textSize.height
    /// The widest a readout runs: the panel less 3 points a side, wider than the track so
    /// a two-digit percent such as +10.0% keeps its full size.
    private static let readoutWidth: CGFloat = width - 6

    private func setPercentText(_ text: String) {
        setText(text, of: percentLabel, fontSize: Self.percentFontSize, weight: .semibold)
    }

    /// Shrinks a readout to fit the fader, down to 75%, like SwiftUI's minimum scale factor.
    private func setText(_ text: String, of label: DeckPassiveLabel, fontSize: CGFloat, weight: NSFont.Weight) {
        guard text != label.stringValue else { return }
        label.stringValue = text
        let available = Self.readoutWidth
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: weight)
        label.font = font
        // The glyphs' own width: a centered label's fitting size adds a few points of padding.
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        if width > available {
            let size = max(fontSize * 0.75, fontSize * available / width)
            label.font = .monospacedSystemFont(ofSize: size, weight: weight)
        }
    }

    private func resetRate() {
        player.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
    }

    private func dismissHint() {
        hint.setShown(false, animated: true)
        UserDefaults.standard.set(true, forKey: Self.hintShownKey)
        NotificationCenter.default.post(name: .dismissWaveformHint, object: nil)
    }

    override func rightMouseDown(with event: NSEvent) {
        resetRate()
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

    override func mouseEntered(with event: NSEvent) { track.isHovering = true }
    override func mouseExited(with event: NSEvent) { track.isHovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            track.isHovering = false
            track.endEditing()
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let inset: CGFloat = 5
        let content = bounds.insetBy(dx: inset, dy: inset)
        // The readout is a line of 8-point text; the RESET target is 14 points tall.
        // SwiftUI gives this line of text a point more than AppKit and draws it that much lower
        // (measured against the SwiftUI fader). The tempo takes a line of 9-point text above it.
        let percentHeight = ceil(Self.percentLineHeight) + 1
        let bpmHeight = showsTempo && showsTempoLine ? ceil(Self.bpmLineHeight) : 0
        let topHeight: CGFloat = midi.isMappingMode ? 14 : bpmHeight + percentHeight
        resetTarget.place(in: NSRect(x: content.minX, y: content.minY, width: content.width, height: 14))
        // A readout shrunk to fit stays centered on its full-size line. Its field keeps its
        // whole fitting width, padding included, so the centered glyphs sit on the fader's middle.
        let bpmSize = bpmLabel.textSize
        placeLabel(bpmLabel, textRect: NSRect(x: content.midX - bpmSize.width / 2,
                                              y: content.minY + (Self.bpmLineHeight - bpmSize.height) / 2,
                                              width: bpmSize.width, height: bpmSize.height))
        // Without a tempo the percent sits in the middle of both lines.
        let percentTop = bpmLabel.isHidden ? content.minY + bpmHeight / 2 : content.minY + bpmHeight
        let size = percentLabel.textSize
        placeLabel(percentLabel, textRect: NSRect(x: content.midX - size.width / 2,
                                                  y: percentTop + 1 + (Self.percentLineHeight - size.height) / 2,
                                                  width: size.width, height: size.height))
        // The tempo buttons take the percent's line, halves of its width.
        let stepTop = content.minY + bpmHeight
        let stepWidth = (content.width - 2) / 2
        halveTempoButton.place(in: NSRect(x: content.minX, y: stepTop, width: stepWidth, height: percentHeight))
        doubleTempoButton.place(in: NSRect(x: content.maxX - stepWidth, y: stepTop, width: stepWidth,
                                           height: percentHeight))
        tempoHoverArea.frame = NSRect(x: 0, y: 0, width: bounds.width, height: stepTop + percentHeight)
        tempoHoverArea.highlightRect = NSRect(x: content.minX, y: content.minY - 1, width: content.width,
                                              height: bpmHeight + 1)
        let trackTop = content.minY + topHeight + 2
        track.frame = NSRect(x: content.minX, y: trackTop, width: content.width, height: max(0, content.maxY - trackTop))
        background.frame = bounds
        hintHost.frame = bounds
        hint.frame = bounds
    }

}

/// The fader's track and knob. A drag sets the rate; in input mapping mode a click picks the fader.
final class DeckRateTrackView: NSView {
    private static let knobHeight: CGFloat = 6

    private let player: PlayerViewModel
    private let midi: MIDIViewModel
    private let settings: AppSettings
    var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }
    private(set) var isEditing = false
    /// Stroked on the track's edge, half outside it.
    let mappingOutline = DeckPanelBackgroundView(cornerRadius: 4, fill: .clear, border: .clear)

    init(player: PlayerViewModel, midi: MIDIViewModel, settings: AppSettings) {
        self.player = player
        self.midi = midi
        self.settings = settings
        super.init(frame: .zero)
        mappingOutline.isHidden = true
        addSubview(mappingOutline)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Redraws and updates the tooltip after the rate or the mappings change.
    func refresh() {
        needsDisplay = true
        let store = midi.store
        let action = MIDIAction.playbackRate
        mappingOutline.showMappingOutline(for: action, store: store)
        let help = store.faderHelp(for: action)
        if toolTip != help { toolTip = help }
    }

    /// Ends a drag the track can no longer finish.
    func endEditing() {
        guard isEditing else { return }
        isEditing = false
        midi.setLocalEditing(.playbackRate, isEditing: false)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if midi.isMappingMode {
            midi.selectActionForMapping(.playbackRate)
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

    func drag(toY locationY: CGFloat) {
        if !isEditing {
            isEditing = true
            midi.setLocalEditing(.playbackRate, isEditing: true)
            needsDisplay = true
        }
        let usableHeight = max(bounds.height - Self.knobHeight, 1)
        let y = min(usableHeight, max(0, locationY - Self.knobHeight / 2))
        let position = Float(y / usableHeight)
        player.setBasePlaybackRate(DeckPlaybackRate.rate(forNormalizedPosition: position, in: settings.playbackRateRange))
    }

    private func drag(to event: NSEvent) {
        drag(toY: convert(event.locationInWindow, from: nil).y)
    }

    override func draw(_ dirtyRect: NSRect) {
        let size = bounds.size
        let knobHeight = Self.knobHeight
        let normalized = DeckPlaybackRate.normalizedPosition(for: player.basePlaybackRate, in: settings.playbackRateRange)
        let knobY = CGFloat(normalized) * (size.height - knobHeight)
        let centerY = size.height / 2

        let track = NSRect(x: size.width / 2 - 3, y: knobHeight / 2, width: 6, height: size.height - knobHeight)
        let trackPath = NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.5).setFill()
        trackPath.fill()
        NSColor.white.withAlphaComponent(0.14).setStroke()
        trackPath.lineWidth = 1
        trackPath.stroke()

        drawMark(y: size.height * 0.25, opacity: 0.12)
        drawMark(y: size.height * 0.75, opacity: 0.12)
        drawMark(y: centerY, opacity: 0.3, fullWidth: true)

        if abs(normalized - 0.5) > 0.001 {
            let knobCenter = knobY + knobHeight / 2
            let fill = NSRect(x: size.width / 2 - 2, y: min(centerY, knobCenter), width: 4, height: abs(centerY - knobCenter))
            NSColor.systemOrange.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
        }

        let knob = NSBezierPath(roundedRect: NSRect(x: 2, y: knobY, width: size.width - 4, height: knobHeight),
                                xRadius: 2, yRadius: 2)
        (isHovering || isEditing ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.82)).setFill()
        knob.fill()
        NSColor.black.withAlphaComponent(0.65).setStroke()
        knob.lineWidth = 1
        knob.stroke()
    }

    private func drawMark(y: CGFloat, opacity: CGFloat, fullWidth: Bool = false) {
        let inset: CGFloat = fullWidth ? 2 : bounds.width / 2 - 7
        let mark = NSBezierPath()
        mark.move(to: NSPoint(x: inset, y: y))
        mark.line(to: NSPoint(x: bounds.width - inset, y: y))
        mark.lineWidth = 1
        NSColor.white.withAlphaComponent(opacity).setStroke()
        mark.stroke()
    }
}

/// In input mapping mode, picks the rate reset for the next MIDI, OSC or key input.
final class DeckRateResetMappingButton: RoundedControlButton {
    let midi: MIDIViewModel

    init(midi: MIDIViewModel) {
        self.midi = midi
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 14))
        cornerRadius = 3
        onPress = { [weak midi] in midi?.selectActionForMapping(.playbackRateReset) }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hoverDidChange() { refresh() }

    func refresh() {
        let store = midi.store
        let pending = store.pendingAction == .playbackRateReset
        let mapped = store.hasMapping(for: .playbackRateReset)
        setText("RESET", font: Self.font(7), color: .white.withAlphaComponent(0.8))
        if pending {
            fillColor = .systemOrange.withAlphaComponent(0.3)
            borderColor = .systemOrange
        } else if mapped {
            fillColor = .systemGreen.withAlphaComponent(isHovering ? 0.25 : 0.12)
            borderColor = .systemGreen.withAlphaComponent(0.6)
        } else {
            fillColor = .systemOrange.withAlphaComponent(isHovering ? 0.15 : 0.08)
            borderColor = .systemOrange.withAlphaComponent(0.4)
        }
        borderWidth = pending ? 2 : 1
        let help: String
        if pending {
            help = "Press a MIDI button, OSC control, or keyboard key to assign..."
        } else if let mapping = store.displayString(for: .playbackRateReset) {
            help = "Rate Reset — \(mapping)"
        } else {
            help = "Click to assign MIDI/OSC/Key → Rate Reset"
        }
        if toolTip != help { toolTip = help }
    }

    private static func font(_ size: CGFloat) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: rounded, size: size) ?? base
    }
}

/// Halves or doubles a deck's tempo. It cannot be mapped, so it has no border; a cyan fill
/// that no other part of the fader uses shows it is a button.
final class DeckTempoStepButton: RoundedControlButton {
    /// The text, and the fill at rest, under the pointer and while pressed.
    private static let tint = NSColor(srgbRed: 100 / 255, green: 210 / 255, blue: 1, alpha: 1)
    private static let fillAlphas = (rest: 0.15, hover: 0.28, pressed: 0.4)

    init(text: String, help: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 13, height: 11))
        cornerRadius = 3
        borderWidth = 0
        bordersInside = true
        disabledAlpha = 0.3
        setText(text, font: .monospacedSystemFont(ofSize: 8, weight: .bold), color: Self.tint)
        toolTip = help
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hoverDidChange() { refresh() }

    override var isHighlighted: Bool {
        didSet { refresh() }
    }

    override var isEnabled: Bool {
        didSet { refresh() }
    }

    private func refresh() {
        let alphas = Self.fillAlphas
        let alpha = !isEnabled ? alphas.rest : isHighlighted ? alphas.pressed : isHovering ? alphas.hover : alphas.rest
        fillColor = Self.tint.withAlphaComponent(alpha)
    }
}

/// Tells when the pointer comes in or leaves, and takes no clicks itself: a click reaches
/// what is under it unless it lands on one of its subviews.
final class DeckHoverAreaView: NSView {
    var onHoverChange: (Bool) -> Void = { _ in }
    private(set) var isHovering = false
    private var hoverArea: NSTrackingArea?
    /// Lit behind the views over it while `highlightsTop` is on.
    var highlightRect: NSRect = .zero { didSet { if highlightsTop { needsDisplay = true } } }
    var highlightsTop = false { didSet { if highlightsTop != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func draw(_ dirtyRect: NSRect) {
        guard highlightsTop else { return }
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: highlightRect, xRadius: 3, yRadius: 3).fill()
    }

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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHovering(false) }
    }

    func setHovering(_ hovering: Bool) {
        guard hovering != isHovering else { return }
        isHovering = hovering
        onHoverChange(hovering)
    }
}

/// Holds views over others and takes no clicks itself: a click reaches what is under it
/// unless it lands on one of its subviews.
final class DeckPassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}
