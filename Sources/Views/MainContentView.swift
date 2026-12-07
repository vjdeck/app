import SwiftUI
import UniformTypeIdentifiers

struct MainContentView: View {
    @StateObject private var playerViewModel = PlayerViewModel()
    @StateObject private var waveformViewModel = WaveformViewModel()
    @StateObject private var syncViewModel = SyncViewModel()
    @StateObject private var midiViewModel = MIDIViewModel(deck: 1)
    @StateObject private var midiHoldState = DeckMIDIHoldState()
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var syphonBrowser = SyphonServerBrowser.shared
    @State private var isWebVideoImportPresented = false
    @State private var webVideoURLText = ""
    /// Disclosure only controls the button row, never hot-cue playback or MIDI.
    @State private var isHotCueExpanded = false
    // Only the small disclosure/row views observe the per-frame reveal state.
    @State private var hotCuePresentation = HotCuePresentation()
    @State private var hotCuePanelHeight: CGFloat?
    @State private var hotCueMinimumHeight: CGFloat = 0

    private var deckLayout: some View {
        GeometryReader { geo in
        let availW = geo.size.width - 20 // padding
        // AppKit window geometry and SwiftUI state arrive on separate passes.
        // Keep the existing panel independent of both during the reveal.
        let availH = hotCuePanelHeight ?? (geo.size.height - 20)
        // Fit 16:9 video within 45% width AND full height
        let videoW = min(availW * 0.45, availH * 16.0 / 9.0)
        let videoH = videoW * 9.0 / 16.0

        VStack(spacing: 0) {
        HStack(alignment: .center, spacing: 10) {

            VideoOverlayView(
                playerViewModel: playerViewModel,
                videoW: videoW,
                videoH: videoH,
                midi: midiViewModel
            )

            // Right panel - expands vertically, video follows
            VStack(alignment: .leading, spacing: 5) {
                // Title row
                HStack(spacing: 6) {
                    WindowDragArea {
                        Text(playerViewModel.syphonInputActive
                             ? "[Syphon] \(playerViewModel.syphonInputServerName ?? "")"
                             : playerViewModel.browserInputActive
                                ? "[Browser] \(playerViewModel.browserInputTitle)"
                                : playerViewModel.videoTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white.opacity(0.7))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    UnloadButton(playerViewModel: playerViewModel)

                    LocalInputMenu(
                        playerViewModel: playerViewModel,
                        servers: syphonBrowser.servers,
                        isURLImportPresented: isWebVideoImportPresented
                    ) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isWebVideoImportPresented.toggle()
                        }
                    }
                    .equatable()

                    DeckWebBrowserButton(playerViewModel: playerViewModel)

                    if !settings.hideToolbarButtons {
                        ToolbarMenu {
                            Button {
                                openNewWindow()
                            } label: {
                                Label("New Deck", systemImage: "plus.rectangle")
                            }

                            Button {
                                PlaylistWindowController.shared.showWindow()
                            } label: {
                                Label("Playlist", systemImage: "list.bullet")
                            }

                            Button {
                                MasterOutputWindowController.shared.showWindow()
                            } label: {
                                Label("Master Output", systemImage: "tv")
                            }

                            Button {
                                WebBrowserWindowController.shared.showWindow()
                            } label: {
                                Label("Web Browser", systemImage: "globe")
                            }
                        }
                    }

                    SettingsButton()
                        .controlSize(.mini)

                    WindowCloseButton()
                }
                .frame(maxWidth: .infinity)

                // Keep the title/buttons row full-width. The rate fader only
                // occupies space below it so the toolbar positions never move.
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        ZStack {
                            if playerViewModel.mediaLoadPreflight.isActive {
                                MediaLoadPreflightView(preflight: playerViewModel.mediaLoadPreflight)
                            } else if isWebVideoImportPresented {
                                WebVideoImportView(
                                    playerViewModel: playerViewModel,
                                    urlText: $webVideoURLText,
                                    isPresented: $isWebVideoImportPresented
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                                .transition(.asymmetric(
                                    insertion: .move(edge: .trailing).combined(with: .opacity),
                                    removal: .move(edge: .trailing).combined(with: .opacity)
                                ))
                            } else if playerViewModel.isStillImage {
                                StillImageControlsView(playerViewModel: playerViewModel)
                                    .frame(maxHeight: .infinity)
                                    .transition(.asymmetric(
                                        insertion: .move(edge: .leading).combined(with: .opacity),
                                        removal: .move(edge: .leading).combined(with: .opacity)
                                    ))
                            } else {
                                // The web importer replaces this exact scene so
                                // opening it never pushes the deck controls down.
                                ScrollingWaveformView(
                                    waveformData: playerViewModel.browserInputActive
                                        ? playerViewModel.browserWaveformData
                                        : waveformViewModel.waveformData,
                                    renderer: playerViewModel.renderer,
                                    playerViewModel: playerViewModel,
                                    onRateChange: { rate in
                                        playerViewModel.setRate(rate)
                                    },
                                    midi: midiViewModel
                                )
                                .frame(maxHeight: .infinity)
                                .transition(.asymmetric(
                                    insertion: .move(edge: .leading).combined(with: .opacity),
                                    removal: .move(edge: .leading).combined(with: .opacity)
                                ))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay {
                            if playerViewModel.isMediaChangeBlockedNoticeVisible {
                                MediaChangeBlockedOverlay()
                                    .transition(
                                        .opacity.combined(with: .scale(scale: 0.96))
                                    )
                            }
                        }
                        .clipped()
                        .animation(.easeInOut(duration: 0.22), value: isWebVideoImportPresented)
                        .animation(
                            .easeInOut(duration: 0.16),
                            value: playerViewModel.isMediaChangeBlockedNoticeVisible
                        )

                        if !playerViewModel.isStillImage {
                            // Track overview bar
                            TrackOverviewBar(
                                waveformData: playerViewModel.browserInputActive
                                    ? playerViewModel.browserWaveformData
                                    : waveformViewModel.waveformData,
                                clock: playerViewModel.playbackClock,
                                onSeek: { position in
                                    playerViewModel.seek(toNormalized: position)
                                },
                                isPlaying: playerViewModel.playbackState == .playing,
                                playerViewModel: playerViewModel,
                                syncedPosition: syncViewModel.syncedPositionSeconds.map {
                                    playerViewModel.durationSeconds > 0 ? $0 / playerViewModel.durationSeconds : nil
                                } ?? nil,
                                videoDuration: playerViewModel.durationSeconds,
                                syncListening: syncViewModel.isListening || syncViewModel.isResyncing,
                                syncOutsideRange: syncViewModel.isOutsideRange
                            )

                            // Time
                            HStack {
                                PlaybackTimeText(clock: playerViewModel.playbackClock)
                                Spacer()
                                if let errorMessage = syncViewModel.errorMessage {
                                    Text(errorMessage)
                                        .foregroundColor(.red.opacity(0.9))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer()
                                } else if let notice = statusInputNotice, notice.isWarning {
                                    inputNoticeText(notice)
                                    Spacer()
                                } else if let range = playerViewModel.playbackRangeFormatted {
                                    Text(range)
                                        .foregroundColor(.white.opacity(0.6))
                                        .lineLimit(1)
                                        .help("Playback range. Right-click to play the whole file again.")
                                        .contextMenu {
                                            Button("Clear Playback Range") {
                                                playerViewModel.clearPlaybackRange()
                                            }
                                        }
                                    Spacer()
                                } else if playerViewModel.browserInputActive && playerViewModel.isBrowserWaveformLoading {
                                    HStack(spacing: 4) {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .scaleEffect(0.6)
                                            .frame(width: 10, height: 10)
                                        Text("Analyzing waveform...")
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    .foregroundColor(.white.opacity(0.5))
                                    Spacer()
                                } else if let notice = statusInputNotice {
                                    inputNoticeText(notice)
                                    Spacer()
                                } else {
                                    #if DEBUG
                                    if playerViewModel.browserInputActive,
                                       let debugSource = playerViewModel.browserWaveformDebugSource {
                                        Text(debugSource)
                                            .foregroundColor(.cyan.opacity(0.65))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer()
                                    }
                                    #endif
                                }
                                Text(playerViewModel.durationFormatted)
                            }
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(.white.opacity(0.35))
                        }

                        // Controls row
                        HStack(spacing: 4) {
                            MappableButton(action: .playPause, midi: midiViewModel) {
                                if playerViewModel.isCueHeld {
                                    playerViewModel.cueLockPlay()
                                } else {
                                    playerViewModel.togglePlayPause()
                                }
                            } label: {
                                Image(systemName: (playerViewModel.playbackState == .playing && !playerViewModel.isCuePreviewing) ? "pause.fill" : "play.fill")
                            }

                            if playerViewModel.isStillImage {
                                DarkButton(icon: "arrow.counterclockwise") {
                                    playerViewModel.resetStillImagePlayback()
                                }
                                .help("Reset playback, rotation, and zoom")
                            }

                            if playerViewModel.isPDF {
                                PDFPageControlsView(playerViewModel: playerViewModel)
                            } else {
                                CueButton(
                                    midi: midiViewModel,
                                    isActive: playerViewModel.isCueHeld,
                                    onPress: { playerViewModel.cuePress() },
                                    onRelease: { playerViewModel.cueRelease() }
                                )
                                .disabled(playerViewModel.isStillImage)

                                // Stop button removed from UI — CUE now restores to the
                                // saved cue point when pressed during playback.
                                // PlayerViewModel.stop() and the .stop MIDI action remain
                                // available for code-level use.

                                MappableButton(action: .loopToggle, midi: midiViewModel) {
                                    playerViewModel.isLooping.toggle()
                                } label: {
                                    Image(systemName: "repeat")
                                        .foregroundColor(playerViewModel.isLooping ? .cyan : .white.opacity(0.5))
                                }
                                .disabled(playerViewModel.isStillImage)
                            }

                            hotCueDisclosureButton

                            Spacer(minLength: 4)

                            DarkButton(icon: "link", isActive: midiViewModel.isMappingMode, activeColor: .orange) {
                                midiViewModel.toggleMappingMode()
                            }

                            DarkButton(
                                icon: playerViewModel.isMediaLoadLocked ? "lock.fill" : "lock.open",
                                isActive: playerViewModel.isMediaLoadLocked
                            ) {
                                playerViewModel.toggleMediaLoadLock()
                            }
                            .help(
                                playerViewModel.isMediaLoadLocked
                                    ? "Media changes are locked during playback"
                                    : "Lock media changes during playback"
                            )

                            MappableButton(
                                action: .autoSync,
                                midi: midiViewModel,
                                isActive: syncViewModel.isActive || syncViewModel.isFailed,
                                activeBorderColor: AutoSyncButtonLabel.accentColor(for: syncViewModel.state)
                            ) {
                                Self.toggleAutoSync(player: playerViewModel, sync: syncViewModel)
                            } label: {
                                AutoSyncButtonLabel(state: syncViewModel.state)
                            }
                            .help(Self.autoSyncHelp(player: playerViewModel, sync: syncViewModel))
                            .disabled(!Self.canToggleAutoSync(player: playerViewModel, sync: syncViewModel))
                        }
                    }
                    .frame(maxWidth: .infinity)

                    PlaybackRateFader(
                        playerViewModel: playerViewModel,
                        midi: midiViewModel
                    )
                }
                .frame(maxHeight: .infinity)
            }
            .frame(minWidth: 200)
        }
        .frame(height: max(0, availH))

        HotCueRevealView(
            presentation: hotCuePresentation,
            player: playerViewModel,
            midi: midiViewModel,
            labelWidth: videoW,
            isExpanded: isHotCueExpanded
        )
        }
        .padding(10)
        } // GeometryReader
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
        // The Window scene derives its resize limit from this SwiftUI frame.
        // NSWindow.minSize alone is overwritten by .contentMinSize.
        .frame(minWidth: AppDelegate.deckMinWidth,
               minHeight: AppDelegate.deckMinHeight + hotCueMinimumHeight)
        .background(HotCueWindowLayout(
            isExpanded: isHotCueExpanded,
            presentation: hotCuePresentation,
            panelHeight: $hotCuePanelHeight,
            minimumHeight: $hotCueMinimumHeight
        ))
    }

    /// Auto Sync's note about the microphone it listens with, in Debug
    /// builds only: the status line has little room. Release builds keep
    /// the note in the logs.
    private var statusInputNotice: MicInputNotice? {
        #if DEBUG
        return syncViewModel.inputNotice
        #else
        return nil
        #endif
    }

    /// A warning outranks the playback range in the status line; the other
    /// notes show only when nothing else does.
    private func inputNoticeText(_ notice: MicInputNotice) -> some View {
        Text(notice.message)
            .foregroundColor(notice.isWarning ? .orange.opacity(0.9) : .white.opacity(0.6))
            .lineLimit(1)
            .truncationMode(.tail)
            .help(notice.detail)
    }

    private var hotCueDisclosureButton: some View {
        Button {
            isHotCueExpanded.toggle()
        } label: {
            HotCueDisclosureIcon(
                presentation: hotCuePresentation,
                isExpanded: isHotCueExpanded
            )
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isHotCueExpanded ? "Hide Hot Cue Buttons" : "Show Hot Cue Buttons")
        .help(isHotCueExpanded
              ? "Hide hot cue buttons. MIDI controls and timeline cues remain active."
              : "Show 8 hot cue buttons. Markers are recommended for everyday use.")
    }

    private var deckPlaybackBindings: some View {
        deckLayout
        .onAppear {
            // Register this deck with playlist system
            PlaylistViewModel.shared.registerDeck(playerViewModel.syphonInstanceNumber, viewModel: playerViewModel)

            midiViewModel.onAction = {
                [weak playerViewModel = playerViewModel, weak syncViewModel = syncViewModel,
                 weak midiHoldState = midiHoldState, weak midiViewModel = midiViewModel] action in
                guard let pvm = playerViewModel, let svm = syncViewModel,
                      let holdState = midiHoldState else { return }
                switch action {
                case .hotCue1, .hotCue2, .hotCue3, .hotCue4,
                     .hotCue5, .hotCue6, .hotCue7, .hotCue8:
                    if let index = action.hotCueIndex {
                        pvm.triggerHotCue(at: index, removing: midiViewModel?.isHotCueShiftHeld == true)
                        // A jump does not change hotCues. Still synchronize the
                        // LED now that this press has resolved its MIDI route.
                        midiViewModel?.updateFeedback(action: action, isOn: pvm.hotCues[index] != nil)
                    }
                case .hotCueShift:
                    break // MIDIViewModel tracks this momentary modifier.
                case .playPause:
                    if pvm.isCueHeld { pvm.cueLockPlay() } else { pvm.togglePlayPause() }
                case .cue: pvm.cuePress()
                case .stop: pvm.stop()
                case .loopToggle:
                    if !pvm.isStillImage { pvm.isLooping.toggle() }
                case .muteToggle:
                    if !pvm.isStillImage { pvm.isMuted.toggle() }
                case .openFile: pvm.openFile()
                case .autoSync:
                    guard Self.canToggleAutoSync(player: pvm, sync: svm) else { return }
                    Self.toggleAutoSync(player: pvm, sync: svm)
                case .nudgeSlow:
                    holdState.pressNudge(.nudgeSlow, on: pvm)
                case .jogWheel, .jogRing:
                    break // Handled by onRelativeCCValue
                case .nudgeFast:
                    holdState.pressNudge(.nudgeFast, on: pvm)
                case .playbackRateReset:
                    pvm.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
                case .volume, .playbackRate:
                    break // Handled by onCCValue
                case .playlistNext, .playlistPrev,
                     .playlistLoadDeck1, .playlistLoadDeck2,
                     .playlistLoadDeck3, .playlistLoadDeck4,
                     .masterCrossfade, .masterCrossfadeA, .masterCrossfadeB,
                     .masterOpacity, .masterToggle,
                     .seekBackward, .seekForward:
                    break // Handled by respective controllers
                }
            }
            midiViewModel.onCCValue = { [weak playerViewModel = playerViewModel] action, value in
                guard let pvm = playerViewModel else { return }
                switch action {
                case .volume where !pvm.isStillImage:
                    pvm.volume = value
                case .playbackRate:
                    pvm.setBasePlaybackRate(
                        DeckPlaybackRate.rate(forNormalizedPosition: value)
                    )
                default:
                    break
                }
            }
            midiViewModel.onRelativeCCValue = {
                [weak playerViewModel = playerViewModel,
                 weak midiHoldState = midiHoldState] action, delta, mode in
                guard action.isRelative, let pvm = playerViewModel,
                      let holdState = midiHoldState else { return }
                holdState.applyJogWheel(
                    action: action,
                    delta: delta,
                    mode: mode,
                    on: pvm
                )
            }
            midiViewModel.onActionRelease = {
                [weak playerViewModel = playerViewModel, weak midiHoldState = midiHoldState] action in
                guard let pvm = playerViewModel, let holdState = midiHoldState else { return }
                if action == .nudgeSlow || action == .nudgeFast {
                    holdState.releaseNudge(action, on: pvm)
                } else if action == .cue {
                    pvm.cueRelease()
                }
            }
            midiViewModel.onFeedbackSyncRequested = {
                [weak midiViewModel = midiViewModel, weak playerViewModel = playerViewModel,
                 weak syncViewModel = syncViewModel] in
                guard let midi = midiViewModel, let player = playerViewModel,
                      let sync = syncViewModel else { return }
                Self.syncMIDIStateFeedback(midi: midi, player: player, sync: sync)
            }
            // Bind MIDI deck to syphon instance number
            midiViewModel.updateDeck(playerViewModel.syphonInstanceNumber)
            syncMIDIStateFeedback()
        }
        .onChange(of: playerViewModel.syphonInstanceNumber) { _, deck in
            midiViewModel.updateDeck(deck)
            PlaylistViewModel.shared.registerDeck(deck, viewModel: playerViewModel)
            syncMIDIStateFeedback()
        }
        .onChange(of: playerViewModel.playbackState) { _, state in
            midiViewModel.updateFeedback(action: .playPause, isOn: state == .playing)
            if state != .playing && syncViewModel.isActive {
                syncViewModel.stopSync()
            }
        }
        .onChange(of: playerViewModel.isLooping) { _, on in
            midiViewModel.updateFeedback(action: .loopToggle, isOn: on)
        }
        .onChange(of: playerViewModel.isCueHeld) { _, on in
            midiViewModel.updateFeedback(action: .cue, isOn: on)
        }
        .onChange(of: playerViewModel.isMuted) { _, on in
            midiViewModel.updateFeedback(action: .muteToggle, isOn: on)
        }
        .onChange(of: syncViewModel.isActive) { _, on in
            midiViewModel.updateFeedback(action: .autoSync, isOn: on)
            if on {
                playerViewModel.beginSyncRateControl()
            } else {
                playerViewModel.endSyncRateControl()
            }
        }
        .onChange(of: playerViewModel.activeNudgeRate) { oldRate, newRate in
            let oldSlow = oldRate.map { $0 < 1.0 } ?? false
            let newSlow = newRate.map { $0 < 1.0 } ?? false
            if oldSlow != newSlow {
                midiViewModel.updateFeedback(action: .nudgeSlow, isOn: newSlow)
            }
            let oldFast = oldRate.map { $0 > 1.0 } ?? false
            let newFast = newRate.map { $0 > 1.0 } ?? false
            if oldFast != newFast {
                midiViewModel.updateFeedback(action: .nudgeFast, isOn: newFast)
            }
        }
        .onChange(of: playerViewModel.basePlaybackRate) { _, _ in
            syncMIDIStateFeedback()
        }
        .onChange(of: playerViewModel.hotCues) { _, hotCues in
            midiViewModel.updateHotCueFeedback(hotCues)
        }
        .onChange(of: isHotCueExpanded) { _, expanded in
            if !expanded { midiViewModel.setLocalHotCueShiftHeld(false) }
        }
    }

    var body: some View {
        deckPlaybackBindings
        .onChange(of: playerViewModel.mediaLoadPreflight.isActive) { _, active in
            if active { isWebVideoImportPresented = false }
        }
        .onDisappear {
            midiViewModel.cancelMapping()
            midiHoldState.cancel(on: playerViewModel)
            midiViewModel.onAction = nil
            midiViewModel.onActionRelease = nil
            midiViewModel.onCCValue = nil
            midiViewModel.onRelativeCCValue = nil
            midiViewModel.onFeedbackSyncRequested = nil
            PlaylistViewModel.shared.unregisterDeck(playerViewModel.syphonInstanceNumber)
            syncViewModel.stopSync()
            playerViewModel.cleanup()
        }
        .onChange(of: playerViewModel.loadedVideoURL) { _, url in
            syncViewModel.stopSync()
            if url == nil {
                resetFileSyncAudio()
            }
        }
        .onChange(of: playerViewModel.browserSyncAudioURL) { _, url in
            // Another video in the routed tab, or the tab is gone.
            syncViewModel.stopSync()
            if let url {
                syncViewModel.prepareAudio(url: url)
            } else if playerViewModel.earlyAudioURL == nil,
                      playerViewModel.fallbackAudioSourceURL == nil {
                syncViewModel.resetPreparedAudio()
            }
        }
        .onChange(of: playerViewModel.isVideoLoaded) { _, loaded in
            if !loaded {
                waveformViewModel.clear()
            }
        }
        .onReceive(AppSettings.shared.$normalizeAudio.dropFirst()) { enabled in
            playerViewModel.setNormalize(enabled)
        }
        .onReceive(AppSettings.shared.$masterTempo.dropFirst()) { enabled in
            playerViewModel.setMasterTempo(enabled)
        }
        .onChange(of: playerViewModel.fallbackAudioSourceURL) { _, url in
            guard let url else {
                resetFileSyncAudio()
                return
            }
            if playerViewModel.earlyAudioURL != nil { return }
            let originalURL = playerViewModel.markerSourceURL ?? url
            waveformViewModel.loadWaveform(from: url, cacheKey: originalURL)
            syncViewModel.prepareAudio(url: url)
        }
        .onChange(of: playerViewModel.earlyAudioURL) { _, url in
            guard let url else {
                resetFileSyncAudio()
                return
            }
            let originalURL = playerViewModel.markerSourceURL ?? url
            waveformViewModel.loadWaveform(from: url, cacheKey: originalURL)
            // The audio the Deck plays. It can arrive after the file loaded and the file's own
            // decode became the reference; that one stays in use until this one is ready.
            syncViewModel.prepareAudio(url: url, sameAudioAs: playerViewModel.fallbackAudioSourceURL)
        }
        .onAppear {
            waveformViewModel.cachedMarkersCallback = { markers in
                playerViewModel.restoreMarkers(markers)
            }
            waveformViewModel.cachedCueCallback = { cue in
                playerViewModel.restoreCuePoint(cue)
            }
            waveformViewModel.cachedHotCuesCallback = { hotCues in
                playerViewModel.restoreHotCues(hotCues)
            }
            waveformViewModel.cachedPlaybackRangeCallback = { range in
                playerViewModel.restorePlaybackRange(range)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first(where: {
                $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            }) else { return false }

            guard let requestID = playerViewModel.beginPendingLoad() else {
                return true
            }
            FileDropURLLoader.load(from: provider) { result in
                Task { @MainActor in
                    switch result {
                    case .success(let url):
                        playerViewModel.loadVideo(url: url, resolving: requestID)
                    case .failure(let error):
                        guard playerViewModel.cancelPendingLoad(requestID) else { return }
                        print("[File Drop] Failed to resolve dropped file: \(error.localizedDescription)")
                    }
                }
            }
            return true
        }
    }

    /// Auto Sync matches against the loaded file's audio, or a routed web video's once its
    /// waveform has been analyzed, after that audio is prepared. A running sync can always be stopped.
    private static func canToggleAutoSync(player: PlayerViewModel, sync: SyncViewModel) -> Bool {
        sync.isActive || (player.canAutoSync && sync.isReferenceReady)
    }

    private static func autoSyncHelp(player: PlayerViewModel, sync: SyncViewModel) -> String {
        if sync.isOutsideRange {
            return "Auto Sync: the audio is outside the playback range, which keeps looping until the audio returns"
        }
        guard !canToggleAutoSync(player: player, sync: sync) else { return "Auto Sync" }
        switch sync.referenceAudio {
        case .preparing:
            return "Auto Sync: preparing the audio to match against"
        case .ready:
            // Only a routed web video can have its audio ready without a timeline to seek.
            return "Auto Sync: this video can't seek"
        case .none, .failed:
            return "Auto Sync: no audio to match against"
        }
    }

    /// Starts or stops Auto Sync on this Deck's file or routed web video.
    private static func toggleAutoSync(player: PlayerViewModel, sync: SyncViewModel) {
        if sync.isActive {
            sync.stopSync()
            return
        }
        sync.startSync(
            currentTime: { [weak player] in player?.autoSyncPlaybackTime ?? 0 },
            playbackRange: { [weak player] in player?.playbackRangeSeconds },
            onSeek: { [weak player] time in player?.autoSyncSeek(to: time) ?? false },
            onRateAdjust: { [weak player] rate in player?.setSyncPlaybackRate(rate) }
        )
    }

    /// A file's audio went away. A routed web video's stays prepared.
    private func resetFileSyncAudio() {
        guard playerViewModel.browserSyncAudioURL == nil else { return }
        syncViewModel.resetPreparedAudio()
    }

    private func syncMIDIStateFeedback() {
        Self.syncMIDIStateFeedback(
            midi: midiViewModel,
            player: playerViewModel,
            sync: syncViewModel
        )
    }

    private static func syncMIDIStateFeedback(
        midi: MIDIViewModel,
        player: PlayerViewModel,
        sync: SyncViewModel
    ) {
        midi.updateFeedback(
            action: .playPause,
            isOn: player.playbackState == .playing
        )
        midi.updateFeedback(action: .cue, isOn: player.isCueHeld)
        midi.updateFeedback(action: .loopToggle, isOn: player.isLooping)
        midi.updateFeedback(action: .muteToggle, isOn: player.isMuted)
        midi.updateFeedback(action: .autoSync, isOn: sync.isActive)
        midi.updateHotCueFeedback(player.hotCues)
        midi.updateFeedback(
            action: .nudgeSlow,
            isOn: player.activeNudgeRate.map { $0 < 1.0 } ?? false
        )
        midi.updateFeedback(
            action: .nudgeFast,
            isOn: player.activeNudgeRate.map { $0 > 1.0 } ?? false
        )
    }

    private func openNewWindow() {
        let deckCount = NSApplication.shared.windows.filter { $0.identifier == AppDelegate.deckWindowTag }.count
        guard deckCount < 4 else { return }

        let currentFrame = NSApplication.shared.keyWindow.map {
            DeckWindowGeometry.frameForPersistence(of: $0, minimumHeight: AppDelegate.deckMinHeight)
        } ?? NSRect(x: 0, y: 0, width: AppDelegate.deckDefaultWidth, height: AppDelegate.deckDefaultHeight)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: currentFrame.width, height: currentFrame.height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.delegate = WindowCloseDelegate.shared
        window.identifier = AppDelegate.deckWindowTag
        AppDelegate.applyDeckStyle(window)

        window.contentView = NSHostingView(rootView: MainContentView().preferredColorScheme(.dark).ignoresSafeArea())
        window.setFrame(NSRect(x: currentFrame.origin.x + 30, y: currentFrame.origin.y - 30,
                               width: currentFrame.width, height: currentFrame.height), display: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private struct MediaChangeBlockedOverlay: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.58)

            HStack(spacing: 9) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text("DECK LOCKED")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                    Text("Pause playback or unlock to change media")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.white.opacity(0.7))
                }
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.black.opacity(0.9))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.orange.opacity(0.7), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Media changes are locked during playback")
    }
}
