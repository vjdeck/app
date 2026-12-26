import AppKit
import Combine

/// The Dual Deck window: Master Output's decks A and B in one window. While it is open their own
/// windows are hidden; closing it, or choosing other decks, brings them back where they were.
@MainActor
final class DualDeckWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = DualDeckWindowView.title
    nonisolated static let stateKey = "dualDeckWindowState"
    nonisolated static let lastFrameKey = "dualDeckLastWindowFrame"

    private let makeContent: () -> DualDeckWindowView
    /// Finds or opens decks for A and B where they have none.
    private let fillSides: () -> Void
    /// Whether the window becomes key as it opens: also when a deck window it hides was.
    private var takesKey = false
    private var leavingFullScreen = Set<AnyCancellable>()

    init(content: @escaping () -> DualDeckWindowView, fillSides: @escaping () -> Void = {}) {
        makeContent = content
        self.fillSides = fillSides
        super.init(stateKey: Self.stateKey, lastFrameKey: Self.lastFrameKey)
    }

    private var content: DualDeckWindowView? { window?.contentView as? DualDeckWindowView }

    override func showWindow() {
        if openWindow == nil { fillSides() }
        super.showWindow()
    }

    override func present(at frame: NSRect?, makeKey: Bool) {
        if let window = openWindow {
            if let frame {
                move(window, to: frame)
                content?.showSavedRow()
            }
            bringForward(window, makeKey: makeKey)
            return
        }
        let window = loadWindow()
        content?.setMinimal(DualDeckViewMode.isMinimal)
        place(window, at: frame)
        takesKey = makeKey
        content?.setActive(true)
        content?.showSavedRow()
        bringForward(window, makeKey: takesKey)
        stateRecorder.setNeedsSave()
    }

    /// Without the unfolded row, as a deck's: the window opens at its folded size, and the row unfolds under it.
    override func savedFrame(of window: NSWindow) -> NSRect {
        DeckWindowGeometry.frameForPersistence(of: window, minimumHeight: (content?.minimumSize ?? DualDeckLayout.minimumSize).height)
    }
    var layoutFrame: NSRect? { openWindow.map(savedFrame) }

    /// `frame` is a folded window's. One saved before the minimum grew can be smaller.
    override func move(_ window: NSWindow, to frame: NSRect) {
        content?.setRowShown(false, animated: false)
        super.move(window, to: SavedWindowFrame.grown(frame, toAtLeast: window.minSize))
    }

    override func makeWindow() -> NSWindow {
        let content = makeContent()
        var size = DualDeckLayout.defaultSize
        if DualDeckViewMode.isMinimal { size.height = DualDeckLayout.minimalDefaultHeight }
        let window = WindowChrome.makeToolWindow(title: Self.windowTitle, contentSize: size)
        content.onDecksChange = { [weak self] arrived, left in
            for deck in left { self?.show(deck) }
            for deck in arrived { self?.hide(deck) }
        }
        window.contentView = content
        return window
    }

    /// The deck an empty side gets as the window opens: an open one it can take, or a new one when
    /// there is no other, of those `canTake` allows. Nil leaves the choice to the user.
    static func deckForEmptySide(other: Int?, open: [Int], all: ClosedRange<Int>, canTake: (Int) -> Bool) -> Int? {
        let others = open.filter { $0 != other }
        return (others.isEmpty ? all.filter { $0 != other } : others).first(where: canTake)
    }

    /// Shows the window of a deck that left. One opened here and changed for another before anything
    /// was on it closes instead.
    private func show(_ deck: any DualDeckGuest) {
        guard let own = deck.window else { return }
        if deck.isUnused, content?.isActive == true {
            own.close()
        } else {
            own.orderFront(nil)
        }
        deck.hiddenWindow = nil
    }

    /// Hides the window of a deck that came in. A full-screen one leaves full screen first, or its
    /// empty Space would stay.
    private func hide(_ deck: any DualDeckGuest) {
        guard let own = deck.window else { return }
        deck.hiddenWindow = own
        guard own.styleMask.contains(.fullScreen) else {
            let wasKey = own.isKeyWindow
            // `orderOut` alone leaves a minimized window in the Dock, where a click would show it empty.
            if own.isMiniaturized { own.orderFront(nil) }
            own.orderOut(nil)
            if wasKey {
                if window?.isVisible == true { window?.makeKey() } else { takesKey = true }
            }
            return
        }
        NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification, object: own).first()
            .sink { [weak self, weak own] _ in
                guard let own, self?.isShowing(deckOf: own) == true else { return }
                own.orderOut(nil)
            }
            .store(in: &leavingFullScreen)
        own.toggleFullScreen(nil)
    }

    private func isShowing(deckOf own: NSWindow) -> Bool {
        DualDeckWindowView.Side.allCases.contains { content?.guest(on: $0)?.window === own }
    }

    override func windowWillClose(_ notification: Notification) {
        // A layout may open it again in the other view.
        if let window, let content {
            DualDeckViewMode.keep(height: savedFrame(of: window).height, minimal: content.isMinimal)
        }
        super.windowWillClose(notification)
        // Quitting closes the decks too: their windows must not flash up.
        guard !AppTermination.hasBegun else { return }
        content?.setActive(false)
        content?.setRowShown(false, animated: false)
    }
}
