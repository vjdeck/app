import AppKit
import IOSurface
import SwiftUI

// MARK: - Multi-Tab Chromium (CEF) Host

extension VJDeckCEFTabController: WebBrowserPageController {
    func updateMirrorSize(width: Int, height: Int) {
        updateMirrorWidth(width, height: height)
    }

    func updatePreviewAtlasSize(width: Int, height: Int) {
        updatePreviewAtlasWidth(width, height: height)
    }

    func fetchInMemory(
        url: URL,
        pageOriginURL: URL?,
        headers: [String: String],
        maxBytes: Int
    ) async -> WebBrowserInMemoryFetchResponse? {
        final class TokenBox: @unchecked Sendable {
            let lock = NSLock()
            var token: UUID?
            var cancelled = false
        }
        let box = TokenBox()
        let urlString = url.absoluteString
        let pageOriginString = pageOriginURL?.absoluteString
        let limit = UInt(max(0, maxBytes))

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let alreadyCancelled = box.lock.withLock { box.cancelled }
                    if alreadyCancelled {
                        continuation.resume(returning: nil)
                        return
                    }

                    let token = self.fetch(
                        inMemoryURL: urlString,
                        pageOriginURL: pageOriginString,
                        headers: headers,
                        maxBytes: limit,
                        timeoutSeconds: WebBrowserWaveformService.inMemoryFetchTimeoutSeconds(forMaxBytes: maxBytes)
                    ) { data, statusCode, mimeType, finalURL, contentRange, expectedTotalBytes in
                        if let data {
                            continuation.resume(returning: WebBrowserInMemoryFetchResponse(
                                data: data,
                                statusCode: statusCode,
                                mimeType: mimeType,
                                finalURL: finalURL.flatMap(URL.init(string:)),
                                contentRange: contentRange,
                                expectedTotalBytes: expectedTotalBytes
                            ))
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }

                    let shouldCancelNow = box.lock.withLock {
                        box.token = token
                        return box.cancelled && token != nil
                    }
                    if shouldCancelNow, let token {
                        self.cancel(inMemoryFetch: token)
                    }
                }
            }
        } onCancel: {
            box.lock.lock()
            box.cancelled = true
            let token = box.token
            box.lock.unlock()
            if let token {
                Task { @MainActor [weak self] in
                    self?.cancel(inMemoryFetch: token)
                }
            }
        }
    }
}

private final class TabContainerView: NSView {
    override func layout() {
        super.layout()
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
        }
    }
}

struct WebBrowserTabHostView: NSViewRepresentable {
    let viewModel: WebBrowserViewModel
    let tabs: [WebBrowserTab]
    let selectedTabID: UUID
    let liveTabIDs: Set<UUID>

