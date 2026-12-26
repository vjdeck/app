import Combine
import Foundation

/// One profile of the Dashboard (#132, #334): knobs, faders and buttons that each work any number of
/// effect controls and of the app's own, such as Play and Crossfade. While it is ON
/// MIDI, OSC and keys work them with its window closed too. Values for effects go through
/// `FXMappingEngine`, so however fast a knob turns, a chain changes at most once a frame.
@MainActor
final class DashboardModel {
    /// What holds a button down.
    enum Source: Hashable {
        case pointer
        case input(MappingInputKind)
    }

    let profile: DashboardProfile
    let engine: FXMappingEngine
    let midi: MIDIViewModel
    /// Everything the links name.
    let reach: DashboardReach
    /// Sent after the controls, the selection, edit mode or the profile's name changed.
    let changes = PassthroughSubject<Void, Never>()
    /// Sent when what the controls show may be different: a value on the move, or a chain.
    let valueChanges = PassthroughSubject<Void, Never>()
    /// Opens the window, for a control added from the Effects window.
    var showWindow: () -> Void = {}
    /// Scrolls the window to the selected controls, which are new.
    var revealSelection: () -> Void = {}
    /// The columns the window shows, which new controls fill first.
    var visibleColumns: () -> Int = { 8 }

    /// The controls can be placed and linked, and do not take the pointer. Never with mapping mode.
    private(set) var isEditing = false
    private(set) var selection: Set<UUID> = []
    /// Edits since edit mode was turned on.
    let undoManager = UndoManager()

    /// Edit mode makes a control of each input that is touched on a controller (#336).
    struct Waiting {
        /// Where the next one goes.
        var cell: DashboardPlace
        /// They fill these row by row: from the cell that was clicked to the window's edge.
        let columns: Range<Int>
        /// A touched input that something else uses. It moves here only when told to.
        var taken: TakenInput?
    }
    struct TakenInput {
        let map: MIDIMap
        let users: [MIDIMappingStore.InputUser]
    }
    private(set) var waiting: Waiting?
    /// What a knob or fader that is touched becomes: they send the same.
    private(set) var touchedKind = DashboardControl.Kind.knob
    /// An input was touched while waiting, and is about to do something here.
    var onTouch: () -> Void = {}

    private struct Press {
        var sources: Set<Source>
        /// What a Hold button's press took, whatever the button links to by the release.
        var held: [DashboardTarget] = []
        /// What goes on until the release in either mode: Cue, Slow, Fast and Hot Cue Shift.
        var going: [DashboardTarget] = []
    }
    /// The buttons that are down.
    private var pressed: [UUID: Press] = [:]
    /// The edit that the next ones with the same key belong to, for undo.
    private var openEdit: String?
    private var subscriptions: Set<AnyCancellable> = []

    init(profile: DashboardProfile, engine: FXMappingEngine, app: AppControls, midi: MIDIViewModel) {
        self.profile = profile
        self.engine = engine
        self.midi = midi
        reach = DashboardReach(engine: engine, app: app)
        undoManager.groupsByEvent = false
        midi.store.isOn = profile.isOn
        midi.onDashboard = { [weak self] target, event, input in self?.receive(event, for: target.id, from: input) }
        engine.changed.merge(with: engine.quantizer.changes, app.changes)
            .sink { [weak self] in self?.valueChanges.send() }.store(in: &subscriptions)
        engine.availabilityChanged.sink { [weak self] in self?.changes.send() }.store(in: &subscriptions)
        // What loads a preset goes by its name.
        engine.presets?.$presets.dropFirst()
            .sink { [weak self] _ in self?.changes.send() }.store(in: &subscriptions)
        midi.store.$isMappingMode.filter { $0 }
            .sink { [weak self] _ in self?.setEditing(false) }.store(in: &subscriptions)
        midi.onTouch = { [weak self] in self?.touched($0) }
        // Another window can end the waiting, as it learns an input itself.
        midi.store.$isWaitingForTouch.filter { !$0 }
            .sink { [weak self] _ in self?.endWaiting() }.store(in: &subscriptions)
    }

    var controls: [DashboardControl] { profile.controls }

    /// Whether MIDI, OSC and keys reach the controls. The pointer does either way. What they hold is
    /// let go as it turns off.
    var isOn: Bool { profile.isOn }

