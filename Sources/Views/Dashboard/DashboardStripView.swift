import AppKit

/// What edit mode adds under the grid: the selected control's name, kind, inputs and links.
@MainActor
final class DashboardStripView: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 196
    private static let padding: CGFloat = 8
    private static let rowHeight: CGFloat = 22

    private let model: DashboardModel
    /// Gives the keys back to the grid.
    var endTyping: () -> Void = {}

    private let topLine = NSView()
    let waitingBar = DashboardWaitingBar()
    let nameField = CueTextField(font: .systemFont(ofSize: 12, weight: .semibold))
    private let countLabel = NSTextField(labelWithString: "")
    private let kindPicker = SegmentedPicker<DashboardControl.Kind>()
    private let modePicker = SegmentedPicker<FXSwitchMode>()
    let duplicateButton = CueTextButton("Duplicate")
    let deleteButton = CueTextButton("Delete")
    let inputs = DashboardInputsView()
    private let scrollView = NSScrollView()
    private let rows = DashboardLinkRowsView()
    let linkButton = CueTextButton("Link…", font: .systemFont(ofSize: 11, weight: .semibold), color: .white,
                                   fill: DashboardLook.purple.withAlphaComponent(0.3), hoverFill: DashboardLook.purple.withAlphaComponent(0.45))
    private let hintLabel = NSTextField(labelWithString: "")
    /// The control whose name is in the field.
    private var namedID: UUID?

    init(model: DashboardModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 27 / 255, green: 20 / 255, blue: 35 / 255, alpha: 1).cgColor
        topLine.wantsLayer = true
        topLine.layer?.backgroundColor = DashboardLook.purple.withAlphaComponent(0.35).cgColor
        nameField.textField.delegate = self
        countLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        countLabel.textColor = .white.withAlphaComponent(0.88)
        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.textColor = .white.withAlphaComponent(0.5)
        hintLabel.lineBreakMode = .byTruncatingTail
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.documentView = rows
        kindPicker.onSelect = { [weak self] kind in
            guard let self, let id = self.model.linkingControl?.id else { return }
            self.endTyping()
            self.model.setKind(kind, of: id)
        }
        modePicker.onSelect = { [weak self] mode in
            guard let self, let id = self.model.linkingControl?.id else { return }
            self.endTyping()
            self.model.setMode(mode, of: id)
        }
        duplicateButton.onPress = { [weak self] in
            self?.endTyping()
            self?.model.duplicateSelection()
        }
        deleteButton.onPress = { [weak self] in
            self?.endTyping()
            self?.model.deleteSelection()
        }
        linkButton.onPress = { [weak self] in self?.showLinkMenu() }
        waitingBar.kindPicker.onSelect = { [weak self] in
            self?.endTyping()
            self?.model.setTouchedKind($0)
        }
        waitingBar.moveButton.onPress = { [weak self] in
            self?.endTyping()
            self?.model.moveInputHere()
        }
        waitingBar.doneButton.onPress = { [weak self] in
            self?.endTyping()
            self?.model.stopWaiting()
        }
        inputs.onDevice = { [weak self] map, deviceID in
            self?.endTyping()
            self?.model.setDevice(deviceID, of: map)
        }
        inputs.onRemove = { [weak self] map in
            self?.endTyping()
            self?.model.removeInput(map)
        }
        rows.onChange = { [weak self] target, from, to in
            guard let self, let id = self.model.linkingControl?.id else { return }
            self.model.setLink(target, of: id, from: from, to: to, gesture: "\(id) \(target.title)")
        }
        rows.onChangeEnd = { [weak self] in self?.model.endEdit() }
        rows.onReverse = { [weak self] target in
            guard let self, let id = self.model.linkingControl?.id else { return }
            self.model.reverseLink(target, of: id)
        }
        rows.onUnlink = { [weak self] target in
            guard let self, let id = self.model.linkingControl?.id else { return }
            self.model.toggleLink(to: target, of: id)
        }
        for view in [waitingBar, topLine, nameField, countLabel, kindPicker, modePicker, duplicateButton, deleteButton,
                     inputs, scrollView, linkButton, hintLabel] {
            addSubview(view)
        }
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) { endTyping() }

    // MARK: State

    func reconcile() {
        // What is typed names the control it was typed for, not the one selected since.
        if nameField.isEditing, namedID != model.linkingControl?.id { endTyping() }
        let count = model.selection.count
        let control = model.linkingControl
        waitingBar.isHidden = model.waiting == nil
        if let waiting = model.waiting { waitingBar.show(waiting, kind: model.touchedKind) }
        for view in [nameField, inputs, scrollView, linkButton] { view.isHidden = control == nil }
        kindPicker.isHidden = control == nil || control?.kind == .button
        modePicker.isHidden = control?.kind != .button
        for button in [duplicateButton, deleteButton] { button.isHidden = count == 0 }
        countLabel.isHidden = count < 2
        countLabel.stringValue = "\(count) selected"
        if let control {
            if namedID != control.id || !nameField.isEditing { nameField.text = control.name }
            namedID = control.id
            nameField.textField.placeholderAttributedString = NSAttributedString(string: model.defaultTitle(of: control), attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.4),
            ])
            kindPicker.update(segments: [
                .init(choice: .knob, title: "Knob", help: "Turn it up and down"),
                .init(choice: .fader, title: "Fader", help: "Vertical when it is higher than wide, else horizontal"),
            ], selection: control.kind)
            modePicker.update(segments: [
                .init(choice: .toggle, title: "Toggle", help: "Each press switches between the off and on values"),
                .init(choice: .hold, title: "Hold", help: "At the on values while held, then back to the values from before"),
            ], selection: control.mode)
            inputs.update(model.midi.store.mappings(for: .dashboard(control.mappingTarget)), devices: model.devices)
            let hasEffects = !model.engine.isDisabled
            hintLabel.stringValue = control.links.isEmpty
                ? "Choose what it works here" + (hasEffects ? ", or click a control in Effects" : "")
                : hasEffects ? "or click a control in Effects" : ""
        } else {
            namedID = nil
            hintLabel.stringValue = count > 1 ? "Drag one of them to move them together"
                : model.waiting != nil ? "Each knob, fader or pad you touch goes to the lit cell, one after another"
                : "Click a cell to add a control · Drag to move · Drag over empty cells to select several"
        }
        hintLabel.toolTip = hintLabel.stringValue
        rows.update(control, reach: model.reach)
        needsLayout = true
    }

    /// The linked controls on the move.
    func updateValues() { rows.updateValues(model.reach) }

    // MARK: Name

    func controlTextDidEndEditing(_ notification: Notification) {
        nameField.isEditing = false
        guard let namedID else { return }
        model.rename(namedID, to: nameField.textField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            endTyping()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            // The name from before.
            nameField.textField.abortEditing()
            nameField.isEditing = false
            nameField.textField.stringValue = namedID.flatMap { model.profile.control($0) }?.name ?? ""
            endTyping()
            return true
        default:
            return false
        }
    }

    // MARK: Linking

    private func showLinkMenu() {
        endTyping()
        guard let menu = linkMenu() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: linkButton.bounds.height + 4), in: linkButton)
    }

    /// Everything that the selected control can work, by window: its own controls, then its chain's
    /// effects and the presets for it. Decks 1–4 are always there, as links wait for them.
    func linkMenu() -> NSMenu? {
        guard let control = model.linkingControl else { return nil }
        let menu = NSMenu()
        for scope in FXScope.all {
            let chain = model.engine.chain(for: scope)
            if case .deck(let number) = scope, MiniDeckNumbers.isMini(number), model.engine.decks[number] == nil { continue }
            let submenu = NSMenu()
            addAppControls(of: scope.surface, for: control, to: submenu)
            let count = submenu.numberOfItems
            addEffects(chain?.effects ?? [], in: scope, for: control, to: submenu)
            if chain != nil, control.kind == .button, let presets = model.engine.presets?.presets, !presets.isEmpty {
                let presetMenu = NSMenu()
                for preset in presets {
                    addItem(preset.name, .preset(FXPresetTarget(scope: scope, id: preset.id)), for: control, to: presetMenu)
                }
                Self.add(presetMenu, titled: "Load Preset", to: submenu)
            }
            if count > 0, submenu.numberOfItems > count { submenu.insertItem(.sectionHeader(title: "Effects"), at: count) }
            Self.add(submenu, titled: scope.title, to: menu)
        }
        for surface in MappingSurface.all where surface.isAvailable && surface.id != MIDIMappingStore.masterDeck {
            let submenu = NSMenu()
            addAppControls(of: surface.id, for: control, to: submenu)
            Self.add(submenu, titled: String(localized: surface.title), to: menu)
        }
        return menu
    }

    private func addAppControls(of surface: Int, for control: DashboardControl, to menu: NSMenu) {
        let hotCues = NSMenu()
        for target in AppControlTarget.all(on: surface) where control.kind.canLink(.app(target)) {
            let isHotCue = target.action.hotCueIndex != nil || target.action == .hotCueShift
            addItem(target.action.rawValue, .app(target), for: control, to: isHotCue ? hotCues : menu)
        }
        Self.add(hotCues, titled: "Hot Cues", to: menu)
    }

    private func addEffects(_ effects: [FXInstance], in scope: FXScope, for control: DashboardControl, to menu: NSMenu) {
        var counts: [String: Int] = [:]
        for effect in effects {
            let number = counts[effect.kindID, default: 0] + 1
            counts[effect.kindID] = number
            let targets = effect.definition.mappingTargets(in: scope, number: number)
            let submenu = NSMenu()
            for target in targets where control.kind.canLink(.effect(target)) {
                addItem(target.controlTitle, .effect(target), for: control, to: submenu)
            }
            Self.add(submenu, titled: targets.first?.effectTitle ?? effect.kindID, to: menu)
        }
    }

    private func addItem(_ title: String, _ target: DashboardTarget, for control: DashboardControl, to menu: NSMenu) {
        let item = DeckClosureMenuItem(title: title) { [weak self] in self?.model.toggleLink(to: target, of: control.id) }
        item.state = control.links.contains { $0.target == target } ? .on : .off
        menu.addItem(item)
    }

    private static func add(_ submenu: NSMenu, titled title: String, to menu: NSMenu) {
        guard submenu.numberOfItems > 0 else { return }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        // Some of what is in it is linked.
        item.state = submenu.items.contains { $0.state != .off } ? .mixed : .off
        menu.addItem(item)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let padding = Self.padding
        let right = bounds.width - padding
        topLine.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        waitingBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: DashboardWaitingBar.height)
        let top = waitingBar.isHidden ? 0 : DashboardWaitingBar.height
        let y = top + 8
        var x = right
        for button in [deleteButton, duplicateButton] {
            x -= button.fittingWidth
            button.setFrame(shape: NSRect(x: x, y: y + 1, width: button.fittingWidth, height: 20))
        }
        let pickerWidth = kindPicker.isHidden ? modePicker.preferredWidth : kindPicker.preferredWidth
        let nameWidth = min(max(x - 8 - pickerWidth - 8 - padding, 60), 160)
        nameField.frame = NSRect(x: padding, y: y, width: nameWidth, height: Self.rowHeight)
        for picker in [kindPicker, modePicker] as [NSView] {
            picker.frame = NSRect(x: padding + nameWidth + 8, y: y, width: pickerWidth, height: Self.rowHeight)
        }
        let countSize = countLabel.intrinsicContentSize
        countLabel.frame = NSRect(x: padding - 2, y: y + ((Self.rowHeight - countSize.height) / 2).rounded(),
                                  width: ceil(countSize.width) + 2, height: ceil(countSize.height))

        let linkY = bounds.height - padding - 20
        linkButton.setFrame(shape: NSRect(x: padding, y: linkY, width: linkButton.fittingWidth, height: 20))
        let hintHeight = ceil(hintLabel.intrinsicContentSize.height)
        switch model.selection.count {
        case 0:
            hintLabel.alignment = .center
            hintLabel.frame = NSRect(x: padding, y: ((top + bounds.height - hintHeight) / 2).rounded(), width: right - padding, height: hintHeight)
        case 1:
            hintLabel.alignment = .left
            let hintX = linkButton.frame.maxX + 6
            hintLabel.frame = NSRect(x: hintX, y: linkY + ((20 - hintHeight) / 2).rounded(), width: max(right - hintX, 0), height: hintHeight)
        default:
            hintLabel.alignment = .left
            hintLabel.frame = NSRect(x: padding - 2, y: y + Self.rowHeight + 6, width: right - padding, height: hintHeight)
        }
        let inputY = y + Self.rowHeight + 4
        inputs.frame = NSRect(x: 0, y: inputY, width: bounds.width, height: inputs.fittingHeight)
        let rowsY = inputs.frame.maxY + 2
        scrollView.frame = NSRect(x: 0, y: rowsY, width: bounds.width, height: max(linkY - 6 - rowsY, 0))
        scrollView.tile()
        rows.place(in: scrollView.contentSize)
    }
}

