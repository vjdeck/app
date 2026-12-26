import AVFoundation
import Accelerate
import CoreAudio
import os

private typealias StereoOutput = (left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>)

/// Unified audio engine that plays PCM samples directly via AVAudioSourceNode.
/// Supports forward/reverse playback, variable rate, volume with normalize gain, and scratch.
/// Jumps, starts, stops, and volume moves fade instead of stepping the
/// waveform, and a loop runs from its end into its start inside the render.
///
/// Every Core Audio call (creating the output, starting, stopping, switching
/// devices, reading latency, tearing down) goes through `output` on
/// `lifecycleQueue`. The device lookups (`resolve`, `defaultOutputDeviceID`)
/// also run there, through `deviceDirectory`. Callers on the main thread only
/// hand over a request. `lifecycleLock` guards the request bookkeeping; it is
/// never held across Core Audio, and the render thread never takes it.
/// `stateLock` may be taken inside it, never the other way round.
final class PCMAudioEngine {
    private static let logger = Logger(subsystem: "VJDeck", category: "PCMAudio")
    private static let scratchVelocityLifetime: Double = 0.05
    /// How far past the last render's buffer `displayTime` may extrapolate:
    /// a display frame is asked for up to one frame ahead, down to 24 Hz
    /// when the display slows, plus callback jitter.
    private static let displayExtrapolationMargin: Double = 0.05
    /// How late past its buffer the next render callback may be before the
    /// output counts as stalled, for example during a device switch.
    private static let stalledCallbackLateness: Double = 0.005
    /// How long no display frame may be asked for before the waveform counts
    /// as hidden, so its tempo is set at once when it shows again. As the
    /// waveform view's own smoothing.
    private static let waveformReappearGap: Double = 0.5
    /// How long a normalized deck takes to its level when the track's peak is
    /// known only while it plays.
    private static let levelGlide: Double = 2
    /// Failed restarts are retried this many times.
    private static let restartRetryLimit = 3

    private let makeOutput: PCMAudioOutputFactory
    private let deviceDirectory: AudioDeviceDirectory
    private let restartRetryDelay: TimeInterval
    private let lifecycleQueue = DispatchQueue(label: "VJDeck.PCMAudio.lifecycle", qos: .userInitiated)
    /// Lifecycle queue only. Queued blocks hold self weakly and touch this
    /// only while they hold self, so deinit can take it over.
    private var output: PCMAudioOutput?
    /// Lifecycle queue only: the device `output` was last given, nil before it took one.
    private var outputDeviceID: AudioDeviceID?

    private let lifecycleLock = NSLock()
    /// Bumped by cleanup(). Switches queued and configuration changes posted
    /// for an earlier generation are dropped.
    private var outputGeneration: UInt64 = 0
    /// The newest output device request; an older one still queued is skipped.
    private var latestDeviceRequest: UInt64 = 0
    /// The newest request that reached the lifecycle queue. While it trails
    /// `latestDeviceRequest`, a queued switch will restart the output.
    private var handledDeviceRequest: UInt64 = 0
    /// The generation whose configuration check is queued and has not begun;
    /// changes posted meanwhile share that check.
    private var queuedConfigurationCheck: UInt64?

    // Signalsmith Stretch for master tempo (pitch-preserving rate change).
    // Replaces AVAudioUnitTimePitch which added ~90ms baseline chain latency.
    private var stretchCtx: SignalsmithStretchRef?
    private static let stretchBufferMax = 32768
    private let stretchInputBuffer: StereoOutput
    // Cached sizes (in samples) so the render callback needs no bridge call
    // to work out how much input a prime takes.
    private var stretchInputLatencySamples: Int = 0
    private var stretchOutputLatencySamples: Int = 0
    private var stretchSeekLengthSamples: Int = 0
    // Tracks whether last callback used the stretch path; when false→true we
    // prime Signalsmith so the first output sample plays the current
    // position (no pre-roll, no silence).
    private var wasStretchPath: Bool = false
    // Signalsmith is NOT thread-safe. When `seek`/`load` need to invalidate its
    // internal state they set this flag (under `stateLock`); the render callback
    // performs the actual `reset()` on its own thread. Prevents state corruption
    // that manifested as loud garbage output + decoder crashes.
    private var _pendingStretchReset: Bool = false
    // Fractional input frames owed to the next master-tempo callback. Protected
    // by stateLock alongside _position so a seek cannot keep an old remainder.
    private var _stretchInputRemainder: Double = 0

    // Audio data (swapped under lock)
    private var samples = DeckPCM(mono: [])
    private var sampleCount: Int = 0
    private let sampleRate: Double = 44100

    // Original peak for normalize toggle
    private(set) var originalPeak: Float = 1.0
    /// Before decks played in stereo, the main mixer spread every deck's mono
    /// over both channels at equal power, -3 dB each. A mono source keeps that
    /// level, and normalizing keeps its -3 dBFS peak, so decks stay as loud
    /// as they were.
    private static let monoSpreadLevel = Float(0.5).squareRoot()
    /// The level a normalized deck's peak plays at. Under stateLock.
    private var normalizedPeakLevel: Float = 1
    /// The gain an unnormalized deck plays at. Under stateLock.
    private var unnormalizedLevel: Float = 1
    /// Written on the lifecycle queue after each start and read by the
    /// playback clock, so it changes only under stateLock.
    private var outputLatency: Double = 0

    // Render state (audio thread access via lock)
    private let stateLock = os_unfair_lock_t.allocate(capacity: 1)
    private var _position: Double = 0
    private var _rate: Double = 1.0
    private var _volume: Float = 1.0
    private var _isNormalized = false
    /// The logarithm of the gain: normalizedPeakLevel / originalPeak when normalized, unnormalizedLevel when not.
    private var _logGain = LinearRamp(at: 0)
    private var _isPlaying: Bool = false
    private var _isLooping: Bool = false
    /// Samples at or after this index render as silence (a playback range's out point).
    private var _playableEndSample: Int = .max
    /// Where the deck's playback ends (its out point, else the media's end,
    /// which may lie past the samples); the waveform holds there.
    private var _displayEndSample: Int = .max
    private var _masterTempo: Bool = false
    private var _playbackRate: Double = 1.0
    private var _isScrubbing: Bool = false
    private var _scratchVelocity: Double = 0  // source samples per output sample (smoothed)
    private var _scratchPrevPos: Double = 0
    private var _scratchPrevTime: Double = 0
    // Wall-clock + sample position captured on play() — used by `currentTime`
    // to freeze the display at play-start during HW buffer priming. Prevents
    // the visible backward drift that would otherwise occur when the getter
    // switches from raw (paused) to `raw - latency` (playing) while no audio
    // is audible yet. The wall-clock stamp is re-anchored to the first render
    // callback after play/seek/endScratch so the freeze window covers exactly
    // from first-render to first-audible (eliminates the brief post-freeze
    // dip caused by render-callback startup delay).
    private var _playStartWallTime: CFTimeInterval = 0
    private var _playStartPos: Double = 0
    private var _needsPlayStartAnchor: Bool = false
    /// The video clock playback joined (`join`), shown until the first audio
    /// is heard; nil once anything else moves the position.
    private var _join: JoinedClock?
    /// When the first audio since `join` is heard; infinite until it is rendered.
    private var _joinHeardAt: CFTimeInterval = .infinity
    /// The output has started at least once. Under stateLock.
    private var _outputStarted = false
    /// The newest device request whose switch has not finished; 0 when none.
    /// The render callback plays silence while it is set.
    private var _pendingDeviceRequest: UInt64 = 0
    // Prevent an in-flight render callback from overwriting a seek/pause/stop
    // position with the stale local position it captured before the jump.
    private var _positionGeneration: UInt64 = 0
    // When true, `currentTime` applies output latency compensation
    // (scaled by the heard tempo for forward; reverse skips via its own
    // branch). Set by play()/seek-while-playing/endScratch-while-playing.
    // Cleared by stop()/seek-while-paused/endScratch-while-paused/load() and
    // by pause() after rewinding `_position` to the last-displayed (audible)
    // source position. The pause rewind keeps paused display on the same raw
    // axis the freeze uses, so the next play press has no `rate × latency`
    // forward jump. Also cleared by setRate when exiting reverse.
    private var _latencyDisplay: Bool = false
    /// Bumped when the samples are replaced, so no fade reads samples that are gone.
    private var _samplesGeneration: UInt64 = 0
    /// While `_isLooping`, forward playback wraps from the end to the start
    /// of this region in the render; a nil end is the end of the playable samples.
    private var _loopStartSample: Double = 0
    private var _loopEndSample: Double?
    /// When each wrap the render made, and `takeLoopWrap()` has not reported,
    /// reaches the output, oldest first from `_wrapTimesHead`. A loop shorter
    /// than the latency has several on the way at once; past the capacity
    /// the oldest is dropped.
    private static let wrapTimesCapacity = 32
    private let _wrapAudibleTimes: UnsafeMutablePointer<CFTimeInterval>
    private var _wrapTimesHead = 0
    private var _wrapTimesCount = 0
    /// When the newest wrap reaches the output; 0 when nothing wrapped since
    /// the last seek, stop, scratch, or pause. Until then the clock follows
    /// the audio still playing the loop's end.
    private var _loopWrapAudibleAt: CFTimeInterval = 0
    /// The loop the newest wrap used, in samples.
    private var _wrapLoopStart: Double = 0
    private var _wrapLoopLength: Double = 0
    /// The rate master tempo was primed at, while it plays; nil otherwise.
    /// Signalsmith's input runs ahead of its output by its input latency
    /// plus the rate times its output latency, so after a rate change the
    /// output trails `_position` by the change times the output latency.
    private var _stretchPrimeRate: Double?
    // The render that last moved `_position`: when it started, the position
    // it started from, how fast it moved the position (source samples per
    // second), how long its buffer lasts, and the loop it wrapped at.
    // `displayTime(at:)` extrapolates from it between callbacks. The start
    // position, not the end, pairs with the start time: that sample is heard
    // one output latency later, the same model the post-play freeze uses, so
    // the hand-off from the freeze is smooth.
    private var _renderAnchorTime: CFTimeInterval = 0
    private var _renderAnchorPosition: Double = 0
    private var _renderAnchorSlope: Double = 0
    private var _renderAnchorDuration: Double = 0
    private var _renderAnchorGeneration: UInt64 = 0
    private var _renderAnchorLoopStart: Double = 0
    private var _renderAnchorLoopEnd: Double = .infinity
    /// The display frame time `displayTime(at:)` was last asked for: the
    /// frame drawn for the coming vsync, which a pause or a scratch keeps.
    private var _lastDisplayTarget: CFTimeInterval = 0
    /// The lead `displayState` last drew that frame with: it shows the
    /// position this long after its target, which a pause or a scratch keeps.
    private var _lastDisplayLead: Double = 0
    /// The last pause kept a position in a later loop pass than the display
    /// link's last frame (see `heldPositionLocked`). Cleared by play, seek and
    /// stop.
    private var _pausedInALaterLoopPass = false
    // The tempo heard out of the device. A rate change reaches the ears only
    // once the audio rendered before it has played out, so on average the
    // audio waiting in the output moves from the old rate to the new one over
    // the output latency (plus master tempo's own). Averaged that way it is
    // exactly how far that audio runs, which the latency compensation takes
    // off, so a rate change bends the clock instead of making it jump.
    // Timed on the output clock, the seconds of audio rendered so far: the
    // audio waiting in the output is measured in it, and it keeps pace with
    // the wall clock while the device plays.
    private var _heardTempo = LinearRamp(at: 1)
    // The tempo the deck's waveform is drawn at: the deck's sustained rate,
    // which nudges leave alone, moved over the same window as the heard
    // tempo, so the waveform has stretched by the time the new rate is heard.
    private var _waveformTempo = LinearRamp(at: 1)
    private var _waveformTempoTarget: Double = 1
    /// Seconds of output rendered so far, and where the anchored render began on it.
    private var _outputClock: Double = 0
    private var _renderAnchorClock: Double = 0

    // Render thread only.
    private var lastVoice: Voice?
    private var lastGain: Float = 1
    private var voiceSamplesGeneration: UInt64 = 0
    /// The samples there were for the last callback.
    private var voiceSampleCount = 0
    private var outputFader = Crossfader()
    /// Crossfades the master-tempo input across a loop seam.
    private var stretchInputFader = Crossfader()
    /// The next source sample Signalsmith takes; it runs `stretchLead`
    /// (`inputLatency + stretchPrimeRate * outputLatency`) ahead of the output.
    private var stretchCursor = 0
    private var stretchPrimeRate = 1.0
    /// How far `stretchCursor` runs ahead of the output, set at each prime.
    private var stretchLead = 0
    /// Raised-cosine fade-in; the fade-out is `1 - curve`, so the gains always sum to one.
    private let crossfadeCurve: UnsafeMutablePointer<Float>