    func setOn(_ isOn: Bool) {
        guard isOn != profile.isOn else { return }
        profile.setOn(isOn)
        midi.store.isOn = isOn
        if !isOn { midi.releaseAllActiveInputs() }
        changes.send()
    }

    /// A layout replaced the profile's name, switch and controls.
    func profileWasReplaced() {
        midi.store.isOn = profile.isOn
        if !profile.isOn { midi.releaseAllActiveInputs() }
        changes.send()
        valueChanges.send()
    }

    // MARK: - What the controls show

    /// What a control goes by without a name of its own: the first thing it works, or before it is
    /// linked the input that works it.
    func defaultTitle(of control: DashboardControl) -> String {
        inputTitle(of: control)?.fullInput ?? control.defaultTitle
    }

    /// The input that a control without links goes by.
    private func inputTitle(of control: DashboardControl) -> MIDIMap? {
        control.links.isEmpty ? midi.store.mappings(for: .dashboard(control.mappingTarget)).first : nil
    }

    func title(of control: DashboardControl) -> String { control.name.isEmpty ? defaultTitle(of: control) : control.name }

    /// What to call it where its title does not fit, if there is something shorter.
    func shortTitle(of control: DashboardControl) -> String? { control.name.isEmpty ? inputTitle(of: control)?.shortInput : nil }

    /// Where a knob or fader stands, 0–1. With one link it follows the linked control, whoever
    /// moves it; with more it stays where it was put.
    func shownValue(of control: DashboardControl) -> Float {
        guard control.links.count == 1, let link = control.links.first, let value = reach.value(of: link.target),
              // One option or whole number has many positions: it stays at the one it was put to.
              !link.isSame(link.value(at: control.value), value) else { return control.value }
        return link.position(of: value) ?? control.value
    }

    /// Whether a button shows as on: with everything it reaches at its on value, or down, when it
    /// holds that or only presses.
    func isOn(_ control: DashboardControl) -> Bool {
        let hasValues = control.links.contains { !$0.target.isPress }
        if pressed[control.id] != nil, control.mode == .hold || !hasValues { return true }
        return isOn(hasValues ? control.links.filter { !$0.target.isPress } : control.links, by: reach.shownValue)
    }

    private func isOn(_ links: [DashboardLink], by value: (DashboardTarget) -> Float?) -> Bool {
        var reachesAny = false
        for link in links {
            guard let value = value(link.target) else { continue }
            guard link.isSame(value, link.to) else { return false }
            reachesAny = true
        }
        return reachesAny
    }

    // MARK: - Playing

    func turn(_ id: UUID, to value: Float) {
        guard let control = profile.control(id), control.kind != .button else { return }
        let value = min(max(value, 0), 1)
        profile.setValue(value, of: id)
        for link in control.links { reach.set(link.value(at: value), of: link.target, from: id) }
        valueChanges.send()
    }

    /// Encoder ticks, each a 127th of the way.
    func step(_ id: UUID, by steps: Int) {
        guard let control = profile.control(id) else { return }
        turn(id, to: shownValue(of: control) + Float(steps) / 127)
    }

    func press(_ id: UUID, from source: Source) {
        guard let control = profile.control(id), control.kind == .button else { return }
        let time = midi.currentInputTime
        var press = pressed[id] ?? Press(sources: [])
        let wasDown = !press.sources.isEmpty
        press.sources.insert(source)
        // A Hold button that another input holds down already has done it all.
        guard control.mode == .toggle || !wasDown else {
            pressed[id] = press
            return
        }
        let going = Set(press.going)
        press.going += control.links.map(\.target).filter { $0.isHeld && !going.contains($0) }
        if control.mode == .hold { press.held = control.links.map(\.target).filter { !$0.isPress } }
        // An OSC button may never send its release. Where that ends nothing, the button does not wait for it.
        if control.mode == .hold || !press.going.isEmpty || source != .input(.osc) { pressed[id] = press }
        if control.mode == .hold {
            loadPresets(of: control)
            for link in control.links { reach.hold(link.target, at: link.to, from: id) }
        } else {
            toggle(control, at: time)
        }
        for target in presses(of: control) where !going.contains(target) { reach.press(target, from: id, at: time) }
        valueChanges.send()
    }

    func release(_ id: UUID, from source: Source) {
        guard pressed[id]?.sources.remove(source) != nil, pressed[id]?.sources.isEmpty == true else { return }
        endPress(id)
    }

    /// Lets go of every button, as the profile is deleted or the app quits.
    func releaseAll() {
        for id in pressed.keys { endPress(id) }
    }

