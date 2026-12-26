import AppKit
import Combine
import SwiftUI

/// A mini deck window's content, top to bottom: the title row (number, what is loaded, the
/// Master Layers blend mode, eject, open, close), the video with the layer's opacity and
/// show/hide beside it, then the timeline, the time and the controls row (play, restart, loop,
/// rate, Effects, input mapping). As on a deck, the volume fader, mute and audio output show over the
/// video under the pointer. Its buttons are smaller than a deck's.
/// The deck starts with its window and stops when the window closes.
final class MiniDeckWindowRootView: DeckModelView {
    static let background = DeckLayout.background
    static let padding: CGFloat = 8
    static let spacing: CGFloat = 6
    static let rowSpacing: CGFloat = 5
    static let controlsHeight: CGFloat = 20
    /// Mappable buttons: a deck's are 32×26.
    static let buttonSize = NSSize(width: 26, height: 20)
    /// Borderless toolbar buttons: a deck's are 28×26.
    static let toolbarButtonSize = NSSize(width: 22, height: 20)
    /// The block under the video: timeline, time and controls.
    static let bottomHeight = DeckOverviewBarView.height + rowSpacing + DeckStatusLineView.height + rowSpacing
        + controlsHeight
    static let defaultSize = NSSize(width: 340, height: 284)
    /// Wide enough for the title row's buttons, with no title left between them.
    static let minimumSize = NSSize(width: 240, height: 170)

    let deck: MiniDeckController
    private var player: PlayerViewModel { deck.player }
    private let master: MasterOutputViewModel

    let titleRow: MiniDeckTitleRowView
    let videoOverlay: DeckVideoOverlayView
    let opacityView: MiniDeckLayerOpacityView
    private let overviewBar: DeckOverviewBarView
    private let statusLine: DeckStatusLineView
    let playButton: MappableControlButton
    let restartButton: MappableControlButton
    let loopButton = ToolbarControlButton(symbol: "repeat", pointSize: 11, weight: .medium, size: toolbarButtonSize)
    let rateBar: MiniDeckRateBarView
    /// Opens the Effects window on this mini deck's chain; cyan while an effect is on.
    let effectsButton = ToolbarControlButton(symbol: "fx", pointSize: 11, size: toolbarButtonSize)
    /// Opens the Effects window on a mini deck's tab; the app sets it.
    var showEffects: (Int) -> Void = { _ in }
    let mappingButton: InputMappingButton
    private var preflightHost: NSView?
    private var windowDrag = WindowHeaderDrag()