extension FXDefinition {
    /// Every control of the n-th effect of this kind that can be mapped or linked, in the order the
    /// Effects window has them.
    func mappingTargets(in scope: FXScope, number: Int) -> [FXMappingTarget] {
        let controls: [FXControl] = [.on, .mix] + parameters.flatMap { parameter -> [FXControl] in
            if case .point = parameter.kind { return FXAxis.allCases.map { .axis(parameter.id, $0) } }
            return [.parameter(parameter.id)]
        }
        return controls.map { FXMappingTarget(scope: scope, kindID: id, number: number, control: $0) }.filter { $0.role != nil }
    }
}

// MARK: - Links

/// The selected control's links, a row each.
@MainActor
private final class DashboardLinkRowsView: NSView {
    var onChange: (DashboardTarget, _ from: Float?, _ to: Float?) -> Void = { _, _, _ in }
    var onChangeEnd: () -> Void = {}
    var onReverse: (DashboardTarget) -> Void = { _ in }
    var onUnlink: (DashboardTarget) -> Void = { _ in }
    private var rows: [DashboardLinkRow] = []

    override var isFlipped: Bool { true }

    func update(_ control: DashboardControl?, reach: DashboardReach) {
        let links = control?.links ?? []
        if rows.map(\.target) != links.map(\.target) {
            rows.forEach { $0.removeFromSuperview() }
            rows = links.map { link in
                let row = DashboardLinkRow(target: link.target)
                let target = link.target
                row.range.onChange = { [weak self] in self?.onChange(target, $0, $1) }
                row.range.onChangeEnd = { [weak self] in self?.onChangeEnd() }
                row.onReverse = { [weak self] in self?.onReverse(target) }
                row.unlinkButton.onPress = { [weak self] in self?.onUnlink(target) }
                addSubview(row)
                return row
            }
            superview?.superview?.superview?.needsLayout = true
        }
        // A Hold button goes back to the value from before, so it has no off value.
        let hasFrom = !(control?.kind == .button && control?.mode == .hold)
        for (row, link) in zip(rows, links) { row.show(link, hasFrom: hasFrom) }
        updateValues(reach)
    }

