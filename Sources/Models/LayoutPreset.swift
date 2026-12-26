import Foundation

/// Which windows a layout preset opens, and where. Settings is not part of it.
struct WindowLayout: Codable, Equatable {
    /// One open deck, mini deck or Dashboard profile: its number (1–4, 101–108, or
    /// `DashboardProfile.id`) and frame.
    struct Deck: Codable, Equatable {
        /// Nil for a deck saved for launch, which reopens under the lowest free number.
        var number: Int?
        /// A deck's is without its hot cues, unfolded or not.
        var frame: NSRect
        /// Whether a deck's hot cues are unfolded. Nil for the others, and in layouts from before they kept it.
        var showsHotCues: Bool?
    }

    /// Decks in number order. They reopen as new, empty decks under the same numbers.
    var decks: [Deck] = []
    /// Mini decks in number order, reopened under the same numbers.
    var miniDecks: [Deck] = []
    /// Each single window's frame, or nil when it is closed.
    var playlist: NSRect?
    var masterOutput: NSRect?
    /// Opens only with Master Output, as at launch.
    var layers: NSRect?
    var effects: NSRect?
    /// The Effects window's tab (`FXScope.path`), as saved at quit.
    var effectsTab: String?
    var webBrowser: NSRect?
    var bpmClock: NSRect?
    var timecode: NSRect?
    var cueList: NSRect?
    var dualDeck: NSRect?
    /// Whether that is its minimal view's frame. Nil without the window, and in layouts from before it had that view.
    var isDualDeckMinimal: Bool?
    /// Whether its full view has the hot cues and the crossfader unfolded, which its frame is without.
    /// Nil without the window, and in layouts from before they kept it.
    var showsDualDeckRow: Bool?
    /// The Dashboard's windows, the one used last at the end. Nil without any.
    var dashboards: [Deck]?
    /// Only read, in layouts from before the Dashboard had profiles (#334): its one window.
    var dashboard: NSRect?
    var openDashboards: [Deck] {
        dashboards ?? dashboard.map { [Deck(number: MIDIMappingStore.dashboardDeck, frame: $0)] } ?? []
    }

    /// No window at all: nothing a layout could bring back.
    var isEmpty: Bool {
        // The Effects tab alone is not a window.
        self == WindowLayout(effectsTab: effectsTab)
    }
}

extension WindowLayout.Deck {
    /// The decks saved for launch, whose frames, numbers and unfolded hot cues are lists of their own. One
    /// that does not have an entry for each frame, as from before the app saved it, says nothing.
    static func saved(frames: [[Double]], numbers: [Int], hotCuesShown: [Bool]) -> [WindowLayout.Deck] {
        frames.enumerated().compactMap { index, values in
            guard let frame = SavedWindowFrame.decode(values) else { return nil }
            let number = numbers.count == frames.count ? numbers[index] : 0
            return WindowLayout.Deck(number: number > 0 ? number : nil, frame: frame,
                                     showsHotCues: hotCuesShown.count == frames.count && hotCuesShown[index])
        }
    }
}

/// A named layout: the windows, every input mapping (MIDI, OSC and keyboard) of every mapping
/// store, by store number (`MIDIMappingStore.shared`'s keys), and how everything is set up.
struct LayoutPreset: Identifiable {
    static let formatVersion = 1

    let id: UUID
    var name: String
    var windows: WindowLayout
    var mappings: [Int: [MIDIMap]]
    /// Nil in layouts from before they kept it (up to 2.0.0), and in `LayoutPresetLibrary.presets`
    /// for those read from the file: `LayoutPresetLibrary.preset(id:)` has it.
    var state: LayoutState?
}

extension LayoutPreset: Codable {
    private enum CodingKeys: String, CodingKey { case formatVersion, id, name, windows, mappings, state }

    /// A mapping this build cannot read, such as a later build's action, is left out instead of
    /// failing the whole preset.
    private struct LossyMap: Decodable {
        let map: MIDIMap?
        init(from decoder: Decoder) throws { map = try? MIDIMap(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        windows = try container.decode(WindowLayout.self, forKey: .windows)
        let stored = try container.decodeIfPresent([Int: [LossyMap]].self, forKey: .mappings) ?? [:]
        mappings = stored.mapValues { $0.compactMap(\.map) }
        state = try container.decodeIfPresent(LayoutState.self, forKey: .state)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.formatVersion, forKey: .formatVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(windows, forKey: .windows)
        try container.encode(mappings, forKey: .mappings)
        try container.encodeIfPresent(state, forKey: .state)
    }
}

/// The saved layout presets, all in one file (`layouts.json` beside the effect chains), read
/// once and written on every change. A preset this build cannot read, such as one a later build
/// wrote, is not listed but is kept in the file as it was. A listed preset is written back as it
/// was read until it is overwritten, so what this build skipped in it (a later build's mapping)
/// survives saving, renaming and deleting other presets; a rename changes only its name.
final class LayoutPresetLibrary {
    static let shared = LayoutPresetLibrary(url: FXStorage.directory.appendingPathComponent("layouts.json"))