    /// Tests pass `makeOutput` and `deviceDirectory` to stand in for Core
    /// Audio, and a shorter `restartRetryDelay`.
    init(
        makeOutput: @escaping PCMAudioOutputFactory = { AVAudioEngineOutput($0) },
        deviceDirectory: AudioDeviceDirectory = .system,
        restartRetryDelay: TimeInterval = 0.3
    ) {
        self.makeOutput = makeOutput
        self.deviceDirectory = deviceDirectory
        self.restartRetryDelay = restartRetryDelay
        let input = UnsafeMutablePointer<Float>.allocate(capacity: 2 * Self.stretchBufferMax)
        input.initialize(repeating: 0, count: 2 * Self.stretchBufferMax)
        stretchInputBuffer = (input, input + Self.stretchBufferMax)
        stateLock.initialize(to: os_unfair_lock())
        let length = Self.crossfadeFrames
        crossfadeCurve = .allocate(capacity: length)
        for i in 0..<length {
            crossfadeCurve[i] = Float(0.5 - 0.5 * cos(Double.pi * (Double(i) + 0.5) / Double(length)))
        }
        _wrapAudibleTimes = .allocate(capacity: Self.wrapTimesCapacity)
    }

    deinit {
        // No queued block holds self now, so the output is ours to hand over.
        // Its teardown still runs on the lifecycle queue: deinit can run on
        // any thread, including the main thread, the render thread when a
        // callback held the last reference, the lifecycle queue, and the
        // background thread that runs the player's cleanup.
        if let output {
            lifecycleQueue.async { output.tearDown() }
        }
        // Only the render callback uses Signalsmith concurrently, and it can
        // no longer reach self.
        if let ctx = stretchCtx {
            SignalsmithStretchDestroy(ctx)
        }
        stretchInputBuffer.left.deallocate()
        stateLock.deinitialize(count: 1)
        stateLock.deallocate()
        crossfadeCurve.deallocate()
        _wrapAudibleTimes.deallocate()
    }

    // MARK: - Load

    /// Creates and starts the output on the first load, resolving
    /// `outputDevice` through Core Audio. This waits on the lifecycle queue,
    /// so later switches and restarts queue behind it and the output latency
    /// is known on return: call it off the main thread.
    func load(samples: DeckPCM, originalPeak: Float, normalizeAudio: Bool, outputDevice: AudioDeviceSelection) {
        setSamples(samples, originalPeak: originalPeak, normalizeAudio: normalizeAudio)
        start(on: outputDevice)
    }

    /// The part of `load` that waits for Core Audio. The samples may come
    /// later (`setSamples`); until then it renders silence.
    func start(on outputDevice: AudioDeviceSelection) {
        lifecycleQueue.sync {
            if output == nil { setUpOutput(outputDevice: outputDevice) }
        }
    }

    func setSamples(_ samples: DeckPCM, originalPeak: Float, normalizeAudio: Bool) {
        replaceSamples(samples, originalPeak: originalPeak, normalizeAudio: normalizeAudio, keepsMonoMixLevel: true)
    }

    /// `samples` begin with those it has, and go on: more of the same track is
    /// decoded. Playback past the ones it had was silent, and fades in.
    func extendSamples(_ samples: DeckPCM) {
        os_unfair_lock_lock(stateLock)
        let oldSamples = self.samples
        // Cleaned up meanwhile: they are not wanted.
        if sampleCount > 0 {
            self.samples = samples
            sampleCount = samples.count
        }
        os_unfair_lock_unlock(stateLock)
        // A render running now may hold the old ones. It must not be the last
        // to: it would free them.
        if !samples.sharesBuffer(with: oldSamples) {
            lifecycleQueue.asyncAfter(deadline: .now() + 1) { _ = oldSamples }
        }
    }

    /// The peak of the whole track, once it is decoded. A normalized deck that
    /// is heard moves to its level slowly.
    func setOriginalPeak(_ peak: Float) {
        os_unfair_lock_lock(stateLock)
        originalPeak = peak
        if _isPlaying && !_needsPlayStartAnchor {
            _logGain.move(to: logGainLocked(), at: _outputClock, over: Self.levelGlide)
        } else {
            _logGain.reset(to: logGainLocked())
        }
        os_unfair_lock_unlock(stateLock)
    }

    private func replaceSamples(_ samples: DeckPCM, originalPeak: Float, normalizeAudio: Bool,
                                keepsMonoMixLevel: Bool) {
        var oldSamples: DeckPCM?

        os_unfair_lock_lock(stateLock)
        oldSamples = self.samples
        self.samples = samples
        self.sampleCount = samples.count
        self.originalPeak = originalPeak
        _position = 0
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        normalizedPeakLevel = keepsMonoMixLevel ? Self.monoSpreadLevel : 1
        unnormalizedLevel = keepsMonoMixLevel && samples.isMono ? Self.monoSpreadLevel : 1
        _isNormalized = normalizeAudio
        _logGain.reset(to: logGainLocked())
        _pendingStretchReset = true
        _latencyDisplay = false
        _samplesGeneration &+= 1
        resetLoopWrapsLocked()
        leaveJoinedClockLocked()
        os_unfair_lock_unlock(stateLock)

        _ = oldSamples  // deallocate outside lock
    }

    // MARK: - Output Setup (lifecycle queue)

