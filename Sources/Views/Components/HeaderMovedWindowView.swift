import AppKit

/// The content of a window that its header moves, as a title bar would (`WindowHeaderDrag`): the
/// header's free space drags the window, and a double-click there runs the system's title-bar
/// action. Controls take their own clicks, and one that is off takes them for nothing.
class HeaderMovedWindowView: DeckModelView {
    private var headerDrag = WindowHeaderDrag()

    /// The title and the hairlines of the header, which take no presses: the header beneath moves
    /// the window.
    var headerDecorations: [NSView] { [] }

    /// Whether a point is in the header: the row across the top and the hairline under it.
    func isInHeader(_ point: NSPoint) -> Bool {
        point.y < WindowChrome.headerHeight + 1
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return headerDecorations.contains { $0 === hit } ? self : hit
    }

    /// The title bar takes the first click on an inactive window, so the rest of the header
    /// does too: coming from another app, a drag there moves the window at once instead of
    /// only bringing it forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isInHeader(convert(event.locationInWindow, from: nil))
    }

    /// A Command-press moves the window without bringing it forward, as the title bar does.
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    override func mouseDown(with event: NSEvent) {
        guard let window, isInHeader(convert(event.locationInWindow, from: nil)) else {
            headerDrag.cancel()
            return super.mouseDown(with: event)
        }
        // AppKit hands on the clicks of a control that is off.
        let point = superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        if let control = hitTest(point) as? NSControl, !control.isEnabled { return headerDrag.cancel() }
        headerDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, headerDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard headerDrag.mouseUp() else { return super.mouseUp(with: event) }
    }
}
