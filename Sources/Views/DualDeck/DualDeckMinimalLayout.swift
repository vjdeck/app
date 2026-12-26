import AppKit

/// The minimal view: everything beside the waveforms is in one row at the top, with the window's own
/// buttons. The two decks mirror each other around the window's middle, where the videos meet and a
/// centered playhead is.
extension DualDeckLayout {
    static let minimalHeaderHeight: CGFloat = 48
    /// As wide as in the full view, so that changing views keeps the width.
    static let minimalMinimumSize = NSSize(width: minimumSize.width, height: minimalHeight(strip: stripHeight.minimum))
    static let minimalDefaultHeight = minimalHeight(strip: 40)
    /// The title and the times, over the timeline.
    static let minimalTitleHeight: CGFloat = 16
    /// The tempo with the rate under it.
    static let minimalTempoWidth: CGFloat = 50
    /// Between the title and the times.
    static let minimalTimesGap: CGFloat = 6
    private static let minimalVideoSize = NSSize(width: 64, height: 36)
    /// Room for the window's buttons on the right, and as much on the left.
    private static let minimalSideInset: CGFloat = 6 + ToolbarButtonLook.width * 3 + ToolbarButtonLook.spacing * 2 + 10
    /// With less room for the title and the timeline, loop and Auto Sync make way for them.
    private static let minimalInfoWidth: CGFloat = 150

    private static func minimalHeight(strip: CGFloat) -> CGFloat {
        minimalHeaderHeight + strip * 2 + pairSpacing + padding
    }

    /// What is left on each side for its controls, its title and its timeline.
    private static func minimalSideWidth(_ width: CGFloat) -> CGFloat {
        width / 2 - minimalSideInset - spacing / 2 - minimalVideoSize.width - minimalTempoWidth - spacing * 3
    }

    /// Whether a window this wide has no room for loop and Auto Sync.
    static func isMinimalNarrow(width: CGFloat) -> Bool {
        minimalSideWidth(width) - DeckControlsRowView.minimalWidth < minimalInfoWidth
    }

    /// `controls` is each deck's controls row's width.
    init(minimalSize size: NSSize, controls: (a: CGFloat, b: CGFloat), scale: CGFloat) {
        let spacing = Self.spacing, video = Self.minimalVideoSize, tempo = Self.minimalTempoWidth
        let stripHeight = (size.height - Self.minimalHeight(strip: 0)) / 2
        let rowMiddle = Self.minimalHeaderHeight / 2
        let infoHeight = Self.minimalTitleHeight + Self.rowSpacing + DeckOverviewBarView.height
        let infoTop = rowMiddle - infoHeight / 2

        func side(isB: Bool) -> Side {
            /// A's place, or B's across the window's middle from it.
            func round(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
                DeckLayout.pixelRounded(NSRect(x: isB ? size.width - x - width : x, y: y, width: width, height: height),
                                        scale: scale)
            }
            var side = Side()
            let stripTop = Self.minimalHeaderHeight + (isB ? stripHeight + Self.pairSpacing : 0)
            let strip = NSRect(x: Self.padding, y: stripTop, width: size.width - Self.padding * 2, height: stripHeight)
            side.tag = DeckLayout.pixelRounded(NSRect(x: strip.minX, y: stripTop, width: Self.tagWidth, height: stripHeight),
                                               scale: scale)
            side.strip = DeckLayout.pixelRounded(NSRect(x: strip.minX + Self.tagWidth, y: stripTop,
                                                        width: strip.width - Self.tagWidth, height: stripHeight), scale: scale)

            let controlsWidth = isB ? controls.b : controls.a
            let infoX = Self.minimalSideInset + controlsWidth + spacing
            let infoWidth = max(0, Self.minimalSideWidth(size.width) - controlsWidth)
            side.controlsRow = round(Self.minimalSideInset, rowMiddle - DeckControlsRowView.height / 2,
                                     controlsWidth, DeckControlsRowView.height)
            side.titleRow = round(infoX, infoTop, infoWidth, Self.minimalTitleHeight)
            side.overviewBar = round(infoX, infoTop + infoHeight - DeckOverviewBarView.height,
                                     infoWidth, DeckOverviewBarView.height)
            side.numbers = round(infoX, infoTop, infoWidth + spacing + tempo, infoHeight)
            side.video = round(size.width / 2 - spacing / 2 - video.width, rowMiddle - video.height / 2,
                               video.width, video.height)
            return side
        }
        a = side(isB: false)
        b = side(isB: true)
    }
}

/// Which view the Dual Deck window has, full or minimal, how high each was, and whether the full one has
/// its hot cues and crossfader unfolded: kept for the next launch.
@MainActor
enum DualDeckViewMode {
    nonisolated static let minimalKey = "dualDeckIsMinimal"
    nonisolated static let rowKey = "dualDeckShowsRow"
    nonisolated static let heightKeys = (full: "dualDeckFullHeight", minimal: "dualDeckMinimalHeight")

    static var isMinimal: Bool {
        get { UserDefaults.standard.bool(forKey: minimalKey) }
        set { UserDefaults.standard.set(newValue, forKey: minimalKey) }
    }

    /// As the user left it: the row is folded in the minimal view and while the window is closed.
    static var showsRow: Bool {
        get { UserDefaults.standard.bool(forKey: rowKey) }
        set { UserDefaults.standard.set(newValue, forKey: rowKey) }
    }

    /// The window's height when it last had a view.
    static func height(minimal: Bool) -> CGFloat? {
        let height = UserDefaults.standard.double(forKey: minimal ? heightKeys.minimal : heightKeys.full)
        return height.isFinite && height > 0 ? height : nil
    }

    static func keep(height: CGFloat, minimal: Bool) {
        UserDefaults.standard.set(Double(height), forKey: minimal ? heightKeys.minimal : heightKeys.full)
    }
}