    func makeNSView(context: Context) -> NSView {
        let container = TabContainerView(frame: .zero)
        container.clipsToBounds = true
        container.wantsLayer = true
        container.layer?.backgroundColor = WebBrowserChromePalette.backgroundNSColor.cgColor
        context.coordinator.syncTabs(
            in: container,
            tabs: tabs,
            selectedTabID: selectedTabID,
            liveTabIDs: liveTabIDs
        )
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.syncTabs(
            in: nsView,
            tabs: tabs,
            selectedTabID: selectedTabID,
            liveTabIDs: liveTabIDs
        )
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.teardownAll()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    @MainActor
    final class Coordinator {
        private final class TabRuntime {
            let tabID: UUID
            let wrapperView: NSView
            let controller: VJDeckCEFTabController
            let delegate: TabCEFDelegate

            init(tabID: UUID, wrapperView: NSView, controller: VJDeckCEFTabController, delegate: TabCEFDelegate) {
                self.tabID = tabID
                self.wrapperView = wrapperView
                self.controller = controller
                self.delegate = delegate
            }
        }

        private let viewModel: WebBrowserViewModel
        private var runtimes: [UUID: TabRuntime] = [:]
        private var lastSelectedTabID: UUID?

        init(viewModel: WebBrowserViewModel) {
            self.viewModel = viewModel
        }

        func syncTabs(
            in container: NSView,
            tabs: [WebBrowserTab],
            selectedTabID: UUID,
            liveTabIDs: Set<UUID>
        ) {
            let validIDs = Set(tabs.map(\.id))
            // Checked before tabs are hidden or closed, which moves AppKit focus elsewhere.
            let pageHadFocus = runtimes.values.contains { $0.controller.pageHasKeyboardFocus }

            // 1. Tear down closed tabs
            for existingID in Array(runtimes.keys) where !validIDs.contains(existingID) {
                if let runtime = runtimes.removeValue(forKey: existingID) {
                    teardown(runtime)
                }
            }

            // 2. Create runtimes for new tabs
            for tab in tabs where runtimes[tab.id] == nil {
                let runtime = createRuntime(for: tab, in: container)
                runtimes[tab.id] = runtime
            }

            // 3. Keep the active tab and all Deck-routed tabs compositing (unhidden);
            //    hide unrelated background tabs.
            for (id, runtime) in runtimes {
                let keepVisible = liveTabIDs.contains(id)
                if runtime.wrapperView.isHidden == keepVisible {
                    runtime.wrapperView.isHidden = !keepVisible
                }
            }

            // 4. Bring the selected tab's opaque wrapper to the top so it receives
            //    all input and never lets a covered live tab bleed through.
            if let selectedRuntime = runtimes[selectedTabID],
               container.subviews.last !== selectedRuntime.wrapperView {
                selectedRuntime.wrapperView.frame = container.bounds
                container.addSubview(selectedRuntime.wrapperView, positioned: .above, relativeTo: nil)
            }

            // 5. Typing follows the selected tab: when a page had keyboard focus, hand it to the new
            //    tab's page. Otherwise keys would reach the previous tab, which may still be live on a
            //    Deck (Space would pause that output).
            if selectedTabID != lastSelectedTabID {
                lastSelectedTabID = selectedTabID
                if pageHadFocus, let selectedRuntime = runtimes[selectedTabID],
                   !selectedRuntime.controller.pageHasKeyboardFocus {
                    selectedRuntime.controller.focusPage()
                }
            }
        }

        func teardownAll() {
            for runtime in runtimes.values {
                teardown(runtime)
            }
            runtimes.removeAll()
        }

        private func createRuntime(for tab: WebBrowserTab, in container: NSView) -> TabRuntime {
            let delegate = TabCEFDelegate(viewModel: viewModel)
            let initialURL = WebBrowserURLResolver.resolve(tab.urlText)?.absoluteString
                ?? WebBrowserURLResolver.defaultHomeURL.absoluteString

            let controller = VJDeckCEFTabController(
                tabID: tab.id,
                initialURL: initialURL,
                trackerScript: WebBrowserVideoTrackerScript.source,
                delegate: delegate
            )

            let wrapper = NSView(frame: container.bounds)
            wrapper.clipsToBounds = true
            wrapper.autoresizingMask = [.width, .height]
            wrapper.wantsLayer = true
            wrapper.layer?.backgroundColor = WebBrowserChromePalette.backgroundNSColor.cgColor
            wrapper.addSubview(controller.containerView)
            pin(controller.containerView, to: wrapper)

            container.addSubview(wrapper)

            let runtime = TabRuntime(
                tabID: tab.id,
                wrapperView: wrapper,
                controller: controller,
                delegate: delegate
            )
            viewModel.attachPageController(controller, for: tab.id)
            return runtime
        }

        private func teardown(_ runtime: TabRuntime) {
            viewModel.detachPageController(runtime.controller, for: runtime.tabID)
            runtime.controller.close()
            runtime.wrapperView.removeFromSuperview()
        }

        private func pin(_ child: NSView, to parent: NSView) {
            child.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: parent.topAnchor),
                child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
                child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            ])
        }
    }

    private final class TabCEFDelegate: NSObject, VJDeckCEFTabDelegate {
        private weak var viewModel: WebBrowserViewModel?

        init(viewModel: WebBrowserViewModel) {
            self.viewModel = viewModel
        }

        func cefTab(
            _ tabID: UUID,
            didUpdateLoading isLoading: Bool,
            canGoBack: Bool,
            canGoForward: Bool
        ) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleLoadingStateChange(
                    isLoading: isLoading,
                    canGoBack: canGoBack,
                    canGoForward: canGoForward,
                    for: tabID
                )
            }
        }

        func cefTab(_ tabID: UUID, didUpdateURL urlString: String) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleAddressChange(urlString, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didUpdateTitle title: String) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleTitleChange(title, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didUpdateFaviconURLs urls: [String]) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleFaviconChange(urls, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didUpdateProgress progress: Double) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleProgressChange(progress, for: tabID)
            }
        }

        func cefTabDidStartNavigation(_ tabID: UUID) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleNavigationStart(for: tabID)
            }
        }

        func cefTabDidFinishNavigation(_ tabID: UUID) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleNavigationFinish(for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didFailNavigationWithError errorDescription: String) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleNavigationFailureMessage(errorDescription, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didReceiveTrackerPayload payload: [String: Any]) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleTrackerMessage(payload, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didRequestOpenPopupURL urlString: String) {
            guard let url = URL(string: urlString) else { return }
            Task { @MainActor [weak viewModel] in
                viewModel?.openNewTab(url: url, select: true)
            }
        }

        func cefTab(_ tabID: UUID, handleKeyEquivalent event: NSEvent, perform: Bool) -> Bool {
            guard let command = WebBrowserShortcut.command(for: event) else { return false }
            if perform {
                // Runs after the CEF callback returns; Close Tab tears down a browser.
                Task { @MainActor [weak viewModel] in
                    viewModel?.commands.send(command)
                }
            }
            return true
        }

        func cefTab(_ tabID: UUID, didReceiveZeroCopy surface: IOSurfaceRef) {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    WebBrowserCaptureService.shared.deliverExternalIOSurface(surface, for: tabID)
                }
            } else {
                Task { @MainActor in
                    WebBrowserCaptureService.shared.deliverExternalIOSurface(surface, for: tabID)
                }
            }
        }

        func cefTab(_ tabID: UUID, didReceivePreviewAtlasIOSurface surface: IOSurfaceRef) {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    WebBrowserCaptureService.shared.deliverPreviewAtlasIOSurface(surface, for: tabID)
                }
            } else {
                // Copy synchronously before CEF's OnAcceleratedPaint callback returns so the
                // borrowed IOSurface is never read after Chromium may recycle it.
                guard let owned = WebBrowserIOSurfaceExtractor.copyToOwnedPixelBuffer(surface) else { return }
                Task { @MainActor in
                    WebBrowserCaptureService.shared.deliverOwnedPreviewAtlasPixelBuffer(owned, for: tabID)
                }
            }
        }

        func cefTab(
            _ tabID: UUID,
            didObserveMediaManifest body: Data,
            url urlString: String,
            mimeType: String,
            headers: [String: String]
        ) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleObservedManifest(
                    body: body,
                    urlString: urlString,
                    mimeType: mimeType,
                    headers: headers,
                    for: tabID
                )
            }
        }
    }
}
