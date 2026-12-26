import AppKit

/// What a deck window shows of its deck, which the Dual Deck window can show in its place: the same
/// views move over, so the deck has one of each wherever it is.
@MainActor
struct DeckParts {
    let videoOverlay: DeckVideoOverlayView
    let titleRow: DeckTitleRowView
    /// Holds the waveform, or the importer, the preflight or the still image controls in its place.
    let scene: NSView
    let waveformStrip: DeckWaveformStripView
    let overviewBar: DeckOverviewBarView
    let statusLine: DeckStatusLineView
    let controlsRow: DeckControlsRowView
    let rateFader: DeckRateFaderView

    /// Leaves out what the Dual Deck window shows its own way: its own close button, More
    /// menu, tempo, times, zoom and input mapping buttons, and the hot cues of both decks.
    func setInDualDeck(_ isInDualDeck: Bool) {
        titleRow.showsCloseButton = !isInDualDeck
        titleRow.showsMoreButton = !isInDualDeck
        controlsRow.showsHotCueButton = !isInDualDeck
        controlsRow.showsMappingButton = !isInDualDeck
        statusLine.showsTimes = !isInDualDeck
        waveformStrip.showsZoomButtons = !isInDualDeck
        waveformStrip.onChangeZoom = nil
        waveformStrip.onSpeedPadChange = {}
        waveformStrip.middleOffset = isInDualDeck ? -DualDeckLayout.tagWidth / 2 : 0
        rateFader.showsTempoLine = !isInDualDeck
        if !isInDualDeck { setMinimal(false) }
    }

    /// Leaves out what the Dual Deck window's minimal view has no room for.
    func setMinimal(_ isMinimal: Bool) {
        videoOverlay.isThumbnail = isMinimal
        titleRow.showsTitleOnly = isMinimal
        controlsRow.isMinimal = isMinimal
        statusLine.isHidden = isMinimal
        rateFader.isHidden = isMinimal
    }
}

/// A deck the Dual Deck window can show: a deck window's content.
@MainActor
protocol DualDeckGuest: AnyObject {
    var player: PlayerViewModel { get }
    var midi: MIDIViewModel { get }
    var parts: DeckParts { get }
    /// The deck's own window, hidden while the deck is in the Dual Deck window.
    var window: NSWindow? { get }
    /// That window while it is hidden. AppKit lets go of a window that is not on screen, and the deck
    /// would close with it.
    var hiddenWindow: NSWindow? { get set }
    /// Opened in the Dual Deck window, with nothing on it yet and its own window never shown.
    var isUnused: Bool { get }
    /// Moves the parts into `host`, which lays them out until `takeBackParts()`.
    func lendParts(to host: NSView)
    func takeBackParts()
    /// Opens a file or a web video's link dropped on the deck.
    func openDropped(_ url: URL)
}

// MARK: - Dropping Media

extension NSPasteboard {
    /// What decks and mini decks take: files, and links to web videos.
    static let deckMediaTypes: [PasteboardType] = [.fileURL, .URL]

    /// The first file, or link that Open URL… takes; nil without one.
    var deckMediaURL: URL? {
        let urls = readObjects(forClasses: [NSURL.self]) as? [URL]
        return urls?.first { $0.isFileURL || (try? WebVideoURLValidator.validate($0.absoluteString)) != nil }
    }
}

extension PlayerViewModel {
    /// Opens a dropped file, or downloads a dropped link's video. False on a locked deck, which shows
    /// why it kept its media.
    @discardableResult
    func openDropped(_ url: URL) -> Bool {
        guard url.isFileURL else { return startWebVideoLoad(urlString: url.absoluteString) }
        guard let requestID = beginPendingLoad() else { return false }
        return loadVideo(url: url, resolving: requestID)
    }
}