    private func setUpOutput(outputDevice: AudioDeviceSelection) {
        // Create Signalsmith Stretch for master tempo processing.
        // `cheaper=true` → ~10-15ms internal latency; only engaged when master tempo ON.
        if stretchCtx == nil {
            stretchCtx = SignalsmithStretchCreate(2, sampleRate, true)
        }
        if let ctx = stretchCtx {
            stretchInputLatencySamples = Int(SignalsmithStretchInputLatency(ctx))
            stretchOutputLatencySamples = Int(SignalsmithStretchOutputLatency(ctx))
            stretchSeekLengthSamples = Int(SignalsmithStretchSeekLength(ctx))
            warmUpStretch(ctx)
        }

        let generation = lifecycleLock.withLock { outputGeneration }
        let output = makeOutput(PCMAudioOutputRequest(
            format: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!,
            render: { [weak self] isSilence, _, frameCount, outputData in
                guard let self else {
                    let abl = UnsafeMutableAudioBufferListPointer(outputData)
                    for buf in abl { memset(buf.mData, 0, Int(buf.mDataByteSize)) }
                    isSilence.pointee = true
                    return noErr
                }
                return self.render(isSilence: isSilence, frameCount: frameCount, outputData: outputData)
            },
            configurationChanged: { [weak self] in
                self?.outputConfigurationChanged(generation: generation)
            }
        ))
        self.output = output
        outputDeviceID = nil

        // The deck's device is set before the start, the system default's
        // too, so PlayerViewModel's check after the load finds it there and
        // does not start the output a second time.
        // A saved device that is not connected starts on the system default
        // and stays saved; PlayerViewModel switches back when it reconnects.
        let savedDeviceID: AudioDeviceID?
        switch deviceDirectory.resolve(outputDevice) {
        case .systemDefault:
            savedDeviceID = nil
        case .device(let deviceID):
            savedDeviceID = deviceID
        case .notConnected:
            savedDeviceID = nil
            Self.logger.notice("Saved output device is not connected; starting on the system default")
        }
        if let deviceID = savedDeviceID {
            let status = setDevice(deviceID, on: output)
            if status != noErr {
                Self.logger.error("Failed to apply saved output device \(deviceID, privacy: .public): \(status, privacy: .public). Falling back to system default.")
                if let defaultID = deviceDirectory.query.defaultOutputDeviceID() {
                    let fallbackStatus = setDevice(defaultID, on: output)
                    if fallbackStatus != noErr {
                        Self.logger.error("Failed to apply system default output device \(defaultID, privacy: .public): \(fallbackStatus, privacy: .public)")
                    }
                }
            }
        } else if let defaultID = deviceDirectory.query.defaultOutputDeviceID() {
            let status = setDevice(defaultID, on: output)
            if status != noErr {
                Self.logger.error("Failed to apply system default output device \(defaultID, privacy: .public): \(status, privacy: .public)")
            }
        }

        do {
            try output.start()
            updateOutputLatency(output, reason: "Engine started")
        } catch {
            if let deviceID = savedDeviceID {
                Self.logger.error("Engine start failed for saved output device \(deviceID, privacy: .public): \(String(describing: error), privacy: .public). Falling back to system default.")
                if let defaultID = deviceDirectory.query.defaultOutputDeviceID() {
                    let status = setDevice(defaultID, on: output)
                    if status == noErr {
                        do {
                            try output.start()
                            updateOutputLatency(output, reason: "Engine started with system default output")
                        } catch {
                            Self.logger.error("Engine start failed after system default fallback: \(String(describing: error), privacy: .public)")
                        }
                    } else {
                        Self.logger.error("Failed to apply system default output device \(defaultID, privacy: .public): \(status, privacy: .public)")
                    }
                }
            } else {
                Self.logger.error("Engine start failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Lifecycle queue only.
    private func setDevice(_ deviceID: AudioDeviceID, on output: PCMAudioOutput) -> OSStatus {
        let status = output.setDevice(deviceID)
        if status == noErr { outputDeviceID = deviceID }
        return status
    }

    // MARK: - Output Device

    /// Switches the output to `deviceID`; nil means the system default.
    /// Takes an ID PlayerViewModel already resolved from the saved UID, and
    /// falls back to the system default if the device is gone. Returns at
    /// once: the switch runs on the lifecycle queue, and a newer request
    /// replaces one that has not begun yet. Once this returns, the deck
    /// renders silence until the newest switch has started the output on
    /// its device (or failed to), so nothing plays on the old device.
    ///
    /// With `onlyIfNeeded`, an output already running on that device is left
    /// alone. Without it the output restarts even there, which brings back one
    /// that stopped playing.
    func setOutputDevice(_ deviceID: AudioDeviceID?, onlyIfNeeded: Bool = false) {
        let (generation, request) = lifecycleLock.withLock { () -> (UInt64, UInt64) in
            latestDeviceRequest &+= 1
            // Under lifecycleLock, so the pending request always follows the
            // request order. The render thread takes only stateLock.
            os_unfair_lock_lock(stateLock)
            _pendingDeviceRequest = latestDeviceRequest
            os_unfair_lock_unlock(stateLock)
            return (outputGeneration, latestDeviceRequest)
        }
        lifecycleQueue.async { [weak self] in
            self?.switchOutputDevice(to: deviceID, onlyIfNeeded: onlyIfNeeded, request: request, generation: generation)
        }
    }

    /// Calls `work`, on another thread, once the output changes asked for so far are done.
    func afterOutputRequests(_ work: @escaping @Sendable () -> Void) {
        lifecycleQueue.async(execute: work)
    }

    /// Lifecycle queue only. Ends by starting the output unless
    /// `onlyIfNeeded` finds it running there: it is meant to run for as long
    /// as it exists, so a switch also recovers an output that stopped and
    /// could not restart. Every request ends its own
    /// silence on the way out; a newer one keeps the deck silent until it
    /// finishes.
    private func switchOutputDevice(to deviceID: AudioDeviceID?, onlyIfNeeded: Bool, request: UInt64, generation: UInt64) {
        defer { endDeviceRequest(request) }
        guard beginDeviceRequest(request, generation: generation) else {
            Self.logger.debug("Skipped output device request \(request, privacy: .public); a newer request or a teardown replaced it")
            return
        }
        guard let output else { return }

        let targetID = deviceID ?? deviceDirectory.query.defaultOutputDeviceID()
        if onlyIfNeeded, let targetID, targetID == outputDeviceID, output.isRunning { return }

        if output.isRunning { output.stop() }

        if let targetID {
            let status = setDevice(targetID, on: output)
            if status != noErr {
                Self.logger.error("Failed to set output device: \(status, privacy: .public)")
                if deviceID != nil, let defaultID = deviceDirectory.query.defaultOutputDeviceID() {
                    let fallbackStatus = setDevice(defaultID, on: output)
                    if fallbackStatus == noErr {
                        Self.logger.notice("Fell back to system default output device")
                    } else {
                        Self.logger.error("Failed to set system default output device: \(fallbackStatus, privacy: .public)")
                    }
                }
            }
        } else {
            Self.logger.error("Failed to resolve system default output device")
        }

        // A newer request starts the output itself, and a teardown stops it.
        guard isDeviceRequestCurrent(request, generation: generation) else {
            Self.logger.debug("Output device request \(request, privacy: .public) was replaced while switching; leaving the start to the newer request")
            return
        }
        restart(output, generation: generation, reason: "Engine restarted on the selected output device")
    }

    /// Records `request` as handled when it is the newest; false when a newer
    /// request replaced it or a teardown dropped it.
    private func beginDeviceRequest(_ request: UInt64, generation: UInt64) -> Bool {
        lifecycleLock.withLock {
            guard request == latestDeviceRequest else { return false }
            handledDeviceRequest = request
            return generation == outputGeneration
        }
    }

    private func isDeviceRequestCurrent(_ request: UInt64, generation: UInt64) -> Bool {
        lifecycleLock.withLock {
            request == latestDeviceRequest && generation == outputGeneration
        }
    }

    /// Lets the render callback play again, unless a newer request is pending.
    private func endDeviceRequest(_ request: UInt64) {
        os_unfair_lock_lock(stateLock)
        if _pendingDeviceRequest == request {
            _pendingDeviceRequest = 0
        }
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Configuration Changes

    /// Any thread. A burst of changes shares one check on the lifecycle queue.
    private func outputConfigurationChanged(generation: UInt64) {
        let shouldQueue = lifecycleLock.withLock { () -> Bool in
            guard generation == outputGeneration, queuedConfigurationCheck != generation else { return false }
            queuedConfigurationCheck = generation
            return true
        }
        guard shouldQueue else { return }
        lifecycleQueue.async { [weak self] in
            self?.restartAfterConfigurationChange(generation: generation)
        }
    }

    /// Lifecycle queue only. AVAudioEngine stops itself when the hardware
    /// format changes; an output that still runs was already restarted (for
    /// example by a device switch) and is left alone.
    private func restartAfterConfigurationChange(generation: UInt64) {
        let isCurrent = lifecycleLock.withLock { () -> Bool in
            if queuedConfigurationCheck == generation {
                queuedConfigurationCheck = nil
            }
            // A queued device switch restarts the output anyway.
            return generation == outputGeneration && handledDeviceRequest == latestDeviceRequest
        }
        guard isCurrent, let output, !output.isRunning else { return }
        restart(output, generation: generation, reason: "Engine restarted after configuration change")
    }

    // MARK: - Lifecycle Helpers (lifecycle queue)

    /// Starts `output`. A device that is still settling (a Bluetooth headset
    /// switching profile) can refuse a start, so a failure is retried up to
    /// `restartRetryLimit` times, `restartRetryDelay` apart.
    private func restart(_ output: PCMAudioOutput, generation: UInt64, reason: String, attempt: Int = 0) {
        let began = DispatchTime.now().uptimeNanoseconds
        do {
            try output.start()
        } catch {
            guard attempt < Self.restartRetryLimit else {
                Self.logger.error("Engine restart failed: \(String(describing: error), privacy: .public). Giving up after \(attempt, privacy: .public) retries")
                return
            }
            Self.logger.error("Engine restart failed: \(String(describing: error), privacy: .public). Retrying in \(self.restartRetryDelay * 1000, format: .fixed(precision: 0), privacy: .public) ms")
            scheduleRestartRetry(output, generation: generation, reason: reason, attempt: attempt + 1)
            return
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- began) / 1_000_000
        let retries = attempt > 0 ? " after \(attempt) retries" : ""
        updateOutputLatency(output, reason: "\(reason) in \(String(format: "%.1f", elapsed)) ms\(retries)")
    }

    /// Runs the retry only while nothing replaced it: the output is still
    /// current and stopped, and no queued device switch will start it.
    private func scheduleRestartRetry(_ output: PCMAudioOutput, generation: UInt64, reason: String, attempt: Int) {
        lifecycleQueue.asyncAfter(deadline: .now() + restartRetryDelay) { [weak self, weak output] in
            guard let self, let output else { return }
            let isCurrent = self.lifecycleLock.withLock {
                generation == self.outputGeneration && self.handledDeviceRequest == self.latestDeviceRequest
            }
            guard isCurrent, self.output === output, !output.isRunning else {
                Self.logger.debug("Skipped engine restart retry \(attempt, privacy: .public); the output was replaced, restarted, or a device switch is queued")
                return
            }
            Self.logger.notice("Retrying engine restart (attempt \(attempt, privacy: .public) of \(Self.restartRetryLimit, privacy: .public))")
            self.restart(output, generation: generation, reason: reason, attempt: attempt)
        }
    }

    /// Measures the output latency, then publishes it in one step so the
    /// playback clock never sees a partial update. The query runs without
    /// stateLock, which the render thread takes.
    private func updateOutputLatency(_ output: PCMAudioOutput, reason: String) {
        let audioHW = output.deviceLatency()
        os_unfair_lock_lock(stateLock)
        outputLatency = audioHW
        _outputStarted = true
        os_unfair_lock_unlock(stateLock)
        Self.logger.notice("\(reason, privacy: .public). Audio HW latency: \(audioHW * 1000, format: .fixed(precision: 1), privacy: .public)ms (master tempo reads \(Double(self.stretchInputLatencySamples + self.stretchOutputLatencySamples) / self.sampleRate * 1000, format: .fixed(precision: 1), privacy: .public)ms ahead), running: \(output.isRunning, privacy: .public)")
    }

    private func tearDownOutput() {
        guard let output else { return }
        self.output = nil
        outputDeviceID = nil
        output.tearDown()
    }

    /// Force Signalsmith to allocate its internal `std::vector` buffers once
    /// here (on engine setup) so the first real render callback doesn't pay
    /// the allocation cost — which was contributing to HALC IO overruns.
    private func warmUpStretch(_ ctx: SignalsmithStretchRef) {
        let n = 1024
        var dummyOut = [Float](repeating: 0, count: 2 * n)
        let input = stretchInputBuffer
        dummyOut.withUnsafeMutableBufferPointer { out in
            SignalsmithStretchProcessStereo(ctx, input.left, input.right, Int32(n),
                                            out.baseAddress, out.baseAddress! + n, Int32(n))
        }
        // Size the history buffers before the first render.
        SignalsmithStretchPrimeStereo(ctx, input.left, input.right, Int32(stretchSeekLengthSamples),
                                      Int32(stretchOutputLatencySamples))
        SignalsmithStretchReset(ctx)
    }


    // MARK: - Render (audio thread)

    /// Jumps, stops, and loop seams crossfade over this many frames
    /// (about 5.8 ms), so no step in the waveform reaches the output.
    fileprivate static let crossfadeFrames = 256
    /// A start from silence fades in over this many (about 1.5 ms): enough to
    /// hide the step, short enough to keep the attack of a beat it starts on.
    /// Divides `crossfadeFrames`.
    fileprivate static let startFadeFrames = 64
    /// The varispeed path computes its read positions in chunks this long.
    private static let rampChunkFrames = 1024

    private enum VoicePath { case scratch, stretch, plain }

    /// What the last callback played, so the next one can fade it out when
    /// the position jumps, the path changes, or playback stops.
    private struct Voice {
        /// The source position it would play next, in samples.
        var position: Double
        /// Source samples per output frame.
        var slope: Double
        var path: VoicePath
        var generation: UInt64
    }

    /// A value moving linearly from one to another over a stretch of the
    /// output clock.
    private struct LinearRamp {
        private(set) var to: Double
        private var from: Double
        private var start: Double = 0
        private var duration: Double = 0

        init(at value: Double) {
            to = value
            from = value
        }

        func value(at clock: Double) -> Double {
            guard duration > 0, clock < start + duration else { return to }
            return from + (to - from) * max(0, clock - start) / duration
        }

        /// Heads for `target` from wherever it is at `clock`; already heading there, it carries on.
        mutating func move(to target: Double, at clock: Double, over window: Double) {
            guard target != to else { return }
            from = value(at: clock)
            to = target
            start = clock
            duration = window
        }

        mutating func reset(to value: Double) {
            from = value
            to = value
            duration = 0
        }
    }

    /// A video clock running without the audio: `position` (samples) at
    /// `time`, moving at `rate`, and never earlier than at `notBefore`.
    private struct JoinedClock {
        var position: Double
        var time: CFTimeInterval
        var rate: Double
        var notBefore: CFTimeInterval

        func position(at now: CFTimeInterval, sampleRate: Double) -> Double {
            position + (max(now, notBefore) - time) * rate * sampleRate
        }
    }

    /// The loop the render wraps at, in samples.
    private struct LoopRegion {
        var start: Double
        var end: Double
        var length: Double { end - start }
    }

    /// The loop forward playback wraps at, or nil. stateLock held.
    private func loopRegionLocked(playableCount: Int) -> LoopRegion? {
        guard _isLooping else { return nil }
        let start = max(0, _loopStartSample)
        let end = _loopEndSample ?? Double(playableCount)
        return end - start >= 1 ? LoopRegion(start: start, end: end) : nil
    }

    /// The first render since `join`: it begins where the video clock will be
    /// when it is heard, in the loop, so the picture neither jumps nor waits.
    /// The wraps the clock makes until then are reported at their times, as
    /// the player's decoder follows them (`takeLoopWrap`). stateLock held.
    private func startJoinedPlaybackLocked(heardAt: CFTimeInterval) {
        guard let join = _join else { return }
        let position = join.position(at: heardAt, sampleRate: sampleRate)
        _joinHeardAt = heardAt
        _position = position
        if let loop = loopRegionLocked(playableCount: min(sampleCount, _playableEndSample)), position >= loop.end, join.rate > 0 {
            _position = Self.wrapped(position, into: loop)
            let secondsPerSample = 1 / (join.rate * sampleRate)
            let firstWrap = join.time + (loop.end - join.position) * secondsPerSample
            let laterWraps = ((position - loop.end) / loop.length).rounded(.down)
            for wrap in stride(from: max(0, laterWraps - Double(Self.wrapTimesCapacity - 1)), through: laterWraps, by: 1) {
                addWrapLocked(audibleAt: firstWrap + wrap * loop.length * secondsPerSample)
            }
            _loopWrapAudibleAt = firstWrap + laterWraps * loop.length * secondsPerSample
            _wrapLoopStart = loop.start
            _wrapLoopLength = loop.length
        }
        // 1x plays whole samples.
        _position = _position.rounded()
        _playStartPos = _position
    }

    /// stateLock held.
    private func addWrapLocked(audibleAt time: CFTimeInterval) {
        if _wrapTimesCount == Self.wrapTimesCapacity {
            _wrapTimesHead = (_wrapTimesHead + 1) % Self.wrapTimesCapacity
            _wrapTimesCount -= 1
        }
        _wrapAudibleTimes[(_wrapTimesHead + _wrapTimesCount) % Self.wrapTimesCapacity] = time
        _wrapTimesCount += 1
    }

    private func render(isSilence: UnsafeMutablePointer<ObjCBool>, frameCount: AVAudioFrameCount, outputData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let frames = Int(frameCount)
        let abl = UnsafeMutableAudioBufferListPointer(outputData)
        guard frames > 0 else { return noErr }
        guard abl.count == 2, let left = abl[0].mData, let right = abl[1].mData else {
            return kAudio_ParamError
        }
        let out: StereoOutput = (left.assumingMemoryBound(to: Float.self), right.assumingMemoryBound(to: Float.self))
        let renderTime = CACurrentMediaTime()

        // Read state under lock
        os_unfair_lock_lock(stateLock)
        // A device switch is pending: play nothing on the old device, and
        // leave the position and the play-start anchor to the first render
        // on the new one.
        if _pendingDeviceRequest != 0 {
            // Nothing rendered before the switch waits in the new device's output.
            resetHeardTempoLocked()
            os_unfair_lock_unlock(stateLock)
            // The new device starts from silence; nothing fades over from the old one.
            lastVoice = nil
            outputFader.reset()
            isSilence.pointee = true
            memset(left, 0, frames * MemoryLayout<Float>.size)
            memset(right, 0, frames * MemoryLayout<Float>.size)
            return noErr
        }
        // Re-anchor the freeze timer to the first render after play/seek/endScratch.
        // Setting this in play() alone would start the timer before the render
        // callback actually runs — the gap causes the freeze to expire early and
        // display briefly shows `pos/SR - latency` while `_position` hasn't
        // advanced yet, producing a visible micro-dip.
        let startsPlayback = _needsPlayStartAnchor && _isPlaying
        let joins = startsPlayback && _join != nil
        if startsPlayback {
            _playStartWallTime = renderTime
            _needsPlayStartAnchor = false
            startJoinedPlaybackLocked(heardAt: renderTime + outputLatency)
        }
        let localSamples = samples   // O(1) ref bump
        let fullCount = sampleCount
        // Audio past the out point is never heard, including the output
        // latency before the decode loop resets playback to the in point.
        let localCount = min(sampleCount, _playableEndSample)
        var pos = _position
        let positionGeneration = _positionGeneration
        let samplesGeneration = _samplesGeneration
        let rate = _rate
        let gain = _volume * Float(exp(_logGain.value(at: _outputClock)))
        let playing = _isPlaying
        let scrubbing = _isScrubbing
        let scratchVelocity = _scratchVelocity
        let scratchPrevTime = _scratchPrevTime
        let masterTempo = _masterTempo
        let playbackRate = _playbackRate
        let pendingStretchReset = _pendingStretchReset
        var stretchInputRemainder = _stretchInputRemainder
        if pendingStretchReset { _pendingStretchReset = false }
        let loop = loopRegionLocked(playableCount: localCount)
        // When rendered audio is heard; master tempo adds nothing, as its
        // output starts at the position it is primed at.
        let audibleDelay = outputLatency
        os_unfair_lock_unlock(stateLock)

        if samplesGeneration != voiceSamplesGeneration {
            // The samples an earlier voice read are gone. The new ones fade
            // in from silence, so their level applies at once.
            voiceSamplesGeneration = samplesGeneration
            lastVoice = nil
            outputFader.reset()
            lastGain = gain
        }

        // It played silence past the samples there were, and more came: any
        // there now fade in, and there is no sound to fade out.
        if fullCount > voiceSampleCount, let last = lastVoice, Int(last.position) >= voiceSampleCount {
            lastVoice = nil
            wasStretchPath = false
        }
        // Signalsmith's input runs ahead of the position: it took silence there.
        let stretchReadPastTheSamples = wasStretchPath && fullCount > voiceSampleCount
            && Int(pos) + stretchLead > voiceSampleCount
        voiceSampleCount = fullCount

        // Pick what plays in this callback.
        var path: VoicePath?
        var slope = 0.0
        if (playing || scrubbing) && localCount > 0 {
            if scrubbing {
                // Invalidate stretch prime so exit-of-scrub re-primes from new position.
                wasStretchPath = false
                let timeSinceUpdate = renderTime - scratchPrevTime
                let velocity = timeSinceUpdate > Self.scratchVelocityLifetime ? 0.0 : scratchVelocity
                if abs(velocity) >= 0.005 {
                    path = .scratch
                    slope = velocity
                }
            } else if masterTempo && playbackRate > 0 && stretchCtx != nil {
                // Master tempo is always routed through Signalsmith (no path
                // switching at the rate=1.0 boundary).
                path = .stretch
                slope = playbackRate
            } else {
                path = .plain
                // Within 0.1% of 1x plays at exactly 1x, without resampling.
                slope = abs(rate - 1.0) < 0.001 ? 1 : rate
            }
        }

        // Master tempo wraps whole input samples.
        let stretchLoop = loop.map {
            LoopRegion(start: $0.start.rounded(), end: max($0.start.rounded() + 1, $0.end.rounded()))
        }

        // A voice that jumps, switches path, or stops fades out from where it
        // was while the new one fades in; one that starts fades in from silence.
        // A loop changed while master tempo plays, such as one turned off
        // just after Signalsmith's input wrapped, can leave that input apart
        // from the output it leads; prime again from the output's position.
        let stretchOutOfStep = path == .stretch && wasStretchPath && !pendingStretchReset
            && (stretchReadPastTheSamples || stretchCursor != stretchCursorTarget(for: pos, loop: stretchLoop))
        if let last = lastVoice {
            // Priming Signalsmith again restarts its output, even at the same position.
            let reprimes = path == .stretch && last.path == .stretch && (pendingStretchReset || stretchOutOfStep)
            // 1x plays whole samples and forward varispeed plays between
            // them, so switching between the two off a whole sample would
            // jump by part of one. Turning around already changes direction
            // at once, as it always has.
            let leavesTheSampleGrid = path == .plain && last.path == .plain && min(slope, last.slope) > 0
                && (slope == 1) != (last.slope == 1) && pos != pos.rounded(.down)
            if path != last.path || last.generation != positionGeneration || reprimes || leavesTheSampleGrid {
                if last.path == .stretch {
                    // Raw samples would not line up with Signalsmith's output:
                    // let Signalsmith play the old voice on as it fades.
                    localSamples.withPlanes { src in
                        outputFader.fadeOutRendered(curve: crossfadeCurve) { tail, length in
                            renderStretchTail(into: tail, frames: length, rate: last.slope, samples: src,
                                              available: localCount, fullCount: fullCount, loop: stretchLoop)
                        }
                    }
                    if path == .plain && last.generation == positionGeneration {
                        // Plain playback carries on from what master tempo was
                        // playing, trailing by the rate change since the prime,
                        // but not from before the loop's start or the file's.
                        let trail = (last.slope - stretchPrimeRate) * Double(stretchOutputLatencySamples)
                        let floor = loop.map { pos >= $0.start ? $0.start : 0 } ?? 0
                        pos = max(floor, pos - trail)
                    }
                } else {
                    outputFader.fadeOutVoice(at: last.position, slope: last.slope, readCount: localCount, curve: crossfadeCurve)
                }
            }
        } else if path != nil {
            // The volume set along with a join applies at once: ramping to it
            // would let a muted deck be heard.
            if joins { lastGain = gain }
            outputFader.fadeIn()
        }

        guard let path else {
            lastVoice = nil
            memset(left, 0, frames * MemoryLayout<Float>.size)
            memset(right, 0, frames * MemoryLayout<Float>.size)
            if outputFader.isIdle {
                isSilence.pointee = true
                lastGain = gain
            } else {
                localSamples.withPlanes { src in
                    outputFader.apply(to: out, range: 0..<frames, samples: src, curve: crossfadeCurve)
                }
                applyGain(to: out, frames: frames, gain: gain)
            }
            return noErr
        }

        var wraps = 0
        var firstWrapSeconds = 0.0
        var lastWrapSeconds = 0.0
        // Where `displayTime` carries on from; a jump to the loop's start
        // made before anything played moves it there.
        var renderStartPosition = pos
        localSamples.withPlanes { src in
            switch path {
            case .scratch:
                // Velocity-based cubic Hermite (Catmull-Rom) interpolation.
                stretchInputRemainder = 0
                let lastIdx = localCount - 1
                for i in 0..<frames {
                    if pos >= Double(localCount) {
                        // A video-only tail has no samples to scratch. Preserve
                        // its position and output silence until audio is reached.
                        out.left[i] = 0
                        out.right[i] = 0
                    } else {
                        let idx = Int(pos)
                        let fraction = Float(pos - Double(idx))
                        out.left[i] = Self.hermite(src.left, idx, fraction, lastIdx: lastIdx)
                        out.right[i] = Self.hermite(src.right, idx, fraction, lastIdx: lastIdx)
                    }
                    pos = max(0, pos + slope)
                }
                outputFader.apply(to: out, range: 0..<frames, samples: src, curve: crossfadeCurve)

            case .stretch:
                guard let ctx = stretchCtx else { return }
                if pendingStretchReset || !wasStretchPath || stretchOutOfStep {
                    // Signalsmith gets the audio before `pos` as history and
                    // renders on from there, dropping `outputLatency` frames,
                    // so its output starts exactly at `pos` and runs steady;
                    // input then runs `inputLatency + rate * outputLatency`
                    // ahead of the output. (`outputSeek` primes without
                    // history and leaves a jump where its first block lands.)
                    stretchInputRemainder = 0
                    stretchInputFader.reset()
                    stretchPrimeRate = playbackRate
                    let history = stretchSeekLengthSamples
                    let preRoll = Int((playbackRate * Double(stretchOutputLatencySamples)).rounded())
                    stretchCursor = Int(pos) + stretchInputLatencySamples - history
                    stretchLead = stretchInputLatencySamples + preRoll
                    if history + preRoll <= Self.stretchBufferMax {
                        let input = stretchInputBuffer
                        fillStretchInput(input, count: history + preRoll, samples: src,
                                         available: localCount, fullCount: fullCount, loop: stretchLoop)
                        SignalsmithStretchPrimeStereo(ctx, input.left, input.right, Int32(history), Int32(preRoll))
                    } else {
                        SignalsmithStretchReset(ctx)
                        stretchCursor += history + preRoll
                    }
                }

                let requestedInput = Double(frames) * playbackRate + stretchInputRemainder
                let wholeInput = Int(requestedInput.rounded(.down))
                let inputCount = min(wholeInput, Self.stretchBufferMax)
                stretchInputRemainder = requestedInput - Double(wholeInput)

                let input = stretchInputBuffer
                fillStretchInput(input, count: inputCount, samples: src,
                                 available: localCount, fullCount: fullCount, loop: stretchLoop)
                SignalsmithStretchProcessStereo(ctx, input.left, input.right, Int32(inputCount),
                                                out.left, out.right, Int32(frames))
                outputFader.apply(to: out, range: 0..<frames, samples: src, curve: crossfadeCurve)

                // The output moves through the source as fast as the input.
                let before = pos
                pos += Double(inputCount)
                if let stretchLoop, pos >= stretchLoop.end {
                    // Wraps as often as the input did, even in a loop shorter
                    // than a callback; a playhead already past a new end
                    // goes to the start.
                    let overshoot = pos - stretchLoop.end
                    pos = stretchLoop.start + (before < stretchLoop.end
                        ? overshoot.truncatingRemainder(dividingBy: stretchLoop.length) : 0)
                    if before >= stretchLoop.end { renderStartPosition = pos - Double(inputCount) }
                    wraps += 1
                    // Heard later by the trail a rate change since the prime
                    // added, at the steady rate: right after a rate change,
                    // `audiblePositionLocked`'s heard tempo can put the
                    // display a few milliseconds off this.
                    let trail = (playbackRate - stretchPrimeRate) * Double(stretchOutputLatencySamples)
                    lastWrapSeconds = (max(0, stretchLoop.end - before) + trail) / playbackRate / sampleRate
                    firstWrapSeconds = lastWrapSeconds
                    // A wrap starts the loop on a whole input sample.
                    stretchInputRemainder = 0
                }
                wasStretchPath = true

            case .plain:
                // Normal playback (fast path / varispeed, no master-tempo stretch).
                wasStretchPath = false
                stretchInputRemainder = 0
                let wrapLoop = slope > 0 ? loop : nil
                var start = 0
                while true {
                    if let wrapLoop, pos >= wrapLoop.end {
                        // The audio past the loop's end, even past the out
                        // point, fades out under the loop's start. A playhead
                        // already past a new end goes to the start.
                        let overshoot = pos - wrapLoop.end
                        let tailStart = slope == 1 ? pos.rounded(.towardZero) : pos
                        outputFader.fadeOutVoice(at: tailStart, slope: slope, readCount: fullCount, curve: crossfadeCurve)
                        pos = wrapLoop.start + (start > 0 && overshoot < wrapLoop.length ? overshoot : 0)
                        if start == 0 { renderStartPosition = pos }
                        if wraps == 0 { firstWrapSeconds = Double(start) / sampleRate }
                        wraps += 1
                        lastWrapSeconds = Double(start) / sampleRate
                    }
                    guard start < frames else { break }
                    var count = frames - start
                    if let wrapLoop {
                        let framesToEnd = (wrapLoop.end - pos) / slope
                        if framesToEnd < Double(count) { count = max(1, Int(framesToEnd.rounded(.up))) }
                    }
                    renderPlain(into: out.left + start, count: count, from: pos, slope: slope,
                                samples: src.left, available: localCount)
                    renderPlain(into: out.right + start, count: count, from: pos, slope: slope,
                                samples: src.right, available: localCount)
                    outputFader.apply(to: out, range: start..<(start + count), samples: src, curve: crossfadeCurve)
                    pos += Double(count) * slope
                    start += count
                }
            }
        }
        applyGain(to: out, frames: frames, gain: gain)

        // The 1x path reads whole samples, so it fades out from one too,
        // rounding down as it does before the start.
        let voicePosition = path == .plain && slope == 1 ? pos.rounded(.down) : pos
        lastVoice = Voice(position: voicePosition, slope: slope, path: path, generation: positionGeneration)

        os_unfair_lock_lock(stateLock)
        // If scratch ended mid-render, endScratch already snapped _position to
        // _scratchPrevPos — don't clobber it with our locally-advanced value.
        if positionGeneration == _positionGeneration && !(scrubbing && !_isScrubbing) {
            _position = pos
            _stretchInputRemainder = stretchInputRemainder
            _stretchPrimeRate = path == .stretch ? stretchPrimeRate : nil
            let renderLoop: LoopRegion?
            switch path {
            case .stretch: renderLoop = stretchLoop
            case .plain: renderLoop = slope > 0 ? loop : nil
            case .scratch: renderLoop = nil
            }
            if wraps > 0, let wrapLoop = renderLoop {
                // Wraps within one callback are heard together.
                addWrapLocked(audibleAt: renderTime + firstWrapSeconds + audibleDelay)
                _loopWrapAudibleAt = renderTime + lastWrapSeconds + audibleDelay
                _wrapLoopStart = wrapLoop.start
                _wrapLoopLength = wrapLoop.length
            }
            if startsPlayback {
                // The first audio since play, a seek or a scratch: all of it
                // is at this rate, even one set after that call.
                _heardTempo.reset(to: abs(playbackRate))
                _waveformTempo.reset(to: _waveformTempoTarget)
            } else if playing && !scrubbing {
                let stretchLatency = path == .stretch ? Double(stretchOutputLatencySamples) / sampleRate : 0
                let window = audibleDelay + stretchLatency
                _heardTempo.move(to: abs(playbackRate), at: _outputClock, over: window)
                _waveformTempo.move(to: _waveformTempoTarget, at: _outputClock, over: window)
            }
            _renderAnchorClock = _outputClock
            _renderAnchorTime = renderTime
            _renderAnchorPosition = renderStartPosition
            _renderAnchorSlope = slope * sampleRate
            _renderAnchorDuration = Double(frames) / sampleRate
            _renderAnchorGeneration = positionGeneration
            _renderAnchorLoopStart = renderLoop?.start ?? 0
            _renderAnchorLoopEnd = renderLoop?.end ?? .infinity
        }
        _outputClock += Double(frames) / sampleRate
        os_unfair_lock_unlock(stateLock)

        return noErr
    }

    /// Feeds `count` master-tempo input samples from `stretchCursor` into
    /// `input`. At the loop's end the input runs on into the start, so
    /// Signalsmith keeps its state, crossfaded so the seam has no step.
    private func fillStretchInput(_ input: StereoOutput, count: Int, samples src: DeckPCM.Planes,
                                  available: Int, fullCount: Int, loop: LoopRegion?) {
        var filled = 0
        while true {
            if let loop, Double(stretchCursor) >= loop.end {
                let end = Int(loop.end)
                let length = end - Int(loop.start)
                let overshoot = stretchCursor - end
                stretchInputFader.fadeOutVoice(at: Double(stretchCursor), slope: 1, readCount: fullCount, curve: crossfadeCurve)
                stretchCursor = Int(loop.start) + (overshoot < length ? overshoot : 0)
            }
            guard filled < count else { break }
            var chunk = count - filled
            if let loop { chunk = min(chunk, Int(loop.end) - stretchCursor) }
            Self.copySamples(from: src.left, start: stretchCursor, count: chunk, available: available, into: input.left + filled)
            Self.copySamples(from: src.right, start: stretchCursor, count: chunk, available: available, into: input.right + filled)
            stretchInputFader.apply(to: input, range: filled..<(filled + chunk), samples: src, curve: crossfadeCurve)
            filled += chunk
            stretchCursor += chunk
        }
    }

    /// Where `stretchCursor` belongs while the output plays `pos`:
    /// `stretchLead` on, wrapped as `fillStretchInput` wraps it.
    private func stretchCursorTarget(for pos: Double, loop: LoopRegion?) -> Int {
        let ahead = Int(pos) + stretchLead
        guard let loop, Double(ahead) >= loop.end else { return ahead }
        let start = Int(loop.start)
        let end = Int(loop.end)
        return start + (ahead - end) % (end - start)
    }

    /// Lets Signalsmith play the master-tempo voice on for `frames` more
    /// frames into `tail`, at unity gain.
    private func renderStretchTail(into tail: StereoOutput, frames: Int, rate: Double,
                                   samples src: DeckPCM.Planes, available: Int, fullCount: Int,
                                   loop: LoopRegion?) {
        guard let ctx = stretchCtx else {
            memset(tail.left, 0, frames * MemoryLayout<Float>.size)
            memset(tail.right, 0, frames * MemoryLayout<Float>.size)
            return
        }
        let count = min(Int((Double(frames) * rate).rounded()), Self.stretchBufferMax)
        let input = stretchInputBuffer
        fillStretchInput(input, count: count, samples: src,
                         available: available, fullCount: fullCount, loop: loop)
        SignalsmithStretchProcessStereo(ctx, input.left, input.right, Int32(count),
                                        tail.left, tail.right, Int32(frames))
        // Signalsmith has moved on; the next master-tempo voice primes afresh.
        wasStretchPath = false
    }

    /// Plays `count` frames from `start` at `slope` source samples per
    /// frame, at unity gain. Positions outside `0..<available` play silence.
    private func renderPlain(into out: UnsafeMutablePointer<Float>, count: Int, from start: Double, slope: Double,
                             samples src: UnsafeBufferPointer<Float>, available: Int) {
        if slope == 1 {
            // Exact 1.0x forward — bulk copy.
            let first = Int(start)
            if start >= 0 && first + count <= available {
                _ = memcpy(out, src.baseAddress! + first, count * MemoryLayout<Float>.size)
            } else {
                var position = start
                for i in 0..<count {
                    let idx = Int(position)
                    out[i] = position >= 0 && idx < available ? src[idx] : 0
                    position += 1
                }
            }
            return
        }
        let end = start + Double(count) * slope
        if min(start, end) >= 1 && max(start, end) < Double(available - 2) {
            // Keep all four taps in range, including for reverse playback.
            // Rebase each chunk in Double so only the fraction rounds to Float.
            var done = 0
            while done < count {
                let chunk = min(count - done, Self.rampChunkFrames)
                let first = start + Double(done) * slope
                let base = Int(min(first, start + Double(done + chunk) * slope))
                let source = src.baseAddress! + base
                let destination = out + done
                // Gather four adjacent taps per lane, then transpose so each
                // vector holds the same tap for four consecutive output frames.
                var positions = SIMD4(0, 1, 2, 3) * slope + (first - Double(base))
                let vectorEnd = chunk - chunk % 4
                var i = 0
                while i < vectorEnd {
                    let indices = simd_long(positions)
                    let frac = simd_float(positions - floor(positions))
                    let taps = simd_float4x4(
                        Self.taps(source + indices.x), Self.taps(source + indices.y),
                        Self.taps(source + indices.z), Self.taps(source + indices.w)
                    ).transpose.columns
                    let result = Self.hermite(taps.0, taps.1, taps.2, taps.3, frac)
                    UnsafeMutableRawPointer(destination + i).storeBytes(of: result, as: SIMD4<Float>.self)
                    positions += 4 * slope
                    i += 4
                }
                var position = positions.x
                for i in vectorEnd..<chunk {
                    let idx = Int(position)
                    let fraction = Float(position - Double(idx))
                    let tap = source + idx
                    destination[i] = Self.hermite(tap[-1], tap[0], tap[1], tap[2], fraction)
                    position += slope
                }
                done += chunk
            }
        } else {
            // Edge case: near boundaries or reverse past the start.
            let lastIdx = available - 1
            var position = start
            for i in 0..<count {
                let idx = Int(position)
                // `Int` truncates toward zero, so a position just before the
                // start needs its own check.
                if position >= 0, idx < available {
                    out[i] = Self.hermite(src, idx, Float(position - Double(idx)), lastIdx: lastIdx)
                } else {
                    out[i] = 0
                }
                position += slope
            }
        }
    }

    @inline(__always)
    private static func taps(_ sample: UnsafePointer<Float>) -> SIMD4<Float> {
        UnsafeRawPointer(sample - 1).loadUnaligned(as: SIMD4<Float>.self)
    }

    @inline(__always)
    private static func hermite(_ s0: SIMD4<Float>, _ s1: SIMD4<Float>, _ s2: SIMD4<Float>,
                                _ s3: SIMD4<Float>, _ frac: SIMD4<Float>) -> SIMD4<Float> {
        let c1 = (s2 - s0) * 0.5
        let c2 = s0.addingProduct(s1, -2.5).addingProduct(s2, 2).addingProduct(s3, -0.5)
        let c3 = ((s3 - s0) * 0.5).addingProduct(s1 - s2, 1.5)
        return s1.addingProduct(frac, c1.addingProduct(frac, c2.addingProduct(frac, c3)))
    }

    /// 4-point cubic Hermite interpolation at `idx + frac`.
    @inline(__always)
    private static func hermite(_ s: UnsafeBufferPointer<Float>, _ idx: Int, _ frac: Float, lastIdx: Int) -> Float {
        let s0 = s[max(0, min(lastIdx, idx - 1))]
        let s1 = s[max(0, min(lastIdx, idx))]
        let s2 = s[max(0, min(lastIdx, idx + 1))]
        let s3 = s[max(0, min(lastIdx, idx + 2))]
        return hermite(s0, s1, s2, s3, frac)
    }

    @inline(__always)
    fileprivate static func hermite(_ s0: Float, _ s1: Float, _ s2: Float, _ s3: Float, _ frac: Float) -> Float {
        let c1 = (s2 - s0) * 0.5
        let c2 = s0 - s1 * 2.5 + s2 * 2.0 - s3 * 0.5
        let c3 = (s3 - s0) * 0.5 + (s1 - s2) * 1.5
        return ((c3 * frac + c2) * frac + c1) * frac + s1
    }

    /// Copies `count` samples from `start`; positions outside `0..<available`
    /// copy as silence.
    private static func copySamples(from src: UnsafeBufferPointer<Float>, start: Int, count: Int,
                                    available: Int, into dst: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        if start >= 0 && start + count <= available {
            _ = memcpy(dst, src.baseAddress! + start, count * MemoryLayout<Float>.size)
            return
        }
        memset(dst, 0, count * MemoryLayout<Float>.size)
        let low = max(start, 0)
        let high = min(start + count, available)
        if high > low {
            _ = memcpy(dst + (low - start), src.baseAddress! + low, (high - low) * MemoryLayout<Float>.size)
        }
    }

    /// Applies the volume, ramping across the callback when it changed so a
    /// fader move never steps the waveform.
    private func applyGain(to out: StereoOutput, frames: Int, gain: Float) {
        if gain == lastGain {
            if gain != 1 {
                var g = gain
                vDSP_vsmul(out.left, 1, &g, out.left, 1, vDSP_Length(frames))
                vDSP_vsmul(out.right, 1, &g, out.right, 1, vDSP_Length(frames))
            }
            return
        }
        var start = lastGain
        var step = (gain - lastGain) / Float(frames)
        vDSP_vrampmul(out.left, 1, &start, &step, out.left, 1, vDSP_Length(frames))
        start = lastGain
        vDSP_vrampmul(out.right, 1, &start, &step, out.right, 1, vDSP_Length(frames))
        lastGain = gain
    }

    // MARK: - Playback Control

    func play() {
        os_unfair_lock_lock(stateLock)
        playLocked()
        os_unfair_lock_unlock(stateLock)
    }

    /// Plays along with a video that already runs without this engine, on a
    /// clock at `seconds` at `time` (`CACurrentMediaTime` seconds) that moves
    /// at the rate set, and jumped last at `notBefore`. The audio comes in
    /// where that clock is once it is heard, faded in; until then the
    /// playback position is that clock's, so the picture goes on unchanged.
    func join(at seconds: Double, time: CFTimeInterval, notBefore: CFTimeInterval) {
        os_unfair_lock_lock(stateLock)
        let clock = JoinedClock(position: seconds * sampleRate, time: time, rate: _playbackRate, notBefore: notBefore)
        _position = max(0, clock.position(at: CACurrentMediaTime(), sampleRate: sampleRate))
        _positionGeneration &+= 1
        resetLoopWrapsLocked()
        playLocked()
        _join = clock
        os_unfair_lock_unlock(stateLock)
    }

    /// Whether `join` would be heard: the output has started, and is not
    /// being switched to another device.
    var canJoin: Bool {
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        return _outputStarted && _pendingDeviceRequest == 0
    }

    /// stateLock held.
    private func leaveJoinedClockLocked() {
        _join = nil
        _joinHeardAt = .infinity
    }

    /// stateLock held.
    private func playLocked() {
        leaveJoinedClockLocked()
        _pausedInALaterLoopPass = false
        // Flag render to prime Signalsmith; all ctx access stays on the render
        // thread (cross-thread access caused EXC_BAD_ACCESS during scrub).
        _pendingStretchReset = true
        _stretchInputRemainder = 0
        _isPlaying = true
        _playStartWallTime = CACurrentMediaTime()
        _playStartPos = _position
        _latencyDisplay = true
        _needsPlayStartAnchor = true
        resetHeardTempoLocked()
    }

    func pause() {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(stateLock)
        let held = heldPositionLocked(at: now)
        let shown = held.position
        let wasPlaying = _isPlaying
        _isPlaying = false
        _stretchInputRemainder = 0
        _positionGeneration &+= 1
        if wasPlaying && !_isScrubbing {
            // Rewind `_position` to the position the waveform shows, so it
            // stays put across the pause, in any direction and with or
            // without latency compensation. With compensation this also
            // removes the `rate × latency` forward jump the next play press
            // used to make. Pause during priming freezes at `_playStartPos`.
            // The output still plays its pre-pause tail, so rapid pause→play
            // within `latency` can briefly duplicate audio. The frame kept
            // shows the position its lead ahead, which can run past what was
            // rendered; resuming then skips that. Both are trade-offs accepted
            // for smooth visuals.
            _position = max(0, shown)
            _pausedInALaterLoopPass = held.inALaterLoopPass
        }
        if _latencyDisplay && _playbackRate > 0 {
            // `_position` above is already what is shown.
            _latencyDisplay = false
            _stretchPrimeRate = nil
        }
        // The position above already counts the wraps heard, and resuming
        // plays one not heard yet again. The player restarts decoding at
        // this position, so no wrap is left to follow.
        resetLoopWrapsLocked()
        leaveJoinedClockLocked()
        os_unfair_lock_unlock(stateLock)
    }

    func stop() {
        os_unfair_lock_lock(stateLock)
        _pausedInALaterLoopPass = false
        _isPlaying = false
        _position = 0
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        _pendingStretchReset = true
        _latencyDisplay = false
        resetLoopWrapsLocked()
        leaveJoinedClockLocked()
        os_unfair_lock_unlock(stateLock)
    }

    func seek(to seconds: Double) {
        os_unfair_lock_lock(stateLock)
        _pausedInALaterLoopPass = false
        if !_isScrubbing {
            // Video can outlast its audio. The render path already outputs
            // silence beyond the samples while advancing this master clock.
            let position = max(0, seconds * sampleRate)
            _position = _isLooping ? min(position, _loopEndSample ?? Double(sampleCount)) : position
            _positionGeneration &+= 1
            _stretchInputRemainder = 0
            resetLoopWrapsLocked()
            leaveJoinedClockLocked()
        }
        _pendingStretchReset = true
        if _isPlaying {
            // Re-arm priming freeze so display snaps to the new target
            // instead of showing `target - latency` while the HW buffer
            // still plays out pre-seek audio.
            _playStartWallTime = CACurrentMediaTime()
            _playStartPos = _position
            _latencyDisplay = true
            _needsPlayStartAnchor = true
            resetHeardTempoLocked()
        } else {
            // Paused seek: show raw target, not `target - latency`.
            _latencyDisplay = false
        }
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Properties

    /// Playback position aligned with audible output — single time axis for
    /// waveform, cue markers, video sync, and seek targets.
    /// - Scratching: returns raw drag position so display tracks the finger.
    /// - Reverse playback: returns raw engine pos (skips forward's latency
    ///   formula — `pos − latency` is wrong in reverse and switching signs
    ///   at forward↔reverse transitions produced a 2×latency snap). Pairs
    ///   with `setRate()` clearing `_latencyDisplay` on reverse→forward exit.
    /// - Forward, priming (first `freezeDuration` after play/seek/endScratch):
    ///   freezes at `_playStartPos` so display doesn't dip during HW buffer
    ///   priming while audio is still inaudible.
    /// - Forward, post-priming: `pos − heardTempo × freezeDuration`, which
    ///   equals the audible source position for any forward rate (1.0x gives
    ///   `pos − latency`; 1.2x gives `pos − 1.2 × latency`, etc.); the heard
    ///   tempo moves to a new rate as the audio rendered before it plays out,
    ///   so a rate change bends the clock. Transition from freeze is
    ///   continuous at any rate because `pos` at priming end equals
    ///   `_playStartPos + rate × freezeDuration × SR`.
    /// - Paused: returns raw `pos`. `pause()` rewinds `_position` to the
    ///   last-displayed (audible) position and clears `_latencyDisplay` so
    ///   paused display and next-play freeze share the same raw axis — zero
    ///   jump at play press.
    var currentTime: Double {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(stateLock)
        let position = displayedPositionLocked(at: now, extrapolationMargin: nil)
        os_unfair_lock_unlock(stateLock)
        return max(0, position / sampleRate)
    }

    /// `currentTime` for a display frame shown at `time` (`CACurrentMediaTime`
    /// seconds). `currentTime` moves once per render callback; this carries the
    /// position on from the last render at its speed, so a view redrawn every
    /// display frame moves by the same amount each frame. Same rules as
    /// `currentTime` for scratching, reverse, pause, loops, and the post-play freeze.
    /// Ask only for frames that will be drawn: the last time asked for is the
    /// frame a pause or a scratch keeps.
    func displayTime(at time: CFTimeInterval) -> Double {
        displayState(at: time, deckTempo: nil).seconds
    }

    /// `displayTime(at:)` for a video frame shown at `time`. The waveform's
    /// frames decide which position a pause or a scratch keeps and whether
    /// the waveform reappears after a while hidden; a video frame changes
    /// neither. While callbacks are late, as during a device switch, it waits
    /// where the last render ends instead of running on: the player stops at
    /// an out point by it.
    ///
    /// `time` may be when the frame reaches the screen rather than its vsync
    /// (`PresentationLatency`): the position is carried that much further
    /// past the last render, or back before it for a time already past.
    func videoFrameTime(at time: CFTimeInterval) -> Double {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(stateLock)
        let margin = callbacksStalledLocked(at: now) ? 0 : Self.displayExtrapolationMargin + max(0, time - now)
        let position = displayedPositionLocked(at: time, extrapolationMargin: margin,
                                               backwardMargin: max(0, now - time))
        os_unfair_lock_unlock(stateLock)
        return max(0, position / sampleRate)
    }

    /// `videoFrameTime(at:)`, and the loop pass it falls in against the one
    /// the video decoder is in, which restarts a loop once `takeLoopWrap()`
    /// reports its wrap: 1 for the pass after, −1 for the pass before, else 0.
    /// Between now and `time` the loop wrapped if the position ran from what
    /// is heard now over the loop's end and on from its start, as far as that
    /// time takes it: a position that only reads earlier (as while playback
    /// starts) is no wrap. A time before the last wrap heard is in the pass
    /// before also once the loop is off: the position there is still the
    /// pass's end (`audiblePositionLocked`).
    func videoFrameTimeAndPass(at time: CFTimeInterval) -> (seconds: Double, pass: Int) {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(stateLock)
        let stalled = callbacksStalledLocked(at: now)
        let margin = stalled ? 0 : Self.displayExtrapolationMargin + max(0, time - now)
        let position = displayedPositionLocked(at: time, extrapolationMargin: margin,
                                               backwardMargin: max(0, now - time))
        let heard = displayedPositionLocked(at: now, extrapolationMargin: stalled ? 0 : Self.displayExtrapolationMargin)
        let loop = _isLooping ? _loopEndSample.map { (start: max(0, _loopStartSample), end: $0) } : nil
        let speed = max(1, abs(_playbackRate))
        let untakenWrap = _wrapTimesCount > 0 && now >= _wrapAudibleTimes[_wrapTimesHead]
            || _join != nil && _joinHeardAt == .infinity
                && displayedPositionAndWrapLocked(at: now, extrapolationMargin: nil).pastTheRendersLoopEnd
        let lastWrapHeard = _loopWrapAudibleAt > 0 && _loopWrapAudibleAt <= now ? _loopWrapAudibleAt : nil
        os_unfair_lock_unlock(stateLock)
        var pass = 0
        if let loop, loop.end > loop.start {
            // How far the position can run from now to `time`, with room for
            // the tempo easing and the render's steps.
            let reach = (abs(time - now) * speed * 1.5 + Self.passSlack) * sampleRate
            if time > now, position < heard, (loop.end - heard) + (position - loop.start) <= reach {
                pass = 1
            } else if time < now, position > heard, (loop.end - position) + (heard - loop.start) <= reach {
                pass = -1
            }
        }
        if pass == 0, let lastWrapHeard, time < lastWrapHeard { pass = -1 }
        if untakenWrap { pass += 1 }
        return (max(0, position / sampleRate), pass)
    }

    /// Room for a wrap's reach (`videoFrameTimeAndPass`), in seconds.
    private static let passSlack = 0.02

    /// `videoFrameTime(at:)` while playing; nil while paused or stopped. One read under the
    /// lock, so a pause and the seek after it (CUE, Stop) are never read as a jump in playback.
    /// `lead`: for a frame aimed at `time` that reaches the screen that much later (see
    /// `displayState`), what is heard then.
    func playingVideoFrameTime(at time: CFTimeInterval, lead: Double = 0) -> Double? {
        let now = CACurrentMediaTime()
        let lead = lead.isFinite ? lead : 0
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        guard _isPlaying else { return nil }
        let margin = callbacksStalledLocked(at: now) ? 0 : Self.displayExtrapolationMargin + max(0, lead)
        let position = displayedPositionLocked(at: time + lead, extrapolationMargin: margin,
                                               backwardMargin: max(0, -lead))
        return max(0, position / sampleRate)
    }

    /// The rate last set (`setRate`), below 0 backwards.
    var signedRate: Double {
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        return _playbackRate
    }

    /// `displayTime(at:)` and the tempo the waveform is drawn at for that
    /// frame. `deckTempo` is the deck's sustained rate (its fader or Auto
    /// Sync, not a nudge); nil keeps the last one. While playing, a change to
    /// it stretches the waveform over the time the audio already waiting in
    /// the output takes to play out, the time the new rate takes to be heard;
    /// a nudge only changes how fast the waveform moves.
    ///
    /// `lead` is how long after `time`, the display link's target, the frame
    /// reaches the screen (`PresentationLatency`): it shows what is heard
    /// then, carried that much further past the last render, or back before
    /// it when a negative fine offset makes the lead negative. A pause or a
    /// scratch keeps that position too, so the waveform does not step back
    /// when one starts (see `heldPositionLocked`).
    func displayState(at time: CFTimeInterval, lead: Double = 0,
                      deckTempo: Double?) -> (seconds: Double, tempo: Double) {
        let lead = lead.isFinite ? lead : 0
        let shownAt = time + lead
        let margin = Self.displayExtrapolationMargin + max(0, lead)
        let backwardMargin = max(0, -lead)
        os_unfair_lock_lock(stateLock)
        if let deckTempo, deckTempo.isFinite, deckTempo != 0 {
            _waveformTempoTarget = abs(deckTempo)
            // No waveform was shown for a while, or ever on this engine: it
            // appears at the deck's tempo rather than stretching to it.
            if time - _lastDisplayTarget > Self.waveformReappearGap { _waveformTempo.reset(to: _waveformTempoTarget) }
        }
        _lastDisplayTarget = time
        _lastDisplayLead = lead
        var position = displayedPositionLocked(at: shownAt, extrapolationMargin: margin,
                                               backwardMargin: backwardMargin)
        // Past the deck's end forward playback is silence until the deck's stop
        // runs, which waits while the main thread is busy; the waveform holds
        // there instead of scrolling on. Audio that ends before the video is not
        // an end: the deck plays (and loops) on through the silent tail.
        if !_isScrubbing, _playbackRate > 0 {
            position = min(position, Double(_displayEndSample))
        }
        let tempo = _isPlaying && !_isScrubbing
            ? _waveformTempo.value(at: outputClockLocked(at: shownAt, extrapolationMargin: margin,
                                                         backwardMargin: backwardMargin))
            : _waveformTempoTarget
        os_unfair_lock_unlock(stateLock)
        return (max(0, position / sampleRate), tempo)
    }

    /// Where a pause or a scratch taking over at `now` holds the position,
    /// in samples: where the frame drawn for the coming vsync shows it, its
    /// lead included, so the waveform stays where it was rather than stepping
    /// back by the lead. Resuming then skips the audio between the end of
    /// the output's pre-pause tail and that position (the lead less the
    /// output latency); across a pause that is not heard as a jump. A
    /// waveform not drawn lately leaves no lead to keep, and neither does
    /// reverse playback: carried back by the lead, its hold could land before
    /// the in point, which stops it only as the audio reaches it. If callbacks have
    /// stalled, nothing past the last render plays, so it is held at most
    /// where that render ends. stateLock held.
    /// `inALaterLoopPass`: playing forward, the position is in a later loop
    /// pass than the decoder, so than the frame the display link last took.
    /// The decoder restarts a loop only once its wrap is heard
    /// (`takeLoopWrap`): the position is past a wrap it has not taken when the
    /// time it shows comes after the wrap is heard, or when carrying it on
    /// from the last render wrapped it past a loop end the render has not
    /// reached (the vsync ahead of now, the lead, master tempo's latency).
    private func heldPositionLocked(at now: CFTimeInterval) -> (position: Double, inALaterLoopPass: Bool) {
        let lead = now - _lastDisplayTarget <= Self.waveformReappearGap && _playbackRate > 0 ? _lastDisplayLead : 0
        let stalled = callbacksStalledLocked(at: now)
        let target = max(now, _lastDisplayTarget)
        // The waveform holds at the deck's end; so does what it keeps.
        let endsAtTheDeckEnd = !_isScrubbing && _playbackRate > 0
        let shownAt = target + lead
        let shown = displayedPositionAndWrapLocked(at: shownAt,
                                                   extrapolationMargin: stalled ? 0 : Self.displayExtrapolationMargin + max(0, lead),
                                                   backwardMargin: max(0, -lead))
        let position = endsAtTheDeckEnd ? min(shown.position, Double(_displayEndSample)) : shown.position
        let pastAnUntakenWrap = _wrapTimesCount > 0 && shownAt >= _wrapAudibleTimes[_wrapTimesHead]
        let inALaterLoopPass = _playbackRate > 0 && (shown.pastTheRendersLoopEnd || pastAnUntakenWrap)
        return (position, inALaterLoopPass)
    }

    /// The last pause kept a position in a later loop pass than the frame the
    /// display link last took (see `heldPositionLocked`). Until play, seek or
    /// stop.
    var pausedInALaterLoopPass: Bool {
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        return _pausedInALaterLoopPass
    }

    /// The next render callback is overdue at `now`. stateLock held.
    private func callbacksStalledLocked(at now: CFTimeInterval) -> Bool {
        now - _renderAnchorTime > _renderAnchorDuration + Self.stalledCallbackLateness
    }

    /// The source position shown at `now`, in samples. With a margin, carried
    /// on from the last render up to that far past its buffer, and back up to
    /// `backwardMargin` before its start; without one, where the last render
    /// left it. stateLock held.
    private func displayedPositionLocked(at now: CFTimeInterval, extrapolationMargin: Double?,
                                         backwardMargin: Double = 0) -> Double {
        displayedPositionAndWrapLocked(at: now, extrapolationMargin: extrapolationMargin,
                                       backwardMargin: backwardMargin).position
    }

    /// `displayedPositionLocked`, and whether carrying it on from the last
    /// render took it across that render's loop end, into a pass the render
    /// has not reached. stateLock held.
    private func displayedPositionAndWrapLocked(at now: CFTimeInterval, extrapolationMargin: Double?,
                                                backwardMargin: Double = 0) -> (position: Double, pastTheRendersLoopEnd: Bool) {
        if _isScrubbing { return (_scratchPrevPos, false) }
        // Playback joined a video clock and is not heard yet: that clock's.
        if let join = _join, now < _joinHeardAt {
            let position = join.position(at: now, sampleRate: sampleRate)
            guard let loop = loopRegionLocked(playableCount: min(sampleCount, _playableEndSample)),
                  position >= loop.end else { return (position, false) }
            // Once rendered, its wraps are reported at their times.
            return (Self.wrapped(position, into: loop), _joinHeardAt == .infinity)
        }
        var position = _position
        // Where `position` is on the output clock: the end of the last render.
        var clock = _outputClock
        var anchorLoop: LoopRegion?
        if let extrapolationMargin, _isPlaying, _renderAnchorGeneration == _positionGeneration, _renderAnchorTime > 0 {
            // A late callback holds the position a little past one buffer
            // rather than running on; the next render corrects it.
            let limit = _renderAnchorDuration + extrapolationMargin
            let elapsed = min(max(-backwardMargin, now - _renderAnchorTime), limit)
            position = _renderAnchorPosition + _renderAnchorSlope * elapsed
            clock = _renderAnchorClock + elapsed
            if _renderAnchorLoopEnd.isFinite {
                anchorLoop = LoopRegion(start: _renderAnchorLoopStart, end: _renderAnchorLoopEnd)
            }
        }
        // Reverse playback: use raw engine pos. Forward presentation formula
        // (`pos - latency`) doesn't apply (engine pos is behind audible during
        // reverse), and switching formulas at direction transitions caused
        // a 2×latency snap. Raw pos → display lags audible by `latency`, but
        // no jumps at enter/exit — and reverse exit pairs with the
        // `setRate()` `_latencyDisplay` clear for clean forward handoff.
        if !_latencyDisplay || _playbackRate < 0 { return Self.wrappedAndWhether(position, into: anchorLoop) }
        // Until the first render after play/seek/endScratch nothing is
        // audible and the position has not moved, however long the output
        // takes to (re)start, for example during a device switch.
        let freezeDuration = outputLatency
        if _isPlaying && (_needsPlayStartAnchor || now - _playStartWallTime < freezeDuration) {
            return (_playStartPos, false)
        }
        let audible = audiblePositionLocked(from: position, at: now, freezeDuration: freezeDuration,
                                            tempo: _heardTempo.value(at: clock))
        return Self.wrappedAndWhether(audible, into: anchorLoop)
    }

    private static func wrappedAndWhether(_ position: Double, into loop: LoopRegion?) -> (Double, Bool) {
        let wrapped = wrapped(position, into: loop)
        return (wrapped, wrapped != position)
    }

    /// A position extrapolated past `loop`'s end, from a render that started
    /// before its wrap, wrapped back in: the output has wrapped by then too.
    private static func wrapped(_ position: Double, into loop: LoopRegion?) -> Double {
        guard let loop, position >= loop.end else { return position }
        return loop.start + (position - loop.end).truncatingRemainder(dividingBy: loop.length)
    }

    /// Where `time`, a frame between renders, falls on the output clock: no
    /// further past the last render than the display carries the position,
    /// as nothing more plays if callbacks stall. stateLock held.
    private func outputClockLocked(at time: CFTimeInterval, extrapolationMargin: Double,
                                   backwardMargin: Double = 0) -> Double {
        let limit = _renderAnchorDuration + extrapolationMargin
        return _renderAnchorClock + min(max(-backwardMargin, time - _renderAnchorTime), limit)
    }

    /// Nothing rendered is waiting in the output (play, seek, the end of a
    /// scratch): the heard tempo is the current one. stateLock held.
    private func resetHeardTempoLocked() {
        _heardTempo.reset(to: abs(_playbackRate))
        _waveformTempo.reset(to: _waveformTempoTarget)
    }

    /// The source position playing forward out of the device at `now`, in
    /// samples. stateLock held.
    private func audiblePositionLocked(from position: Double, at now: CFTimeInterval, freezeDuration: Double,
                                       tempo: Double) -> Double {
        // Forward: tempo-scaled latency. The audio waiting in the output ran
        // at the heard tempo, so `pos − tempo × latency` is the audible
        // source position (1.0x ≡ `pos − latency`; 1.2x ≡ `pos − 1.2 ×
        // latency`). While a rate change plays out, the heard tempo moves
        // between the two rates, so the position bends instead of jumping.
        var audible = position - tempo * freezeDuration * sampleRate
        if let primeRate = _stretchPrimeRate {
            // Master tempo's output trails its input more at a higher rate.
            audible -= (tempo - primeRate) * Double(stretchOutputLatencySamples)
        }
        // After a loop wrap the render is already at the start while the
        // output still plays the end: show the end until the wrap is heard.
        guard _loopWrapAudibleAt > 0, _wrapLoopLength > 0, audible < _wrapLoopStart else { return audible }
        guard now < _loopWrapAudibleAt else { return _wrapLoopStart }
        var offset = (audible - _wrapLoopStart).truncatingRemainder(dividingBy: _wrapLoopLength)
        if offset < 0 { offset += _wrapLoopLength }
        return _wrapLoopStart + offset
    }

    var isPlaying: Bool {
        os_unfair_lock_lock(stateLock)
        let p = _isPlaying
        os_unfair_lock_unlock(stateLock)
        return p
    }

    var isLooping: Bool {
        get {
            os_unfair_lock_lock(stateLock)
            let l = _isLooping
            os_unfair_lock_unlock(stateLock)
            return l
        }
        /// Loops over all playable samples.
        set {
            os_unfair_lock_lock(stateLock)
            _isLooping = newValue
            _loopStartSample = 0
            _loopEndSample = nil
            os_unfair_lock_unlock(stateLock)
        }
    }

    /// Loops forward playback from `end` back to `start` (seconds) inside
    /// the render: the end runs into the start with a crossfade instead of
    /// a gap. `takeLoopWrap()` reports each wrap once it is heard.
    func setLoop(start: Double, end: Double) {
        os_unfair_lock_lock(stateLock)
        _isLooping = true
        _loopStartSample = max(0, start * sampleRate)
        _loopEndSample = max(0, end * sampleRate)
        os_unfair_lock_unlock(stateLock)
    }

    /// A wrap already rendered still plays, and `takeLoopWrap()` still reports it.
    func clearLoop() {
        isLooping = false
    }

    /// True while forward playback wraps at a loop's end by itself.
    var hasLoop: Bool {
        os_unfair_lock_lock(stateLock)
        let looping = _isLooping
        os_unfair_lock_unlock(stateLock)
        return looping
    }

    /// True from a wrap's render until `takeLoopWrap()` reports it.
    var hasPendingLoopWrap: Bool {
        os_unfair_lock_lock(stateLock)
        let pending = _wrapTimesCount > 0
        os_unfair_lock_unlock(stateLock)
        return pending
    }

    /// True once after playback wrapped to the loop's start and the wrap
    /// reached the output, when `currentTime` went back to the start.
    /// Wraps heard by then are reported together; later ones stay pending.
    func takeLoopWrap() -> Bool {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(stateLock)
        defer { os_unfair_lock_unlock(stateLock) }
        guard _wrapTimesCount > 0, now >= _wrapAudibleTimes[_wrapTimesHead] else { return false }
        while _wrapTimesCount > 0 && now >= _wrapAudibleTimes[_wrapTimesHead] {
            _wrapTimesHead = (_wrapTimesHead + 1) % Self.wrapTimesCapacity
            _wrapTimesCount -= 1
        }
        return true
    }

    /// stateLock held.
    private func resetLoopWrapsLocked() {
        _wrapTimesCount = 0
        _loopWrapAudibleAt = 0
    }

    /// Limits audible samples to before `seconds`; nil plays to the end of the samples.
    func setPlayableEnd(seconds: Double?) {
        let endSample: Int
        if let seconds, seconds.isFinite {
            endSample = Int((max(0, seconds) * sampleRate).rounded())
        } else {
            endSample = .max
        }
        os_unfair_lock_lock(stateLock)
        _playableEndSample = endSample
        os_unfair_lock_unlock(stateLock)
    }

    /// Where the deck's playback ends, for the waveform; nil while unknown.
    func setDisplayEnd(seconds: Double?) {
        let endSample: Int
        if let seconds, seconds.isFinite {
            endSample = Int((max(0, seconds) * sampleRate).rounded())
        } else {
            endSample = .max
        }
        os_unfair_lock_lock(stateLock)
        _displayEndSample = endSample
        os_unfair_lock_unlock(stateLock)
    }

    func setRate(_ rate: Float) {
        os_unfair_lock_lock(stateLock)
        let wasReverse = _playbackRate < 0
        // A joined clock not rendered yet goes on from here at the new rate.
        if let join = _join, _joinHeardAt == .infinity {
            let now = max(CACurrentMediaTime(), join.notBefore)
            _join = JoinedClock(position: join.position(at: now, sampleRate: sampleRate), time: now,
                                rate: Double(rate), notBefore: join.notBefore)
        }
        _playbackRate = Double(rate)
        if _masterTempo && rate > 0 {
            _rate = 1.0
        } else {
            _rate = Double(rate)
        }
        // Exiting reverse → clear latency-display so the forward formula
        // (`pos - latency`) isn't applied to the reverse-residue engine pos.
        // Without this the display would snap backward by `latency` at the
        // moment rate returns to >= 0. Next play()/seek() re-arms as needed.
        if wasReverse && rate >= 0 {
            _latencyDisplay = false
        }
        os_unfair_lock_unlock(stateLock)
        // No Signalsmith reset — it handles rate changes dynamically across calls.
    }

    func setMasterTempo(_ enabled: Bool) {
        os_unfair_lock_lock(stateLock)
        _masterTempo = enabled
        let rate = Float(_playbackRate)
        if enabled && rate > 0 {
            _rate = 1.0
        } else {
            _rate = _playbackRate
        }
        os_unfair_lock_unlock(stateLock)
        // No Signalsmith reset — stale state recovers naturally as samples flow through.
    }

    func setVolume(_ volume: Float) {
        os_unfair_lock_lock(stateLock)
        _volume = max(0, min(1, volume))
        os_unfair_lock_unlock(stateLock)
    }

    func setNormalize(_ enabled: Bool) {
        os_unfair_lock_lock(stateLock)
        // The same again does not cut a glide short (`setOriginalPeak`).
        if enabled != _isNormalized {
            _isNormalized = enabled
            _logGain.reset(to: logGainLocked())
        }
        os_unfair_lock_unlock(stateLock)
    }

    private func logGainLocked() -> Double {
        log(Double(_isNormalized && originalPeak > 0 ? normalizedPeakLevel / originalPeak : unnormalizedLevel))
    }

    // MARK: - Scratch

    /// Returns the position the scratch starts from, in seconds: where the
    /// waveform shows it (`heldPositionLocked`), for gestures that move on
    /// from it.
    @discardableResult
    func startScratch(initialDisplacementSeconds: Double = 0) -> Double {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(stateLock)
        // Scratch from what is shown, not from the render ahead of it, which
        // may already be back at a loop's start.
        let heard = max(0, heldPositionLocked(at: now).position)
        _isScrubbing = true
        _position = heard
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        resetLoopWrapsLocked()
        leaveJoinedClockLocked()
        let initialVelocity = initialDisplacementSeconds / Self.scratchVelocityLifetime
        _scratchVelocity = max(-4, min(4, initialVelocity))
        _scratchPrevPos = heard
        _scratchPrevTime = now
        // Covers the rare case a scrub is short enough to be missed between
        // render callbacks — still forces a re-prime on next stretch entry.
        _pendingStretchReset = true
        os_unfair_lock_unlock(stateLock)
        return heard / sampleRate
    }

    func updateScratch(seconds: Double) {
        let now = CACurrentMediaTime()

        os_unfair_lock_lock(stateLock)
        // Scratching never wraps; a loop wraps once playback resumes.
        let newPos = max(0, seconds * sampleRate)
        let dt = now - _scratchPrevTime
        if dt > 0.001 {
            let sampleDelta = newPos - _scratchPrevPos
            let rawVelocity = sampleDelta / (dt * sampleRate)
            // Smooth velocity at gesture level to reduce input jitter
            _scratchVelocity = _scratchVelocity * 0.3 + rawVelocity * 0.7
        }
        // Don't jump _position — let render callback advance smoothly via velocity
        _scratchPrevPos = newPos
        _scratchPrevTime = now
        os_unfair_lock_unlock(stateLock)
    }

    func endScratch() {
        os_unfair_lock_lock(stateLock)
        _position = _scratchPrevPos  // snap to last gesture position (eliminate drift)
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        resetLoopWrapsLocked()
        _isScrubbing = false
        _scratchVelocity = 0
        _pendingStretchReset = true  // position jumped — re-prime stretch
        if _isPlaying {
            // Scratch released mid-playback — arm priming freeze so display
            // doesn't dip backward by latency while the HW buffer still plays
            // out scratch audio.
            _playStartWallTime = CACurrentMediaTime()
            _playStartPos = _position
            _latencyDisplay = true
            _needsPlayStartAnchor = true
            resetHeardTempoLocked()
        } else {
            _latencyDisplay = false
        }
        os_unfair_lock_unlock(stateLock)
    }

    // MARK: - Cleanup

    /// Silences playback and returns at once. The output stops and is
    /// released on the lifecycle queue after any Core Audio call already
    /// running there; switches and restarts still queued are dropped.
    /// Signalsmith stays until deinit, as the render callback can run until
    /// the output stops.
    func cleanup() {
        pause()

        os_unfair_lock_lock(stateLock)
        let oldSamples = samples
        samples = DeckPCM(mono: [])
        sampleCount = 0
        _samplesGeneration &+= 1
        _position = 0
        _positionGeneration &+= 1
        _stretchInputRemainder = 0
        resetLoopWrapsLocked()
        os_unfair_lock_unlock(stateLock)

        lifecycleLock.withLock { outputGeneration &+= 1 }
        // The output renders until it is torn down, and a render running
        // now can still hold the samples. Releasing them after the teardown
        // frees them here rather than on the audio thread.
        lifecycleQueue.async { [weak self] in
            self?.tearDownOutput()
            _ = oldSamples
        }
    }

#if VJDECK_TESTING
    /// Runs the production render callback without starting an audio device.
    /// Shared by focused PCM tests and future player integration tests.
    func prepareOffline(samples: [Float], looping: Bool = false) {
        prepareOffline(samples: DeckPCM(mono: samples), looping: looping)
    }

    func prepareOffline(samples: DeckPCM, looping: Bool = false) {
        // Unity gain, so tests read the samples' own level.
        replaceSamples(samples, originalPeak: 1, normalizeAudio: false, keepsMonoMixLevel: false)
        isLooping = looping
        os_unfair_lock_lock(stateLock)
        _outputStarted = true
        os_unfair_lock_unlock(stateLock)
        if stretchCtx == nil {
            stretchCtx = SignalsmithStretchCreate(2, sampleRate, true)
        }
        if let ctx = stretchCtx {
            stretchInputLatencySamples = Int(SignalsmithStretchInputLatency(ctx))
            stretchOutputLatencySamples = Int(SignalsmithStretchOutputLatency(ctx))
            stretchSeekLengthSamples = Int(SignalsmithStretchSeekLength(ctx))
            warmUpStretch(ctx)
        }
    }

    /// Waits until the work queued so far on the lifecycle queue finished;
    /// false on timeout.
    func waitForLifecycleQueueForTesting(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        lifecycleQueue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Stands in for a device's output latency, which an offline engine lacks.
    func setOutputLatencyForTesting(_ seconds: Double) {
        os_unfair_lock_lock(stateLock)
        outputLatency = seconds
        os_unfair_lock_unlock(stateLock)
    }

    /// The output latency the playback clock uses, in seconds.
    var outputLatencyForTesting: Double {
        os_unfair_lock_lock(stateLock)
        let latency = outputLatency
        os_unfair_lock_unlock(stateLock)
        return latency
    }

    var offlinePositionSamples: Double {
        os_unfair_lock_lock(stateLock)
        let position = _position
        os_unfair_lock_unlock(stateLock)
        return position
    }

    func renderOffline(frameCount: Int) -> [Float] {
        renderStereoOffline(frameCount: frameCount).left
    }

    func renderStereoOffline(frameCount: Int) -> DeckPCM {
        var left = [Float](repeating: 0, count: frameCount)
        var right = left
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        left.withUnsafeMutableBytes { l in
            right.withUnsafeMutableBytes { r in
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(l.count), mData: l.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r.count), mData: r.baseAddress)
                var isSilence = ObjCBool(false)
                _ = render(isSilence: &isSilence, frameCount: AVAudioFrameCount(frameCount),
                           outputData: list.unsafeMutablePointer)
            }
        }
        return DeckPCM(left: left, right: right)
    }
#endif
}

/// Fades the current voice in while earlier voices fade out. A voice that
/// fades out is read straight from the samples where it left off, or, for
/// master tempo, rendered ahead into its own buffer. Render thread only.
private final class Crossfader {
    /// A jump during a jump's fade keeps both fading; past this many the
    /// quietest is dropped.
    private static let tailCapacity = 3
    private static let length = PCMAudioEngine.crossfadeFrames

    private var positions = [Double](repeating: 0, count: tailCapacity)
    private var slopes = [Double](repeating: 0, count: tailCapacity)
    /// Samples at or past this index read as silence.
    private var readCounts = [Int](repeating: 0, count: tailCapacity)
    private var isRendered = [Bool](repeating: false, count: tailCapacity)
    /// The level each voice had when it began to fade.
    private var startGains = [Float](repeating: 0, count: tailCapacity)
    /// `length` or more when the slot is free.
    private var progress = [Int](repeating: Crossfader.length, count: tailCapacity)
    /// One crossfade of audio per slot, for rendered voices.
    private let rendered: UnsafeMutablePointer<Float>
    private var activeTails = 0
    /// How far the current voice has faded in; `length` at full level.
    private var mainProgress = Crossfader.length
    /// How far each frame takes it: more than 1 for a start from silence.
    private var mainStep = 1

    init() {
        rendered = .allocate(capacity: 2 * Self.tailCapacity * Self.length)
        rendered.initialize(repeating: 0, count: 2 * Self.tailCapacity * Self.length)
    }

    deinit {
        rendered.deallocate()
    }

    var isIdle: Bool { activeTails == 0 && mainProgress >= Self.length }

    func reset() {
        for slot in progress.indices { progress[slot] = Self.length }
        activeTails = 0
        mainProgress = Self.length
    }

    /// The current voice starts from silence, quickly. Over a voice still
    /// fading out, as when play follows a pause at once, it takes as long as
    /// that one, so the two never add up to more than full level.
    func fadeIn() {
        mainProgress = 0
        mainStep = activeTails == 0 ? Self.length / PCMAudioEngine.startFadeFrames : 1
    }

    /// The current voice stops at `position` and fades out from there,
    /// moving `slope` samples per frame; the next voice fades in.
    func fadeOutVoice(at position: Double, slope: Double, readCount: Int, curve: UnsafePointer<Float>) {
        guard let slot = takeSlot(curve: curve) else { return }
        positions[slot] = position
        slopes[slot] = slope
        readCounts[slot] = readCount
        isRendered[slot] = false
    }

    /// The current voice fades out as `render` continues it; the next voice
    /// fades in. `render` fills one crossfade of frames at unity gain.
    func fadeOutRendered(curve: UnsafePointer<Float>, render: (StereoOutput, Int) -> Void) {
        guard let slot = takeSlot(curve: curve) else { return }
        isRendered[slot] = true
        let left = rendered + 2 * slot * Self.length
        render((left, left + Self.length), Self.length)
    }

    private func takeSlot(curve: UnsafePointer<Float>) -> Int? {
        let gain = mainProgress < Self.length ? curve[mainProgress] : 1
        mainProgress = 0
        mainStep = 1
        guard gain > 0 else { return nil }
        var slot = -1
        var quietest = 0
        for i in progress.indices {
            if progress[i] >= Self.length { slot = i; break }
            if progress[i] > progress[quietest] { quietest = i }
        }
        if slot < 0 {
            slot = quietest
        } else {
            activeTails += 1
        }
        startGains[slot] = gain
        progress[slot] = 0
        return slot
    }

    /// Fades `buffer[range]`, the current voice at unity gain, and mixes in
    /// the voices fading out.
    func apply(to buffer: StereoOutput, range: Range<Int>,
               samples: DeckPCM.Planes, curve: UnsafePointer<Float>) {
        guard !isIdle else { return }
        var i = range.lowerBound
        while mainProgress < Self.length && i < range.upperBound {
            buffer.left[i] *= curve[mainProgress]
            buffer.right[i] *= curve[mainProgress]
            mainProgress += mainStep
            i += 1
        }
        guard activeTails > 0 else { return }
        for slot in progress.indices where progress[slot] < Self.length {
            var step = progress[slot]
            var position = positions[slot]
            let gain = startGains[slot]
            let source = rendered + 2 * slot * Self.length
            var j = range.lowerBound
            while step < Self.length && j < range.upperBound {
                let left = isRendered[slot] ? source[step]
                    : Self.read(samples.left, at: position, count: readCounts[slot])
                let right = isRendered[slot] ? source[Self.length + step]
                    : Self.read(samples.right, at: position, count: readCounts[slot])
                buffer.left[j] += left * gain * (1 - curve[step])
                buffer.right[j] += right * gain * (1 - curve[step])
                position += slopes[slot]
                step += 1
                j += 1
            }
            progress[slot] = step
            positions[slot] = position
            if step >= Self.length { activeTails -= 1 }
        }
    }

    /// The live voice's 4-point Hermite, so a fade starts where it left
    /// off; silence outside `0..<count`.
    @inline(__always)
    private static func read(_ samples: UnsafeBufferPointer<Float>, at position: Double, count: Int) -> Float {
        guard position >= 0 else { return 0 }
        let idx = Int(position)
        guard idx < count else { return 0 }
        let last = count - 1
        return PCMAudioEngine.hermite(samples[max(0, idx - 1)], samples[idx], samples[min(last, idx + 1)],
                                      samples[min(last, idx + 2)], Float(position - Double(idx)))
    }
}
