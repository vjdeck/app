import AppKit
import Combine
import CoreVideo
import Foundation
import IOSurface

/// Source element type mirrored directly from Chromium's GPU texture into VJDeck.
enum WebBrowserSourceMode: String, CaseIterable, Identifiable {
    /// Mirrors the active `<video>` element at its full native `videoWidth × videoHeight`.
    case video
    /// Mirrors the largest active `<canvas>` element (e.g. Shadertoy, WebGL, Hydra).
    case canvas

    var id: String { rawValue }

    var label: String {
        switch self {
        case .video:  return "Video"
        case .canvas: return "Canvas"
        }
    }
}

/// Lock-protected, actor-independent store for the latest zero-copy browser frames
/// (`IOSurface`-backed `CVPixelBuffer`) keyed per tab ID, plus a pinned primary tab
/// for Master Output. Display-link render threads read directly without
/// crossing `@MainActor`.
final class WebBrowserSharedFrameStore: @unchecked Sendable {
    static let shared = WebBrowserSharedFrameStore()

    private let lock = NSLock()
    private var framesByTabID: [UUID: CVPixelBuffer] = [:]
    private var previewAtlasByTabID: [UUID: CVPixelBuffer] = [:]
    private var primaryTabID: UUID?
    private var fallbackBuffer: CVPixelBuffer?

    func setPrimaryTabID(_ tabID: UUID?) {
        lock.lock()
        primaryTabID = tabID
        lock.unlock()
    }

    func store(_ buffer: CVPixelBuffer?, for tabID: UUID) {
        lock.lock()
        if let buffer {
            framesByTabID[tabID] = buffer
        } else {
            framesByTabID.removeValue(forKey: tabID)
        }
        lock.unlock()
    }

    func storeFallback(_ buffer: CVPixelBuffer?) {
        lock.lock()
        fallbackBuffer = buffer
        lock.unlock()
    }

    func storePreviewAtlas(_ buffer: CVPixelBuffer?, for tabID: UUID) {
        lock.lock()
        if let buffer {
            previewAtlasByTabID[tabID] = buffer
        } else {
            previewAtlasByTabID.removeValue(forKey: tabID)
        }
        lock.unlock()
    }

    func copyLatestPreviewAtlasPixelBuffer(for tabID: UUID) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return previewAtlasByTabID[tabID]
    }

    func removeTab(_ tabID: UUID) {
        lock.lock()
        framesByTabID.removeValue(forKey: tabID)
        previewAtlasByTabID.removeValue(forKey: tabID)
        if primaryTabID == tabID {
            primaryTabID = nil
        }
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        framesByTabID.removeAll()
        previewAtlasByTabID.removeAll()
        primaryTabID = nil
        fallbackBuffer = nil
        lock.unlock()
    }

    /// Returns the latest zero-copy frame for a specific browser tab (used by Deck 1~4
    /// and the per-tab GPU preview sidebar). If `tabID` is `nil`, returns the pinned
    /// primary tab's frame (used by Master Output).
    func copyLatestPixelBuffer(for tabID: UUID? = nil) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if let tabID {
            return framesByTabID[tabID] ?? fallbackBuffer
        }
        if let primaryTabID, let buffer = framesByTabID[primaryTabID] {
            return buffer
        }
        return fallbackBuffer
    }

    func hasLatestFrame(for tabID: UUID? = nil) -> Bool {
        copyLatestPixelBuffer(for: tabID) != nil
    }
}

/// Zero-copy helper for the `IOSurfaceRef` frames Chromium (CEF) hands over from
/// `OnAcceleratedPaint`.
enum WebBrowserIOSurfaceExtractor {
    /// Zero-copy wraps an `IOSurfaceRef` in a Metal-compatible `CVPixelBuffer`.
    static func wrapInPixelBuffer(_ surface: IOSurfaceRef) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var unmanaged: Unmanaged<CVPixelBuffer>?
        let status = CVPixelBufferCreateWithIOSurface(
            kCFAllocatorDefault,
            surface,
            attrs as CFDictionary,
            &unmanaged
        )
        guard status == kCVReturnSuccess else { return nil }
        return unmanaged?.takeRetainedValue()
    }

    /// Copies a borrowed CEF `OnAcceleratedPaint` `IOSurfaceRef` into an app-owned Metal-compatible
    /// `CVPixelBuffer` synchronously during the paint callback so Chromium can safely recycle its
    /// pooled surface without tearing or cross-frame corruption in the preview atlas.
    static func copyToOwnedPixelBuffer(_ surface: IOSurfaceRef) -> CVPixelBuffer? {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return nil }

        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var dstBuffer: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &dstBuffer
        )
        guard createStatus == kCVReturnSuccess, let dst = dstBuffer else { return nil }

        guard IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return nil }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }

        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        guard let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let srcBase = IOSurfaceGetBaseAddress(surface)
        let srcBytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let dstBytesPerRow = CVPixelBufferGetBytesPerRow(dst)
        let copyBytesPerRow = min(width * 4, min(srcBytesPerRow, dstBytesPerRow))
        guard copyBytesPerRow > 0 else { return nil }

        if srcBytesPerRow == dstBytesPerRow && copyBytesPerRow == srcBytesPerRow {
            memcpy(dstBase, srcBase, srcBytesPerRow * height)
        } else {
            for row in 0..<height {
                memcpy(
                    dstBase.advanced(by: row * dstBytesPerRow),
                    srcBase.advanced(by: row * srcBytesPerRow),
                    copyBytesPerRow
                )
            }
        }
        return dst
    }
}

