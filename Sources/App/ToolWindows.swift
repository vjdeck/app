import AppKit
import Combine

/// A tool window that opens from the Open menu and a deck's More menu, and comes back at launch and
/// with a layout, with an input mappings handler that works while it is closed too. `AppDelegate`
/// and `WindowLayouts` go through `all`, so a new one is an entry there.
///
/// Layers, Effects and the Dashboard are not here: Layers follows Master Output, Effects opens on a
/// tab, and the Dashboard can have several windows.
@MainActor
final class ToolWindow {
    typealias Controller = ToolWindowController & RestorableWindowController

    /// Where the Open menu and a deck's More menu list it.
    enum MenuSection { case decks, control }

    let title: String
    let section: MenuSection
    /// Its icon in a deck's More menu.
    let symbol: String
    /// Set for a window that is not final yet: a stable build leaves it out of `all`.
    let beta: BetaFeature?
    /// Where a layout keeps its frame.
    let layoutFrame: WritableKeyPath<WindowLayout, NSRect?>
    /// The mappings handler of the window's model. The model works without the window, from the
    /// first call on.
    let midi: () -> MIDIViewModel?
    private let makeController: () -> Controller
    /// Nil until first used. Its window was then never open, so there is nothing to save.
    private(set) var loaded: Controller?

    private init(_ title: String, section: MenuSection = .control, symbol: String, beta: BetaFeature? = nil,
                 layoutFrame: WritableKeyPath<WindowLayout, NSRect?>, midi: @escaping () -> MIDIViewModel?,
                 controller: @escaping () -> Controller) {
        self.title = title
        self.section = section
        self.symbol = symbol
        self.beta = beta
        self.layoutFrame = layoutFrame
        self.midi = midi
        self.makeController = controller
    }

    /// Built on first use.
    var controller: Controller {
        if let loaded { return loaded }
        let controller = makeController()
        loaded = controller
        return controller
    }

    /// In the order they are restored, saved and listed in the menus.
    static let all: [ToolWindow] = [
        ToolWindow(BeatClockWindowController.windowTitle, symbol: "metronome", layoutFrame: \.bpmClock, midi: { BeatClockModel.shared.midi }) {
            BeatClockWindowController(model: .shared, showDisplayTiming: {
                SettingsWindowController.shared.showWindow(section: .output)
            })
        },
        ToolWindow(TimecodeWindowController.windowTitle, symbol: "timer", layoutFrame: \.timecode, midi: { TimecodeModel.shared.midi }) {
            TimecodeWindowController(model: .shared)
        },
        ToolWindow(CueListWindowController.windowTitle, symbol: "list.number", layoutFrame: \.cueList, midi: { CueListModel.shared.midi }) {
            CueListWindowController(model: .shared, presets: .shared)
        },
        dualDeck,
    ].filter { $0.beta?.isEnabled ?? true }

    /// Its decks' and Master Output's handlers have its mappings.
    static let dualDeck = ToolWindow(DualDeckWindowController.windowTitle, section: .decks, symbol: "rectangle.split.2x1", beta: .dualDeck,
                                     layoutFrame: \.dualDeck, midi: { nil }) {
        DualDeckWindowController(content: {
            let master = MasterOutputWindowController.shared
            return DualDeckWindowView(master: master.viewModel, masterMIDI: master.midiViewModel,
                                      deckNumbers: 1...AppDelegate.maxDeckWindows, deck: { AppDelegate.deckRoot($0) },
                                      openDeck: { AppDelegate.openHiddenDeck($0) },
                                      updater: .shared,
                                      // Each deck has its own FX button, so here Effects is Master's.
                                      moreActions: .openMenu { EffectsWindowController.shared.show(for: nil) })
        }, fillSides: { AppDelegate.fillMasterDecks() })
    }
}

@MainActor
extension DeckTitleRowView.Actions {
    /// What a More menu lists: the Open menu's windows and Settings.
    static func openMenu(showEffects: @escaping () -> Void) -> Self {
        func entries(_ section: ToolWindow.MenuSection) -> [DeckTitleRowView.ToolWindowEntry] {
            ToolWindow.all.filter { $0.section == section }.map { window in
                .init(title: window.title, symbol: window.symbol, show: { window.controller.showWindow() })
            }
        }
        return Self(
            showWebBrowserWindow: { WebBrowserWindowController.shared.showWindow() },
            newDeck: { AppDelegate.openNewDeck() },
            newMiniDeck: { MiniDeckWindows.openNew() },
            deckWindows: entries(.decks),
            showPlaylist: { PlaylistWindowController.shared.showWindow() },
            showEffects: showEffects,
            showMasterOutput: { MasterOutputWindowController.shared.showWindow() },
            showMasterLayers: { LayersWindowController.showWithMasterOutput() },
            toolWindows: entries(.control),
            showDashboard: { DashboardWindows.shared.showFront() },
            showSettings: { SettingsWindowController.shared.showWindow() }
        )
    }
}

@MainActor
extension BeatClockModel {
    static let shared = BeatClockModel(
        master: MasterOutputWindowController.shared.viewModel,
        decks: PlaylistViewModel.shared.$activeDecks.eraseToAnyPublisher(),
        midi: MIDIViewModel(deck: MIDIMappingStore.clockDeck),
        midiClock: .shared
    )
}

@MainActor
extension TimecodeModel {
    static let shared = TimecodeModel(midi: MIDIViewModel(deck: MIDIMappingStore.timecodeDeck))
}

@MainActor
extension CueListModel {
    /// Runs the cues from launch, with the window closed too.
    static let shared = CueListModel(
        library: CueListLibrary(newListSource: TimecodeModel.shared.source),
        timecode: .shared,
        stage: CueStage(master: MasterOutputWindowController.shared.viewModel, effects: .shared),
        midi: MIDIViewModel(deck: MIDIMappingStore.cueListDeck)
    )
}

@MainActor
extension Dashboards {
    /// Follows the inputs of every profile that is ON from launch, with their windows closed too.
    static let shared = Dashboards(store: .shared, engine: .shared, app: .shared, makeMIDI: { MIDIViewModel(deck: $0) })
}

@MainActor
extension DashboardWindows {
    static let shared = DashboardWindows(dashboards: .shared)
}