    func updateValues(_ reach: DashboardReach) {
        for row in rows { row.showNow(reach.value(of: row.target), absence: reach.absence(of: row.target)) }
    }

    func place(in size: NSSize) {
        setFrameSize(NSSize(width: size.width, height: max(CGFloat(rows.count) * DashboardLinkRow.height, size.height)))
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: 0, y: CGFloat(index) * DashboardLinkRow.height, width: size.width, height: DashboardLinkRow.height)
        }
    }
}

/// "Deck 1 · Blur · Radius", the values it goes between, or when it is pressed, and × to unlink it.
@MainActor
private final class DashboardLinkRow: NSView {
    static let height: CGFloat = 25
    private static let valuesWidth: CGFloat = 104

    let target: DashboardTarget
    let range: DashboardLinkRangeView
    let unlinkButton = ToolbarControlButton(symbol: "xmark", pointSize: 9, weight: .medium, size: NSSize(width: 18, height: 18))
    var onReverse: () -> Void = {}
    private let title = NSTextField(labelWithString: "")
    private let values = DashboardValuesButton()

    init(target: DashboardTarget) {
        self.target = target
        range = DashboardLinkRangeView(target: target)
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingMiddle
        unlinkButton.toolTip = "Unlink"
        values.onPress = { [weak self] in self?.onReverse() }
        for view in [title, range, values, unlinkButton] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func show(_ link: DashboardLink, hasFrom: Bool) {
        let place = NSMutableAttributedString(string: "\(target.groupTitle) · ", attributes: [
            .font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.white.withAlphaComponent(0.5),
        ])
        place.append(NSAttributedString(string: target.controlTitle, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.9),
        ]))
        title.attributedStringValue = place
        range.link = link
        range.hasFrom = hasFrom
        guard !target.isPress else {
            range.isHidden = true
            values.show(target.isHeld ? "While held" : "On each press", help: nil)
            values.isClickable = false
            return
        }
        // Two states need no track: a click on them swaps them.
        range.isHidden = target.role == .onOff
        values.show(hasFrom ? "\(target.text(for: link.from)) → \(target.text(for: link.to))" : target.text(for: link.to),
                    help: hasFrom ? "Click to reverse" : target.role == .onOff ? "Click to switch" : "While held")
        values.isClickable = hasFrom || target.role == .onOff
    }

    /// Where the linked control is now, and why it is not there.
    func showNow(_ value: Float?, absence: String?) {
        range.now = value
        let text = [target.title, absence].compactMap { $0 }.joined(separator: "\n")
        if title.toolTip != text { title.toolTip = text }
        title.alphaValue = absence == nil ? 1 : 0.5
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.05).setFill()
        NSRect(x: 8, y: 0, width: bounds.width - 16, height: 1).fill(using: .sourceOver)
    }

    override func layout() {
        super.layout()
        let right = bounds.width - 8
        let titleHeight = ceil(title.intrinsicContentSize.height)
        let titleWidth = min(max((bounds.width - 16) * 0.42, 120), 210)
        title.frame = NSRect(x: 6, y: ((bounds.height - titleHeight) / 2).rounded(), width: titleWidth, height: titleHeight)
        unlinkButton.setFrame(shape: NSRect(x: right - 18, y: 4, width: 18, height: 18))
        values.setFrame(shape: NSRect(x: right - 18 - 4 - Self.valuesWidth, y: 4, width: Self.valuesWidth, height: 18))
        range.frame = NSRect(x: title.frame.maxX + 6, y: 3, width: max(right - 18 - 4 - Self.valuesWidth - 6 - title.frame.maxX - 6, 20), height: 20)
    }
}