/// Publishes per-tab zero-copy GPU frames pushed by each Chromium (CEF) tab's hidden
/// shared-texture mirror. Each tab publishes its own `CVPixelBuffer` so multiple tabs
/// can drive different Decks (e.g. Tab 1 → Deck 1, Tab 2 → Deck 2) independently
/// without switching tabs disturbing any live Deck.
@MainActor
final class WebBrowserCaptureService: NSObject, ObservableObject {
    enum CaptureState: Equatable {
        case idle
        case waitingForSource
        case live(width: Int, height: Int)
        case corsBlocked
        case error(String)

        var isLive: Bool {
            if case .live = self { return true }
            return false
        }
    }

    private final class TabCaptureSession {
        let tabID: UUID
        var hasActiveSource = false
        var isCORSBlocked = false
        var isPreviewAtlasActive = false
        var state: CaptureState = .waitingForSource

        init(tabID: UUID) {
            self.tabID = tabID
        }
    }

    static let shared = WebBrowserCaptureService()

    @Published private(set) var isAvailable = false
    /// Per-tab capture states for the browser toolbar.
    @Published private(set) var tabStates: [UUID: CaptureState] = [:]
    /// Per-tab titles for Decks displaying `[Browser] <tab title>`.
    @Published private(set) var tabTitles: [UUID: String] = [:]
    /// Tab IDs currently alive in the browser window.
    @Published private(set) var activeTabIDs: Set<UUID> = []
    /// Active tab ID for the Master Output `Browser` source.
    @Published private(set) var primaryOutputTabID: UUID?

    @Published var pageTitle: String = "Web Browser"

    private var sessions: [UUID: TabCaptureSession] = [:]
    nonisolated private let frameStore = WebBrowserSharedFrameStore.shared

    func state(for tabID: UUID) -> CaptureState {
        tabStates[tabID] ?? (isAvailable ? .waitingForSource : .idle)
    }

    func title(for tabID: UUID?) -> String {
        if let tabID, let t = tabTitles[tabID], !t.isEmpty {
            return t
        }
        return pageTitle
    }

    // MARK: - Frame Access (Display-link threads)

    nonisolated func copyLatestPixelBuffer(for tabID: UUID? = nil) -> CVPixelBuffer? {
        frameStore.copyLatestPixelBuffer(for: tabID)
    }

    nonisolated var hasLatestFrame: Bool {
        frameStore.hasLatestFrame(for: nil)
    }

    #if VJDECK_TESTING
    func setStateForTesting(
        isAvailable: Bool,
        pixelBuffer: CVPixelBuffer?,
        pageTitle: String = "Test Browser",
        tabID: UUID? = nil
    ) {
        self.pageTitle = pageTitle
        if let tabID {
            if isAvailable {
                activeTabIDs.insert(tabID)
                tabTitles[tabID] = pageTitle
                frameStore.store(pixelBuffer, for: tabID)
                if primaryOutputTabID == nil {
                    primaryOutputTabID = tabID
                    frameStore.setPrimaryTabID(tabID)
                }
                if let pixelBuffer {
                    tabStates[tabID] = .live(
                        width: CVPixelBufferGetWidth(pixelBuffer),
                        height: CVPixelBufferGetHeight(pixelBuffer)
                    )
                } else {
                    tabStates[tabID] = .waitingForSource
                }
            } else {
                activeTabIDs.remove(tabID)
                tabTitles.removeValue(forKey: tabID)
                tabStates.removeValue(forKey: tabID)
                frameStore.removeTab(tabID)
            }
        } else {
            if isAvailable {
                frameStore.storeFallback(pixelBuffer)
            } else {
                activeTabIDs.removeAll()
                tabTitles.removeAll()
                tabStates.removeAll()
                primaryOutputTabID = nil
                frameStore.clearAll()
            }
        }
        self.isAvailable = isAvailable
    }
    #endif

    // MARK: - Window Lifecycle

    func activate() {
        isAvailable = true
        for (id, session) in sessions where session.state == .idle {
            setTabState(.waitingForSource, for: session)
            tabStates[id] = .waitingForSource
        }
    }

