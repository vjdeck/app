import AppKit
import Combine

/// A deck's tempo, and its time with what is left of it. The tempo is at the window's middle, as in DJ
/// software, so the two are near each other to compare; deck B's numbers are the other way round. Under
/// the pointer the tempo has the buttons that halve and double it, which the rate fader has in a deck window.
///
/// In the minimal view it spans the title's line and the tempo beside it: the times at the end of that
/// line, and under the tempo the rate, which the buttons take the place of under the pointer.
final class DualDeckNumbersView: DeckModelView {
    /// The room for each; the deck's status line has what is between.
    static let tempoWidth: CGFloat = 96
    static let timeWidth: CGFloat = 104
    private static let gap: CGFloat = 5
    private static let stepSize = NSSize(width: 18, height: 14)

    private let player: PlayerViewModel
    private let rateFader: DeckRateFaderView
    private let isMirrored: Bool

    let tempoLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 15, weight: .bold), color: .white)
    private let unitLabel = DeckPassiveLabel("BPM", font: .monospacedSystemFont(ofSize: 8, weight: .semibold),
                                             color: .white.withAlphaComponent(0.4))
    /// The rate, in the minimal view only.
    let percentLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 10, weight: .semibold), color: .white)
    private static func timeFont(minimal: Bool) -> NSFont { .monospacedSystemFont(ofSize: minimal ? 11 : 14, weight: .semibold) }
    let timeLabel = DeckPassiveLabel(font: timeFont(minimal: false), color: .white.withAlphaComponent(0.85))
    let remainingLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 10, weight: .medium),
                                          color: .white.withAlphaComponent(0.4))

    let tempoHoverArea = DeckHoverAreaView()
    let halveTempoButton = DeckTempoStepButton(text: "/2", help: "Halve the tempo")
    let doubleTempoButton = DeckTempoStepButton(text: "×2", help: "Double the tempo")

    var isMinimal = false {
        didSet {
            guard isMinimal != oldValue else { return }
            timeLabel.font = Self.timeFont(minimal: isMinimal)
            reconcile()
            needsLayout = true
        }
    }
    /// How wide the times are, for the title beside them in the minimal view.
    var timesWidth: CGFloat {
        let remaining = remainingLabel.stringValue.isEmpty ? 0 : Self.gap + remainingLabel.textSize.width
        return timeLabel.textSize.width + remaining
    }
    /// The times take more or less room than before.
    var onTimesWidthChange: () -> Void = {}

    init(player: PlayerViewModel, rateFader: DeckRateFaderView, isMirrored: Bool) {
        self.player = player
        self.rateFader = rateFader
        self.isMirrored = isMirrored
        super.init(frame: .zero)
        halveTempoButton.onPress = { [weak rateFader] in rateFader?.onStepTempo(false) }
        doubleTempoButton.onPress = { [weak rateFader] in rateFader?.onStepTempo(true) }
        [halveTempoButton, doubleTempoButton].forEach(tempoHoverArea.addSubview)
        tempoHoverArea.onHoverChange = { [weak self] _ in self?.reconcile() }
        [tempoHoverArea, tempoLabel, unitLabel, percentLabel, timeLabel, remainingLabel].forEach(addSubview)
        observe(rateFader.$shownBPM)
        observe(rateFader.$shownTempoSteps)
        observe(rateFader.$shownPercent)
        observe(player.$durationSeconds)
        player.playbackClock.changes.sink { [weak self] in self?.updateTime() }.store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Only the tempo buttons take clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func reconcile() {
        super.reconcile()
        setText(rateFader.shownBPM, of: tempoLabel)
        let steps = tempoHoverArea.isHovering ? rateFader.shownTempoSteps : nil
        unitLabel.isHidden = isMinimal || rateFader.shownBPM.isEmpty || steps != nil
        setText(rateFader.shownPercent, of: percentLabel)
        percentLabel.textColor = rateFader.isAtDefaultRate ? .white.withAlphaComponent(0.5) : .systemOrange
        percentLabel.isHidden = !isMinimal || steps != nil
        for (button, isEnabled) in [(halveTempoButton, steps?.halve), (doubleTempoButton, steps?.double)] {
            button.isHidden = isEnabled == nil
            button.isEnabled = isEnabled == true
        }
        updateTime()
    }

    private func updateTime() {
        let now = player.playbackClock.seconds
        let duration = player.durationSeconds
        let lengths = [timeLabel, remainingLabel].map(\.stringValue.count)
        setText(TimeFormatter.format(seconds: now), of: timeLabel)
        setText(duration.isFinite && duration > 0 ? "-" + TimeFormatter.format(seconds: max(0, duration - now)) : "",
                of: remainingLabel)
        if [timeLabel, remainingLabel].map(\.stringValue.count) != lengths { onTimesWidthChange() }
    }

    /// Only a changed text lays the line out again: the time comes with every step of the playback clock.
    private func setText(_ text: String, of label: DeckPassiveLabel) {
        guard label.stringValue != text else { return }
        label.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let middle = bounds.midY
        /// Smaller text sits on the larger one's baseline.
        func place(_ large: DeckPassiveLabel, x: CGFloat, _ small: DeckPassiveLabel, x smallX: CGFloat,
                   middle: CGFloat) {
            let size = large.textSize, detail = small.textSize
            let top = middle - size.height / 2
            placeLabel(large, textRect: NSRect(x: x, y: top, width: size.width, height: size.height))
            placeLabel(small, textRect: NSRect(x: smallX, y: top + large.firstBaselineOffsetFromTop - small.firstBaselineOffsetFromTop,
                                               width: detail.width, height: detail.height))
        }

        guard !isMinimal else { return layoutMinimal(placeTimes: { place(timeLabel, x: $0, remainingLabel, x: $1, middle: $2) }) }

        let tempo = tempoLabel.textSize.width, unit = unitLabel.textSize.width
        let tempoX = isMirrored ? 0 : bounds.width - tempo
        /// Where something of a width goes beside the tempo, on its outer side.
        func beside(_ width: CGFloat) -> CGFloat { isMirrored ? tempo + Self.gap : tempoX - Self.gap - width }
        place(tempoLabel, x: tempoX, unitLabel, x: beside(unit), middle: middle)

        let timeX = isMirrored ? bounds.width - timesWidth : 0
        place(timeLabel, x: timeX, remainingLabel, x: timeX + timeLabel.textSize.width + Self.gap, middle: middle)

        let step = Self.stepSize, areaHeight = min(bounds.height, DualDeckLayout.numbersHeight)
        tempoHoverArea.frame = NSRect(x: isMirrored ? 0 : bounds.width - Self.tempoWidth, y: middle - areaHeight / 2,
                                      width: Self.tempoWidth, height: areaHeight)
        let stepsX = beside(step.width * 2 + 2) - tempoHoverArea.frame.minX
        for (index, button) in [halveTempoButton, doubleTempoButton].enumerated() {
            button.place(in: NSRect(x: stepsX + CGFloat(index) * (step.width + 2), y: (areaHeight - step.height) / 2,
                                    width: step.width, height: step.height))
        }
    }

    private func layoutMinimal(placeTimes: (_ time: CGFloat, _ remaining: CGFloat, _ middle: CGFloat) -> Void) {
        let column = DualDeckLayout.minimalTempoWidth, edge = isMirrored ? 0 : bounds.width - column
        let timesEnd = isMirrored ? bounds.width : edge - DualDeckLayout.spacing
        let timeX = timesEnd - timesWidth
        placeTimes(timeX, timeX + timeLabel.textSize.width + Self.gap, DualDeckLayout.minimalTitleHeight / 2)

        // The tempo and the line under it, together in the middle.
        let tempo = tempoLabel.textSize, percent = percentLabel.textSize
        let lineHeight = max(percent.height, Self.stepSize.height)
        let top = bounds.midY - (tempo.height + lineHeight) / 2
        func x(_ width: CGFloat) -> CGFloat { isMirrored ? 0 : bounds.width - width }
        placeLabel(tempoLabel, textRect: NSRect(origin: NSPoint(x: x(tempo.width), y: top), size: tempo))
        let lineTop = top + tempo.height
        placeLabel(percentLabel, textRect: NSRect(x: x(percent.width), y: lineTop, width: percent.width, height: percent.height))
        tempoHoverArea.frame = NSRect(x: edge, y: 0, width: column, height: bounds.height)
        let step = Self.stepSize
        for (index, button) in [halveTempoButton, doubleTempoButton].enumerated() {
            button.place(in: NSRect(x: x(step.width * 2 + 2) - edge + CGFloat(index) * (step.width + 2), y: lineTop,
                                    width: step.width, height: step.height))
        }
    }
}