/// "0.0% → 4.0%", which a click turns around.
@MainActor
private final class DashboardValuesButton: RoundedControlButton {
    private var text = ""
    /// Otherwise it only says something. Not `isEnabled`, which dims the text.
    var isClickable = true { didSet { if isClickable != oldValue { hoverDidChange() } } }

    init() {
        super.init(frame: .zero)
        bordersInside = true
        borderWidth = 0
        borderColor = .clear
        disabledAlpha = 1
        lineBreakMode = .byTruncatingMiddle
        hoverDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ text: String, help: String?) {
        self.text = text
        toolTip = [text, help].compactMap { $0 }.joined(separator: "\n")
        hoverDidChange()
    }

    override func hoverDidChange() {
        fillColor = isHovering && isClickable ? .white.withAlphaComponent(0.1) : .clear
        setText(text, font: .monospacedDigitSystemFont(ofSize: 10, weight: .medium), color: .white.withAlphaComponent(isClickable ? 0.82 : 0.6))
    }

    override func mouseDown(with event: NSEvent) {
        if isClickable { super.mouseDown(with: event) }
    }
}

/// The linked control's whole range with the link's two values on it, to drag, and where the
/// control is now.
@MainActor
final class DashboardLinkRangeView: NSView {
    let target: DashboardTarget
    var link: DashboardLink? { didSet { if link != oldValue { needsDisplay = true } } }
    var hasFrom = true { didSet { if hasFrom != oldValue { needsDisplay = true } } }
    /// Nil while its effect is not there.
    var now: Float? { didSet { if now != oldValue { needsDisplay = true } } }
    var onChange: (_ from: Float?, _ to: Float?) -> Void = { _, _ in }
    var onChangeEnd: () -> Void = {}