    let url: URL
    /// In `localizedStandardCompare` order, as the Layout menu lists them.
    private(set) var presets: [LayoutPreset] = []
    private var unreadableRecords: [Any] = []
    /// Each listed preset's record as read, kept until the preset is overwritten.
    private var records: [UUID: [String: Any]] = [:]

    init(url: URL) {
        self.url = url
        load()
    }

    /// With its state, read only now: the menu lists every layout at launch, and each has every effect preset.
    func preset(id: UUID) -> LayoutPreset? {
        guard var preset = presets.first(where: { $0.id == id }) else { return nil }
        if preset.state == nil, let state = records[id]?["state"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: state) {
            preset.state = try? JSONDecoder().decode(LayoutState.self, from: data)
        }
        return preset
    }

    /// Why `name` cannot name a new preset, or `renaming` one, or nil if it can. Names compare as
    /// effect preset names do: trimmed, Unicode-normalized and case-folded.
    func problem(with name: String, renaming id: UUID? = nil) -> FXPresetNameProblem? {
        let key = FXPreset.key(for: name)
        guard !key.isEmpty else { return .empty }
        if let taken = presets.first(where: { $0.id != id && FXPreset.key(for: $0.name) == key }) {
            return .taken(taken.name)
        }
        return nil
    }

    @discardableResult
    func save(named name: String, windows: WindowLayout, mappings: [Int: [MIDIMap]],
              state: LayoutState? = nil) throws -> LayoutPreset {
        if let problem = problem(with: name) { throw problem }
        let preset = LayoutPreset(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                  windows: windows, mappings: mappings, state: state)
        presets = Self.sorted(presets + [preset])
        write()
        return preset
    }

    func overwrite(_ id: UUID, windows: WindowLayout, mappings: [Int: [MIDIMap]], state: LayoutState? = nil) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[index].windows = windows
        presets[index].mappings = mappings
        presets[index].state = state
        records[id] = nil
        write()
    }

    func rename(_ id: UUID, to name: String) throws {
        if let problem = problem(with: name, renaming: id) { throw problem }
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var renamed = presets
        renamed[index].name = trimmed
        presets = Self.sorted(renamed)
        records[id]?["name"] = trimmed
        write()
    }

    func delete(_ id: UUID) {
        guard presets.contains(where: { $0.id == id }) else { return }
        presets.removeAll { $0.id == id }
        records[id] = nil
        write()
    }

    // MARK: - File

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        guard let records = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            print("[Layout] Skipped unreadable \(url.lastPathComponent)")
            return
        }
        var loaded: [LayoutPreset] = []
        for record in records {
            let version = (record as? [String: Any])?["formatVersion"] as? Int ?? 0
            guard version <= LayoutPreset.formatVersion,
                  let listed = (record as? [String: Any])?.filter({ $0.key != "state" }),
                  JSONSerialization.isValidJSONObject(listed),
                  let recordData = try? JSONSerialization.data(withJSONObject: listed),
                  let preset = try? JSONDecoder().decode(LayoutPreset.self, from: recordData),
                  !loaded.contains(where: { $0.id == preset.id }) else {
                unreadableRecords.append(record)
                continue
            }
            self.records[preset.id] = record as? [String: Any]
            loaded.append(preset)
        }
        presets = Self.sorted(loaded)
    }

    /// Off the main thread, one write after another (`FXStorage`), so the newest list lands last.
    private func write() {
        do {
            let written = try presets.map { preset -> Any in
                if let record = records[preset.id] { return record }
                return try JSONSerialization.jsonObject(with: JSONEncoder().encode(preset))
            }
            let data = try JSONSerialization.data(withJSONObject: written + unreadableRecords,
                                                  options: [.prettyPrinted, .sortedKeys])
            FXStorage.write(data, to: url)
        } catch {
            print("[Layout] Could not save layouts: \(error)")
        }
    }

    private static func sorted(_ presets: [LayoutPreset]) -> [LayoutPreset] {
        presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