    private func endPress(_ id: UUID) {
        guard let press = pressed.removeValue(forKey: id) else { return }
        for target in press.held { reach.endHold(target, from: id) }
        for target in press.going { reach.release(target, from: id) }
        valueChanges.send()
    }

    /// Before the values: those are for the effects it brings.
    private func loadPresets(of control: DashboardControl) {
        for link in control.links where link.target.isPreset { reach.press(link.target, from: control.id) }
    }

    /// What a press does besides values and presets. Hot Cue Shift comes first, whenever it was linked:
    /// it is for the hot cues on the same button too.
    private func presses(of control: DashboardControl) -> [DashboardTarget] {
        let targets = control.links.map(\.target).filter { $0.isPress && !$0.isPreset }
        return targets.filter(\.isHotCueShift) + targets.filter { !$0.isHotCueShift }
    }

    /// Turns what has a value on or off, all of it the same way, and loads the presets.
    private func toggle(_ control: DashboardControl, at time: CFTimeInterval?) {
        let links = control.links.filter { !$0.target.isPress }
        // A press while an On/Off waits for the beat takes it back.
        let isOn = isOn(links, by: reach.valueAfterWait)
        loadPresets(of: control)
        for link in links { reach.set(isOn ? link.from : link.to, of: link.target, from: control.id, at: time) }
    }

    /// A press that no release will follow. A Hold button toggles too.
    private func tap(_ id: UUID) {
        guard let control = profile.control(id), control.kind == .button, pressed[id] == nil else { return }
        let time = midi.currentInputTime
        toggle(control, at: time)
        let presses = presses(of: control)
        for target in presses { reach.press(target, from: id, at: time) }
        for target in presses where target.isHeld { reach.release(target, from: id) }
        valueChanges.send()
    }

    private func receive(_ event: FXInputEvent, for id: UUID, from input: MappingInputKind) {
        switch event {
        case .value(let value), .nearest(let value): turn(id, to: value)
        case .steps(let steps): step(id, by: steps)
        case .press: press(id, from: .input(input))
        case .release: release(id, from: .input(input))
        case .tap: tap(id)
        }
    }

    // MARK: - Editing

    func setEditing(_ isEditing: Bool) {
        guard isEditing != self.isEditing else { return }
        self.isEditing = isEditing
        if isEditing {
            if midi.isMappingMode { midi.cancelMapping() }
        } else {
            selection = []
            undoManager.removeAllActions()
            stopWaiting()
        }
        endEdit()
        changes.send()
    }

    func select(_ ids: Set<UUID>) {
        let ids = isEditing ? ids.intersection(controls.map(\.id)) : []
        guard ids != selection else { return }
        selection = ids
        endEdit()
        changes.send()
    }

    /// The control that a click in the Effects window links to.
    var linkingControl: DashboardControl? {
        guard isEditing, selection.count == 1, let id = selection.first else { return nil }
        return profile.control(id)
    }

    /// Adds a control linked to an effect control, from the Effects window, and shows it.
    func add(_ kind: DashboardControl.Kind, linkedTo target: FXMappingTarget) {
        showWindow()
        add(kind, linking: .effect(target))
    }

    /// The cells of a new control: a fader is three high, or as high as fits in its cell's column.
    private func place(for kind: DashboardControl.Kind, at cell: (x: Int, y: Int)) -> DashboardPlace? {
        (kind == .fader ? [3, 2, 1] : [1]).lazy.map { DashboardPlace(x: cell.x, y: cell.y, height: $0) }
            .first { [controls] in controls.isFree($0) }
    }

    /// Adds a control and selects it, in edit mode. Without a cell it goes where there is room.
    @discardableResult
    func add(_ kind: DashboardControl.Kind, at cell: (x: Int, y: Int)? = nil,
             linking target: DashboardTarget? = nil) -> UUID? {
        let place: DashboardPlace? = if let cell {
            place(for: kind, at: cell)
        } else {
            controls.firstFree(height: kind == .fader ? 3 : 1, columns: visibleColumns())
        }
        guard let place, controls.isFree(place) else { return nil }
        setEditing(true)
        var control = DashboardControl(kind: kind, place: place)
        if let target, let link = DashboardControl.newLink(to: target, at: reach.value(of: target), for: kind) {
            control.links = [link]
        }
        edit(selecting: [control.id]) { $0.append(control) }
        revealSelection()
        return control.id
    }