    private var dragsFrom: Bool?

    init(target: DashboardTarget) {
        self.target = target
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }

    private var track: NSRect { NSRect(x: 5, y: bounds.midY - 1, width: max(bounds.width - 10, 1), height: 2) }

    private func x(of value: Float) -> CGFloat {
        guard let bounds = target.bounds, bounds.upperBound > bounds.lowerBound else { return track.minX }
        return track.minX + track.width * CGFloat((value - bounds.lowerBound) / (bounds.upperBound - bounds.lowerBound))
    }

    private func value(at x: CGFloat) -> Float {
        guard let bounds = target.bounds else { return 0 }
        let position = Float(min(max((x - track.minX) / track.width, 0), 1))
        let value = bounds.lowerBound + position * (bounds.upperBound - bounds.lowerBound)
        switch target.role {
        case .range(_, whole: true), .choice: return value.rounded()
        case .range, .onOff, nil: return value
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let link else { return }
        let x = convert(event.locationInWindow, from: nil).x
        // The nearer end. Where both are at one place, a drag to the left takes the lower.
        let from = abs(x - self.x(of: link.from)), to = abs(x - self.x(of: link.to))
        dragsFrom = hasFrom && (from < to || (from == to && x < self.x(of: link.to)))
        drag(to: x)
    }

    override func mouseDragged(with event: NSEvent) { drag(to: convert(event.locationInWindow, from: nil).x) }

    override func mouseUp(with event: NSEvent) {
        guard dragsFrom != nil else { return }
        dragsFrom = nil
        onChangeEnd()
    }

    private func drag(to x: CGFloat) {
        guard let dragsFrom else { return }
        let value = value(at: x)
        onChange(dragsFrom ? value : nil, dragsFrom ? nil : value)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let link else { return }
        NSColor.white.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: track.insetBy(dx: -5, dy: 0), xRadius: 1, yRadius: 1).fill()
        let from = x(of: link.from), to = x(of: link.to)
        if hasFrom {
            DashboardLook.purple.setFill()
            NSBezierPath(roundedRect: NSRect(x: min(from, to), y: track.midY - 2, width: abs(to - from), height: 4), xRadius: 2, yRadius: 2).fill()
        }
        if let now {
            DashboardLook.cyan.setFill()
            NSBezierPath(roundedRect: NSRect(x: x(of: now) - 1, y: track.midY - 7, width: 2, height: 14), xRadius: 1, yRadius: 1).fill()
        }
        if hasFrom {
            let ring = NSBezierPath(ovalIn: NSRect(x: from - 4, y: track.midY - 4, width: 8, height: 8))
            NSColor(srgbRed: 42 / 255, green: 27 / 255, blue: 54 / 255, alpha: 1).setFill()
            ring.fill()
            ring.lineWidth = 2
            DashboardLook.paleLink.setStroke()
            ring.stroke()
        }
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: to - 5, y: track.midY - 5, width: 10, height: 10)).fill()
    }
}
