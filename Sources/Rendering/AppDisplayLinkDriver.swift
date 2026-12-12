import SwiftUI
import Metal
import QuartzCore

/// AppKit owns the display-to-screen association while rendering remains off
/// the main thread. At most one render can be queued per driver, preventing a
/// slow frame from building an unbounded callback backlog.
///
/// The display links fire on `DisplayLinkThread`, not the main run loop, so deck
/// playback, Syphon and the master output keep the display's cadence while the
/// main thread is busy (starting Chromium when the Web Browser first opens,
/// building a window, a long layout pass).
final class AppDisplayLinkDriver: NSObject, @unchecked Sendable {
    /// Receives the time the frame being drawn will appear on screen
    /// (`CADisplayLink.targetTimestamp`, in `CACurrentMediaTime` seconds).
    private let callback: (CFTimeInterval) -> Void
    private let renderQueue: DispatchQueue
    private let renderQueueKey = DispatchSpecificKey<UInt8>()
    private let stateLock = NSLock()
    private var displayLink: CADisplayLink?
    private var boundScreen: NSScreen?
    private var renderScheduled = false
    private var targetTimestamp: CFTimeInterval = 0
    private var invalidated = false

    convenience init(label: String, callback: @escaping () -> Void) {
        self.init(label: label, frameCallback: { _ in callback() })
    }

    /// For drawing that moves with time: the callback gets the time its frame will be shown.
    init(label: String, frameCallback: @escaping (CFTimeInterval) -> Void) {
        self.callback = frameCallback
        self.renderQueue = DispatchQueue(label: label, qos: .userInteractive)
        self.renderQueue.setSpecific(key: renderQueueKey, value: 1)
    }

    @MainActor
    func start(for view: NSView) {
        install(
            view.displayLink(target: self, selector: #selector(displayLinkDidFire(_:))),
            boundScreen: nil
        )
    }

    @MainActor
    func start(for screen: NSScreen) {
        rebind(to: screen)
    }

    @MainActor
    func rebind(to screen: NSScreen) {
        stateLock.lock()
        guard !invalidated else {
            stateLock.unlock()
            return
        }
        if boundScreen === screen, displayLink != nil {
            stateLock.unlock()
            return
        }
        if let previousLink = displayLink {
            DisplayLinkThread.shared.perform { previousLink.invalidate() }
        }
        displayLink = nil
        boundScreen = nil
        stateLock.unlock()

        install(
            screen.displayLink(target: self, selector: #selector(displayLinkDidFire(_:))),
            boundScreen: screen
        )
    }

    func stop(waitForRender: Bool = false) {
        stateLock.lock()
        let shouldInvalidate = !invalidated
        invalidated = true
        if let link = displayLink {
            // Queued under the lock, so it runs after the link's own add.
            DisplayLinkThread.shared.perform { link.invalidate() }
        }
        displayLink = nil
        boundScreen = nil
        stateLock.unlock()

        guard shouldInvalidate else { return }
        // FFmpeg teardown needs a drained callback queue, while view teardown
        // uses its own invalidation/session guards and must never block main on
        // CAMetalLayer.nextDrawable().
        if waitForRender, DispatchQueue.getSpecific(key: renderQueueKey) == nil {
            renderQueue.sync {}
        }
    }

    @MainActor
    private func install(_ link: CADisplayLink, boundScreen: NSScreen?) {
        stateLock.lock()
        guard !invalidated, displayLink == nil else {
            stateLock.unlock()
            link.invalidate()
            return
        }
        displayLink = link
        self.boundScreen = boundScreen
        // Queued under the lock, so a stop() that takes this link queues its
        // invalidation after the add.
        DisplayLinkThread.shared.perform {
            link.add(to: .current, forMode: .common)
        }
        stateLock.unlock()
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        stateLock.lock()
        guard !invalidated, displayLink === link else {
            stateLock.unlock()
            return
        }
        // A render still waiting on the queue draws for this frame, not the
        // one that scheduled it.
        targetTimestamp = link.targetTimestamp
        guard !renderScheduled else {
            stateLock.unlock()
            return
        }
        renderScheduled = true
        stateLock.unlock()

        renderQueue.async { [weak self] in
            self?.runScheduledRender()
        }
    }

    private func runScheduledRender() {
        stateLock.lock()
        let shouldRender = !invalidated
        let target = targetTimestamp
        stateLock.unlock()

        if shouldRender {
            callback(target)
        }

        stateLock.lock()
        renderScheduled = false
        stateLock.unlock()
    }
}

/// The one thread every `AppDisplayLinkDriver` link fires on. Its callbacks only
/// record the target time and queue a render, so one thread serves them all.
/// Links are added and invalidated on it, in the order they were queued.
private final class DisplayLinkThread: @unchecked Sendable {
    static let shared = DisplayLinkThread()

    private let runLoop: CFRunLoop

    private init() {
        let ready = DispatchSemaphore(value: 0)
        let box = RunLoopBox()
        let thread = Thread {
            box.runLoop = CFRunLoopGetCurrent()
            // A run loop with no source returns at once; the port keeps it running
            // while no display link is installed.
            RunLoop.current.add(NSMachPort(), forMode: .default)
            ready.signal()
            while true {
                RunLoop.current.run()
            }
        }
        thread.name = "com.bada.VJDeck.display-link"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        runLoop = box.runLoop!
    }

    func perform(_ block: @escaping () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    private final class RunLoopBox: @unchecked Sendable {
        var runLoop: CFRunLoop?
    }
}

/// Keeps display-link throttling on a stable target timeline instead of
/// anchoring each frame to the previous callback's jittered timestamp.
struct DisplayLinkFrameThrottle {
    private var nextRenderTime: Double = 0

    mutating func reset() {
        nextRenderTime = 0
    }

    mutating func shouldRender(at now: Double, interval: Double) -> Bool {
        let tolerance = min(0.0015, interval * 0.1)

        if nextRenderTime == 0 {
            nextRenderTime = now + interval
            return true
        }

        guard now + tolerance >= nextRenderTime else { return false }

        repeat {
            nextRenderTime += interval
        } while nextRenderTime <= now

        return true
    }
}