    func move(_ ids: Set<UUID>, by dx: Int, _ dy: Int) {
        edit { $0.move(ids, by: dx, dy) }
    }

    func resize(_ id: UUID, width: Int, height: Int, gesture: String? = nil) {
        edit(gesture: gesture) { controls in
            guard let place = controls.resized(id, width: width, height: height),
                  let index = controls.firstIndex(where: { $0.id == id }) else { return }
            controls[index].place = place
        }
    }

    func duplicateSelection() {
        var controls = controls
        let copies = controls.duplicate(selection)
        guard !copies.isEmpty else { return }
        edit(selecting: copies) { $0 = controls }
        revealSelection()
    }

    func deleteSelection() {
        let ids = selection
        edit { $0.removeAll { ids.contains($0.id) } }
    }

    func rename(_ id: UUID, to name: String) {
        editControl(id) { $0.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Turns a knob into a fader or back. A square one gets longer and a long one square, where
    /// there is room.
    func setKind(_ kind: DashboardControl.Kind, of id: UUID) {
        edit { controls in
            guard kind != .button, let index = controls.firstIndex(where: { $0.id == id }),
                  controls[index].kind != .button, controls[index].kind != kind else { return }
            controls[index].kind = kind
            let place = controls[index].place
            let side = min(place.width, place.height)
            let sizes = kind == .knob ? [(side, side)]
                : place.width != place.height ? [] : [(side, side + 2), (side, side + 1), (side + 2, side), (side + 1, side)]
            let next = sizes.map { DashboardPlace(x: place.x, y: place.y, width: $0.0, height: $0.1) }
                .first { controls.isFree($0, except: [id]) }
            if let next { controls[index].place = next }
        }
    }

    func setMode(_ mode: FXSwitchMode, of id: UUID) {
        editControl(id) { $0.mode = mode }
    }

    /// Links the control to `target`, or takes the link away.
    func toggleLink(to target: DashboardTarget, of id: UUID) {
        guard let control = profile.control(id) else { return }
        // Linked to one more or one less, a knob stays where it stands.
        let shown = control.kind == .button ? control.value : shownValue(of: control)
        editControl(id) { control in
            if let index = control.links.firstIndex(where: { $0.target == target }) {
                control.links.remove(at: index)
            } else if let link = DashboardControl.newLink(to: target, at: reach.value(of: target), for: control.kind) {
                control.links.append(link)
            }
            control.value = shown
        }
    }

    /// Sets a link's values. A knob or fader stays where it stands, and the linked control goes
    /// along, to find a value by eye. Calls with the same `gesture`, up to `endEdit`, are undone
    /// as one.
    func setLink(_ target: DashboardTarget, of id: UUID, from: Float? = nil, to: Float? = nil, gesture: String? = nil) {
        guard let control = profile.control(id), let index = control.links.firstIndex(where: { $0.target == target }) else { return }
        let shown = control.kind == .button ? control.value : shownValue(of: control)
        var link = control.links[index]
        if let from { link.from = from }
        if let to { link.to = to }
        guard link != control.links[index] else { return }
        editControl(id, gesture: gesture) { control in
            control.links[index] = link
            control.value = shown
        }
        if control.kind != .button { reach.set(link.value(at: shown), of: target, from: id) }
    }

    /// Swaps a link's values. The linked control stays as it is.
    func reverseLink(_ target: DashboardTarget, of id: UUID) {
        editControl(id) { control in
            guard let index = control.links.firstIndex(where: { $0.target == target }) else { return }
            let link = control.links[index]
            control.links[index].from = link.to
            control.links[index].to = link.from
        }
    }

    // MARK: Inputs

    /// The MIDI devices that an input can be limited to.
    var devices: [MIDIDeviceOption] { MIDIDeviceOption.all(from: MIDIService.shared.availableSources) }

    /// Limits a mapped input to a device, or lets it come from all, as in Settings.
    func setDevice(_ deviceID: Int32, of map: MIDIMap) {
        let next = map.limited(to: deviceID, among: devices)
        setDevice(next.deviceID, named: next.deviceName, for: map.target)
    }

    /// Only the device: Settings may have changed the rest of the mapping, or removed it, since the
    /// edit that is undone.
    private func setDevice(_ deviceID: Int32, named name: String, for target: MappingTarget, ifFree: Bool = false) {
        guard let before = input(.midi, of: target) else { return }
        var map = before
        map.deviceID = deviceID
        map.deviceName = name
        guard !ifFree || isFreeElsewhere(map), midi.store.setMapping(map) else { return }
        registerInputUndo { $0.setDevice(before.deviceID, named: before.deviceName, for: target, ifFree: true) }
    }

    func removeInput(_ map: MIDIMap) {
        guard let before = input(map.kind, of: map.target) else { return }
        midi.store.removeMapping(for: map.target, kind: map.kind)
        registerInputUndo { $0.restoreInput(before) }
    }

    /// Not where the control has a new one, or something else took it meanwhile.
    private func restoreInput(_ map: MIDIMap) {
        guard let id = map.dashboard?.id, profile.control(id) != nil, input(map.kind, of: map.target) == nil,
              isFreeElsewhere(map), midi.store.setMapping(map) else { return }
        registerInputUndo { $0.removeInput(map) }
    }

    private func input(_ kind: MappingInputKind, of target: MappingTarget) -> MIDIMap? {
        midi.store.mappings(for: target).first { $0.kind == kind }
    }

    private func registerInputUndo(_ undo: @escaping @MainActor (DashboardModel) -> Void) {
        endEdit()
        guard isEditing else { return }
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { undo(model) }
        }
        undoManager.endUndoGrouping()
    }

    /// Whether no other control and nothing else in the app uses the input of `map`.
    private func isFreeElsewhere(_ map: MIDIMap) -> Bool {
        midi.store.otherUsers(of: map).isEmpty
            && !midi.store.sortedMappings.contains { $0.target != map.target && $0.conflicts(with: map) }
    }

    /// The next edit is undone on its own.
    func endEdit() { openEdit = nil }

    private func editControl(_ id: UUID, gesture: String? = nil, _ change: (inout DashboardControl) -> Void) {
        edit(gesture: gesture) { controls in
            if let index = controls.firstIndex(where: { $0.id == id }) { change(&controls[index]) }
        }
    }

    private func edit(selecting ids: Set<UUID>? = nil, gesture: String? = nil, taking input: TakenInput? = nil,
                      _ change: (inout [DashboardControl]) -> Void) {
        var next = controls
        change(&next)
        guard next != controls else { return }
        if gesture == nil || gesture != openEdit { registerUndo(taking: input) }
        openEdit = gesture
        apply(next, selecting: ids ?? selection)
    }

    private func apply(_ next: [DashboardControl], selecting ids: Set<UUID>) {
        let gone = Set(controls.map(\.id)).subtracting(next.map(\.id))
        for id in gone { endPress(id) }
        profile.set(next)
        midi.store.removeDashboardMappings(of: gone)
        selection = isEditing ? ids.intersection(next.map(\.id)) : []
        if let waiting, !next.isFree(waiting.cell) {
            if let cell = next.nextFree(after: waiting.cell, in: waiting.columns) {
                self.waiting?.cell = cell
            } else {
                stopWaiting()
            }
        }
        changes.send()
    }

    // MARK: Touching a controller

    /// Makes a control of each input that is touched from now on: one in this cell, and the next ones
    /// in the free cells after it, up to column `end`.
    func startWaiting(at cell: (x: Int, y: Int), upTo end: Int) {
        let place = DashboardPlace(x: cell.x, y: cell.y)
        guard isEditing, controls.isFree(place) else { return }
        waiting = Waiting(cell: place, columns: cell.x..<max(end, cell.x + 1))
        midi.waitForTouch()
        changes.send()
    }

    func stopWaiting() {
        midi.stopWaitingForTouch()
        endWaiting()
    }

    private func endWaiting() {
        guard waiting != nil else { return }
        waiting = nil
        changes.send()
    }

    func setTouchedKind(_ kind: DashboardControl.Kind) {
        guard kind != .button, kind != touchedKind else { return }
        touchedKind = kind
        changes.send()
    }

    /// `map` is for a control that is made here, if it is a new input.
    private func touched(_ map: MIDIMap) {
        guard waiting != nil else { return }
        onTouch()
        waiting?.taken = nil
        if let id = midi.store.sortedMappings.first(where: { $0.conflicts(with: map) })?.dashboard?.id {
            select([id])
            revealSelection()
            changes.send()
            return
        }
        let users = midi.store.otherUsers(of: map)
        guard users.isEmpty else {
            waiting?.taken = TakenInput(map: map, users: users)
            changes.send()
            return
        }
        make(map)
    }

    /// Makes a control of the touched input that something else uses, and takes it from there.
    func moveInputHere() {
        guard let taken = waiting?.taken else { return }
        waiting?.taken = nil
        make(taken.map, taking: TakenInput(map: taken.map, users: midi.store.otherUsers(of: taken.map)))
    }

    private func make(_ map: MIDIMap, taking input: TakenInput? = nil) {
        guard let cell = waiting?.cell, let target = map.dashboard else { return }
        let kind = target.isButton ? .button : touchedKind
        guard let place = place(for: kind, at: (cell.x, cell.y)) else { return }
        edit(selecting: [target.id], taking: input) { $0.append(DashboardControl(id: target.id, kind: kind, place: place)) }
        midi.store.setMapping(map)
        revealSelection()
    }

    // MARK: Undo

    private struct Snapshot {
        let controls: [DashboardControl]
        let selection: Set<UUID>
        let maps: [MIDIMap]
        /// Where each control stood, and the value of everything they link to.
        let positions: [UUID: Float]
        let values: [DashboardTarget: Float]
        let waiting: Waiting?
        /// The input that the edit took from something else.
        let taken: TakenInput?
    }

    private func registerUndo(taking input: TakenInput? = nil) {
        // Added from the Effects window outside edit mode, there is nothing to undo it with.
        guard isEditing else { return }
        var values: [DashboardTarget: Float] = [:]
        for link in controls.flatMap(\.links) { values[link.target] = reach.value(of: link.target) }
        let snapshot = Snapshot(controls: controls, selection: selection, maps: midi.store.sortedMappings,
                                positions: Dictionary(uniqueKeysWithValues: controls.map { ($0.id, shownValue(of: $0)) }),
                                values: values, waiting: waiting, taken: input)
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.restore(snapshot) }
        }
        undoManager.endUndoGrouping()
    }

    private func restore(_ snapshot: Snapshot) {
        registerUndo(taking: snapshot.taken)
        endEdit()
        // The next touch goes where the one that is undone went.
        if waiting != nil, var before = snapshot.waiting {
            before.taken = nil
            waiting = before
        }
        let now = Dictionary(uniqueKeysWithValues: controls.map { ($0.id, $0) })
        var moved: [(target: DashboardTarget, value: Float, control: UUID)] = []
        apply(snapshot.controls.map { control in
            guard let current = now[control.id] else { return control }
            var control = control
            // A knob turned since stays where it is.
            control.value = current.value
            guard control.kind != .button else { return control }
            for link in control.links {
                // Dragging a link's end took the linked control along, and so does undoing that.
                // Reversing it did not.
                guard let other = current.links.first(where: { $0.target == link.target }), other != link,
                      other.from != link.to || other.to != link.from,
                      let before = snapshot.values[link.target] else { continue }
                control.value = shownValue(of: current)
                // Among several links it may have stood anywhere, not where this one puts it.
                let isTurned = control.value != snapshot.positions[control.id]
                moved.append((link.target, isTurned ? link.value(at: control.value) : before, control.id))
            }
            return control
        }, selecting: snapshot.selection)
        for (target, value, id) in moved { reach.set(value, of: target, from: id) }
        // Controls that are back get their inputs back, unless something else took them meanwhile.
        for map in snapshot.maps {
            guard let target = map.dashboard, now[target.id] == nil, midi.store.isInputFree(map) else { continue }
            midi.store.setMapping(map)
        }
        if let taken = snapshot.taken { moveBack(taken, maps: snapshot.maps) }
    }

    /// An input that was taken goes back to what used it as that is undone, and comes here again as it
    /// is redone. Not where either has a new input, or the input something new.
    private func moveBack(_ taken: TakenInput, maps: [MIDIMap]) {
        guard let id = taken.map.dashboard?.id else { return }
        guard profile.control(id) != nil else {
            for user in taken.users {
                guard let store = MIDIMappingStore.shared[user.deck], store.isInputFree(user.map),
                      !store.mappings(for: user.map.target).contains(where: { $0.kind == user.map.kind }) else { continue }
                store.setMapping(user.map)
            }
            return
        }
        guard let map = maps.first(where: { $0.dashboard?.id == id && $0.conflicts(with: taken.map) }),
              midi.store.otherUsers(of: map).allSatisfy({ user in
                  taken.users.contains { $0.deck == user.deck && $0.map.target == user.map.target }
              }) else { return }
        midi.store.setMapping(map)
    }
}