    init(deck: MiniDeckController, master: MasterOutputViewModel) {
        self.deck = deck
        self.master = master
        // First, so the title row and the opacity bar find the deck's layer from the start.
        deck.master = master
        mappingButton = InputMappingButton(midi: deck.midi, pointSize: 11, size: Self.toolbarButtonSize)
        let player = deck.player
        titleRow = MiniDeckTitleRowView(deck: deck, master: master)
        videoOverlay = DeckVideoOverlayView(player: player, midi: deck.midi, compact: true)
        opacityView = MiniDeckLayerOpacityView(deck: deck, master: master)
        overviewBar = DeckOverviewBarView(player: player, sync: nil, waveform: Just(nil).eraseToAnyPublisher(),
                                          showsHint: false)
        statusLine = DeckStatusLineView(player: player, sync: nil)
        playButton = MappableControlButton(action: .playPause, midi: deck.midi) { [weak player] in
            player?.togglePlayPause()
        }
        restartButton = MappableControlButton(action: .restart, midi: deck.midi) { [weak deck] in
            deck?.restart()
        }
        rateBar = MiniDeckRateBarView(player: player, midi: deck.midi, settings: .shared)
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        wantsLayer = true
        layer?.backgroundColor = Self.background.cgColor

        videoOverlay.makeAudioOutputPicker = { [weak player] dismiss in
            guard let player else { return nil }
            let selection = Binding(get: { player.deckAudioOutput }, set: { player.deckAudioOutput = $0 })
            let controller = NSHostingController(rootView: AudioOutputPopover(selection: selection, dismiss: dismiss))
            controller.sizingOptions = .preferredContentSize
            return controller
        }

        // Play starts when the button goes down, not when it comes up.
        playButton.sendAction(on: [.leftMouseDown])
        restartButton.setSymbol("backward.end.fill", pointSize: 10, weight: .medium)
        loopButton.toolTip = "Loop"
        loopButton.onPress = { [weak player] in
            guard let player, !player.isStillImage else { return }
            player.isLooping.toggle()
        }
        effectsButton.toolTip = "Effects (⌘E)"
        effectsButton.onPress = { [weak self] in
            guard let self else { return }
            self.showEffects(self.deck.number)
        }

        for view in [titleRow, videoOverlay, opacityView, overviewBar, statusLine,
                     playButton, restartButton, loopButton, rateBar, effectsButton, mappingButton] as [NSView] {
            addSubview(view)
        }

        registerForDraggedTypes(NSPasteboard.deckMediaTypes)
        observe(player.$playbackState)
        observe(player.$isLooping)
        observe(player.$isVideoLoaded)
        observe(player.$isStillImage)
        observe(player.$hasActiveFX)
        observe(player.$isFXDisabled)
        observe(player.mediaLoadPreflight.$state)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            deck.start()
        } else {
            // The window is closing: its delegate takes the deck out of it.
            videoOverlay.stop()
            deck.stop()
        }
    }

    // MARK: State

    override func reconcile() {
        super.reconcile()
        let isStill = player.isStillImage
        let showsPause = player.playbackState == .playing
        playButton.setSymbol(showsPause ? "pause.fill" : "play.fill", pointSize: 11, weight: .medium)
        playButton.help = showsPause ? "Pause" : "Play"
        restartButton.help = "Restart from the start of the playback range"

        loopButton.isEnabled = !isStill
        loopButton.isActive = player.isLooping
        effectsButton.isHidden = player.isFXDisabled
        effectsButton.isActive = player.hasActiveFX
        effectsButton.setText("FX", font: .systemFont(ofSize: 10, weight: .bold),
                              color: player.hasActiveFX ? .systemCyan : .white.withAlphaComponent(0.86))

        setPreflightShown(player.mediaLoadPreflight.isActive)
        needsLayout = true
    }

    /// A long file asks before it loads, across the window over the video, so a short window's
    /// narrow video doesn't cut off its buttons.
    private func setPreflightShown(_ shown: Bool) {
        if shown, preflightHost == nil {
            let host = NSHostingView(rootView: MediaLoadPreflightView(preflight: player.mediaLoadPreflight)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.85))))
            host.sizingOptions = []
            host.safeAreaRegions = []
            addSubview(host)
            preflightHost = host
        } else if !shown, let host = preflightHost {
            host.removeFromSuperview()
            preflightHost = nil
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        func round(_ rect: NSRect) -> NSRect { DeckLayout.pixelRounded(rect, scale: scale) }
        let padding = Self.padding
        let width = max(0, bounds.width - padding * 2)
        var y = padding
        titleRow.frame = round(NSRect(x: padding, y: y, width: width, height: MiniDeckTitleRowView.height))
        y += MiniDeckTitleRowView.height + Self.rowSpacing

        // The video takes what the rows leave, 16:9 and centered, with the opacity bar and the
        // show/hide button beside it, as on Master Output.
        let videoAreaWidth = max(0, width - Self.spacing - MiniDeckLayerOpacityView.width)
        let videoAreaHeight = max(0, bounds.height - padding - Self.bottomHeight - Self.rowSpacing - y)
        let videoWidth = min(videoAreaWidth, videoAreaHeight * 16 / 9)
        let videoHeight = videoWidth * 9 / 16
        let video = NSRect(x: padding + (videoAreaWidth - videoWidth) / 2, y: y + (videoAreaHeight - videoHeight) / 2,
                           width: videoWidth, height: videoHeight)
        videoOverlay.frame = round(video)
        // As tall as the deck's waveform strip gives it, across the middle of the video.
        preflightHost?.frame = round(NSRect(x: padding, y: video.midY - 14, width: width, height: 28))
        opacityView.frame = round(NSRect(x: padding + width - MiniDeckLayerOpacityView.width, y: video.minY,
                                         width: MiniDeckLayerOpacityView.width, height: videoHeight))
        y += videoAreaHeight + Self.rowSpacing

        let toolbarSize = Self.toolbarButtonSize
        overviewBar.frame = round(NSRect(x: padding, y: y, width: width, height: DeckOverviewBarView.height))
        y += DeckOverviewBarView.height + Self.rowSpacing
        statusLine.frame = round(NSRect(x: padding, y: y, width: width, height: DeckStatusLineView.height))
        y += DeckStatusLineView.height + Self.rowSpacing

        var x = padding
        let size = Self.buttonSize
        func place(_ view: NSView, width: CGFloat, height: CGFloat, gap: CGFloat) {
            view.setFrame(shape: round(NSRect(x: x, y: y + ((Self.controlsHeight - height) / 2).rounded(),
                                              width: width, height: height)))
            x += width + gap
        }
        place(playButton, width: size.width, height: size.height, gap: 3)
        place(restartButton, width: size.width, height: size.height, gap: 5)
        place(loopButton, width: toolbarSize.width, height: toolbarSize.height, gap: 4)
        // The rate bar takes the FX button's place while that is hidden.
        let effectsWidth = effectsButton.isHidden ? 0 : toolbarSize.width + ToolbarButtonLook.spacing
        let rateWidth = max(40, padding + width - x - 4 - effectsWidth - toolbarSize.width)
        place(rateBar, width: rateWidth, height: MiniDeckRateBarView.height, gap: 4)
        if !effectsButton.isHidden {
            place(effectsButton, width: toolbarSize.width, height: toolbarSize.height, gap: ToolbarButtonLook.spacing)
        }
        place(mappingButton, width: toolbarSize.width, height: toolbarSize.height, gap: 0)
    }

    // MARK: Dropping media

    /// The dragged video, worked out once per drag: telling a video from an image can read the file.
    private var draggedVideo: (sequence: Int, url: URL?)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggedVideoURL(sender) == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggedVideoURL(sender) == nil ? [] : .copy
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        draggedVideo = nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = draggedVideoURL(sender) else { return false }
        player.openDropped(url)
        return true
    }

    /// A mini deck takes video only, not images or PDFs.
    private func draggedVideoURL(_ sender: NSDraggingInfo) -> URL? {
        if let draggedVideo, draggedVideo.sequence == sender.draggingSequenceNumber { return draggedVideo.url }
        let url = sender.draggingPasteboard.deckMediaURL.flatMap {
            !$0.isFileURL || MediaFileSupport.kind(for: $0) == .video ? $0 : nil
        }
        draggedVideo = (sender.draggingSequenceNumber, url)
        return url
    }

    // MARK: Window dragging

    /// The margin under the title bar moves the window, as on a deck.
    private func isUnderTitleBar(_ point: NSPoint) -> Bool {
        guard let window, !videoOverlay.frame.contains(point) else { return false }
        return point.y < window.frame.height - window.contentLayoutRect.height
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isUnderTitleBar(convert(event.locationInWindow, from: nil))
    }

    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool {
        WindowHeaderDrag.delaysOrdering(for: event, in: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, isUnderTitleBar(convert(event.locationInWindow, from: nil)) else {
            windowDrag.cancel()
            return super.mouseDown(with: event)
        }
        windowDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, windowDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard windowDrag.mouseUp() else { return super.mouseUp(with: event) }
    }
}