    func deactivate() {
        sessions.removeAll()
        tabStates.removeAll()
        tabTitles.removeAll()
        activeTabIDs.removeAll()
        primaryOutputTabID = nil
        frameStore.clearAll()
        isAvailable = false
    }

    // MARK: - Per-Tab Lifecycle

    func registerTab(_ tabID: UUID, title: String) {
        activeTabIDs.insert(tabID)
        tabTitles[tabID] = title
        let session = sessions[tabID] ?? {
            let s = TabCaptureSession(tabID: tabID)
            sessions[tabID] = s
            return s
        }()
        if tabStates[tabID] == nil || (isAvailable && tabStates[tabID] == .idle) {
            let next: CaptureState = isAvailable ? .waitingForSource : .idle
            session.state = next
            tabStates[tabID] = next
        }
        if primaryOutputTabID == nil {
            setPrimaryOutputTab(tabID)
        }
    }

    func updateTitle(_ title: String, for tabID: UUID) {
        tabTitles[tabID] = title
        if primaryOutputTabID == tabID {
            pageTitle = title
        }
    }

    func setPrimaryOutputTab(_ tabID: UUID?) {
        primaryOutputTabID = tabID
        frameStore.setPrimaryTabID(tabID)
        if let tabID, let title = tabTitles[tabID] {
            pageTitle = title
        } else {
            pageTitle = "Web Browser"
        }
    }

    func removeTab(_ tabID: UUID) {
        sessions.removeValue(forKey: tabID)
        activeTabIDs.remove(tabID)
        tabStates.removeValue(forKey: tabID)
        tabTitles.removeValue(forKey: tabID)
        frameStore.removeTab(tabID)
        if primaryOutputTabID == tabID {
            primaryOutputTabID = nil
            frameStore.setPrimaryTabID(nil)
        }
    }

    func updateExpectedSource(
        for tabID: UUID,
        width: Int,
        height: Int,
        hasSource: Bool,
        corsBlocked: Bool
    ) {
        let session = sessions[tabID] ?? {
            let s = TabCaptureSession(tabID: tabID)
            sessions[tabID] = s
            return s
        }()

        session.isCORSBlocked = corsBlocked
        session.hasActiveSource = hasSource && !corsBlocked && width > 0 && height > 0

        if corsBlocked {
            clearFrame(for: session)
            setTabState(.corsBlocked, for: session)
            return
        }

        if !session.hasActiveSource {
            clearFrame(for: session)
            if isAvailable {
                setTabState(.waitingForSource, for: session)
            }
        }
        // With an active source, frames arrive via `deliverExternalIOSurface`.
    }

    private func clearFrame(for session: TabCaptureSession) {
        frameStore.store(nil, for: session.tabID)
    }

    // MARK: - Zero-Copy GPU Publishing

    /// Direct zero-copy `IOSurface` handoff from CEF `OnAcceleratedPaint`.
    ///
    /// Intentional trade-off: CEF documents this surface as pooled and valid only during the
    /// callback (clients should copy it into a texture they own). It is published as-is instead,
    /// and Decks and Master Output read it later, to avoid a GPU copy per frame. If
    /// Chromium reuses the buffer while it is still being read, an output frame can tear or
    /// briefly show another frame's pixels.
    func deliverExternalIOSurface(_ surface: IOSurfaceRef, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.hasActiveSource else { return }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }

        // Publish zero-copy CVPixelBuffer into this tab's slot (Decks + Preview + Master Output)
        if let pixelBuffer = WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface) {
            frameStore.store(pixelBuffer, for: session.tabID)
        }

        setTabState(.live(width: width, height: height), for: session)
    }

    func setPreviewAtlasActive(_ active: Bool, for tabID: UUID) {
        if let session = sessions[tabID] {
            session.isPreviewAtlasActive = active
        }
        if !active {
            frameStore.storePreviewAtlas(nil, for: tabID)
        }
    }

    func deliverPreviewAtlasIOSurface(_ surface: IOSurfaceRef, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.isPreviewAtlasActive else { return }
        guard let pixelBuffer = WebBrowserIOSurfaceExtractor.copyToOwnedPixelBuffer(surface) else { return }
        frameStore.storePreviewAtlas(pixelBuffer, for: tabID)
    }

    func deliverOwnedPreviewAtlasPixelBuffer(_ pixelBuffer: CVPixelBuffer, for tabID: UUID) {
        guard isAvailable, let session = sessions[tabID], session.isPreviewAtlasActive else { return }
        frameStore.storePreviewAtlas(pixelBuffer, for: tabID)
    }

    func clearPreviewAtlas(for tabID: UUID) {
        sessions[tabID]?.isPreviewAtlasActive = false
        frameStore.storePreviewAtlas(nil, for: tabID)
    }

    private func setTabState(_ next: CaptureState, for session: TabCaptureSession) {
        if session.state != next {
            session.state = next
            tabStates[session.tabID] = next
        }
    }
}
