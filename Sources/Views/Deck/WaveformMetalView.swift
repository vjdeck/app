import AppKit
import Metal
import QuartzCore

// MARK: - Metal-backed waveform (renders on a display-link queue)

// Must match WaveformLevel in MetalShaders.metal. `base + frac` is the bin
// (fractional) at the drawable's left edge, so the shader works in small
// numbers relative to it instead of track-sized ones.
private struct WaveformLevelUniform {
    var offset: Int32      // the level's first bin in the bin buffer
    var count: Int32
    var base: Int32
    var frac: Float
    var binsPerPixel: Float

    static let none = WaveformLevelUniform(offset: 0, count: 0, base: 0, frac: 0, binsPerPixel: 1)
}

// Must match WaveformUniforms in MetalShaders.metal. Positions are in drawable
// pixels from the left edge.
private struct WaveformUniforms {
    var viewWidth: Float
    var viewHeight: Float
    var fine: WaveformLevelUniform
    var coarse: WaveformLevelUniform
    var blend: Float       // 0 draws `fine`, 1 `coarse`
    var gain: Float
    var colorStyle: Int32  // WaveformColorStyle.shaderValue
    var hasRMS: Int32
    var hasBands: Int32
    var markerCount: Int32
    var playheadX: Float
    var audioStartX: Float // where the audio starts and ends
    var audioEndX: Float
    var cueX: Float        // -WaveformMetalDriver.offscreen when there is no cue
    var rangeStartX: Float // ±offscreen when the range has no edge there
    var rangeEndX: Float
    var gridCount: Int32   // beat-grid lines in their buffer
    var gridBeatAlpha: Float
    var gridBarAlpha: Float
    var pointScale: Float    // pixels in a point
    var laneHeight: Float    // the space above and below the waveform
    var badgeSide: Float     // a hot cue's numbered square
}

/// The strip's space above and below the waveform, which the beat grid's ticks, the marks'
/// triangles and most of a hot cue's square sit in, so the loudest audio never covers them.
struct WaveformLanes: Equatable {
    /// In points.
    let height: Double
    let badgeSide: Double

    init(stripHeight: Double) {
        height = min(8, max(2.5, stripHeight * 0.13))
        badgeSide = stripHeight < 24 ? 8 : 10
    }
}

/// The scrolling waveform: a Metal layer drawn on a display-link queue, off the main thread.
final class WaveformMetalView: NSView {
    private let layerView = MetalLayerView(frame: .zero)
    private let driver = WaveformMetalDriver()

    init(renderer: MetalRenderer, player: PlayerViewModel) {
        super.init(frame: .zero)
        layerView.metalLayer.device = renderer.device
        layerView.metalLayer.pixelFormat = .bgra8Unorm
        layerView.metalLayer.framebufferOnly = false
        layerView.autoresizingMask = [.width, .height]
        addSubview(layerView)
        driver.renderer = renderer
        driver.playerViewModel = player
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { true }

    /// `visibleSeconds` is the audio the strip spans at 1×; the drawn span eases toward it.
    func update(waveform: WaveformData, visibleSeconds: Double, colorStyle: WaveformColorStyle,
                playheadFraction: Double, playheadOffset: CGFloat) {
        driver.update(waveform: waveform, visibleSeconds: visibleSeconds, colorStyle: colorStyle,
                      playheadFraction: playheadFraction, playheadOffset: playheadOffset)
    }

    /// The seconds of audio the last frame spanned, after the zoom's easing and the tempo.
    var drawnSpanSeconds: Double { driver.drawnSpanSeconds }

    /// Draws while in a window; stops the display link when taken out.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            layerView.frame = bounds
            driver.stop()
            driver.start(view: layerView)
        } else {
            driver.stop()
        }
    }

    // Clicks belong to the strip around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class WaveformMetalDriver {
    var renderer: MetalRenderer?
    var playerViewModel: PlayerViewModel?
    private var displayLink: AppDisplayLinkDriver?
    private weak var metalLayer: CAMetalLayer?
    private var invalidated = false
    private let invalidationLock = NSLock()
    private let renderLock = NSLock()

    private let lock = NSLock()
    private var waveform: WaveformData?
    private var waveformVersion = 0
    private var targetVisibleSeconds = WaveformZoom.defaultSeconds
    private var colorStyle = WaveformColorStyle.standard
    private var playheadFraction = WaveformPlayheadPosition.standard.fraction
    /// Added to that, in points.
    private var playheadOffset: CGFloat = 0
    private var lastDrawnSpan: Double = 0

    /// The waveform is drawn on the time the audio plays in at the deck's
    /// sustained rate (its fader or Auto Sync): the strip spans the zoom's
    /// seconds at 1x, `tempo ×` that many at another rate. The scroll speed
    /// stays the same at any such rate, the beats sit as far apart as they
    /// are heard, and changing it stretches the waveform around the playhead.
    /// A nudge is a moment's push to line beats up: the waveform keeps its
    /// scale and moves faster or slower.
    private static let tempoRange: ClosedRange<Double> = 0.25...4
    /// How quickly the drawn tempo follows the heard one, so a sudden rate
    /// change stretches the waveform over a moment instead of in one frame.
    private static let tempoSmoothingTime: Double = 0.06
    /// How quickly the drawn span follows a zoom step.
    private static let zoomSmoothingTime: Double = 0.08
    // Render queue only.
    private var smoothedTempo = SmoothedValue()
    private var smoothedSeconds = SmoothedValue()
    private var webClockSmoother = WebBrowserDeckClock.Smoother()
    private var webClock: WebBrowserDeckClock?
    /// When this strip's frames reach the screen: each frame shows the playhead heard then.
    private let latency = PresentationLatency(name: "Deck waveform")
    private var uploadedVersion = -1
    private var drawn: DrawnWaveform?
    /// Bound in place of the bins while there are none to draw, so the marks still are.
    private var noBins: MTLBuffer?

    /// The bins on the GPU and what the shader needs to read them.
    private struct DrawnWaveform {
        let detail: WaveformDetail
        let bins: MTLBuffer
        let hasBands: Bool
    }

    var drawnSpanSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastDrawnSpan
    }

    // 60Hz render throttle
    private var throttle = DisplayLinkFrameThrottle()
    private let frameInterval: CFTimeInterval = 1.0 / 60.0

    // Metal waveform pipeline
    private struct WaveformFrameBuffers {
        let uniforms: MTLBuffer
        let markers: MTLBuffer
        // Eight float4 entries: RGB color and pixel x (-WaveformMetalDriver.offscreen when unset).
        let hotCues: MTLBuffer
        // Up to maxGridLines float2 entries, ascending: pixel x, and 1 for a bar line.
        let gridLines: MTLBuffer
    }

    private var waveformPipeline: MTLRenderPipelineState?
    /// The hot cues' numbers at the size they are drawn at.
    private var hotCueDigits: MTLTexture?
    private var frameBuffers: [WaveformFrameBuffers] = []
    private var frameBufferIndex = 0
    private static let maxFramesInFlight = 3
    private let inFlightSemaphore = DispatchSemaphore(value: WaveformMetalDriver.maxFramesInFlight)
    private let maxMarkers = 16
    /// Must match the shader's limit. Lines are at least `gridMinimumSpacing` apart,
    /// so this covers a strip about 3000 points wide.
    private static let maxGridLines = 512
    /// Beats or bars closer than this many points are left out.
    static let gridMinimumSpacing: Double = 6
    /// A pixel position the shader draws nothing at.
    static let offscreen: Float = 1e9

    func update(waveform newWaveform: WaveformData, visibleSeconds: Double, colorStyle newStyle: WaveformColorStyle,
                playheadFraction newFraction: Double, playheadOffset newOffset: CGFloat) {
        lock.lock()
        if waveform != newWaveform {
            // Normalize changes only the gain over a file's levels: no new upload.
            if !Self.drawsSameBins(waveform, newWaveform) { waveformVersion += 1 }
            waveform = newWaveform
        }
        targetVisibleSeconds = visibleSeconds
        colorStyle = newStyle
        playheadFraction = newFraction
        playheadOffset = newOffset
        lock.unlock()
    }

    private static func waitsForLevels(_ waveform: WaveformData) -> Bool {
        waveform.detail == nil && waveform.detailPending
    }

    /// Whether the bins on the GPU for `old` serve `new` too: a file's levels by
    /// identity, a web video's peaks by value.
    private static func drawsSameBins(_ old: WaveformData?, _ new: WaveformData) -> Bool {
        guard let old else { return false }
        if let detail = new.detail { return old.detail === detail }
        return old.detail == nil && old.detailPending == new.detailPending && old.samples == new.samples
            && old.bands == new.bands && old.duration == new.duration
    }

    @MainActor
    func start(view: MetalLayerView) {
        metalLayer = view.metalLayer
        setInvalidated(false)

        let driver = AppDisplayLinkDriver(
            label: "com.bada.VJDeck.waveform-display-link",
            frameCallback: { [weak self] targetTime in
                self?.render(targetTime: targetTime)
            }
        )
        displayLink = driver
        driver.start(for: view)
    }

    func stop() {
        setInvalidated(true)
        let driver = displayLink
        displayLink = nil
        driver?.stop()
    }

    private func setInvalidated(_ value: Bool) {
        invalidationLock.lock()
        invalidated = value
        invalidationLock.unlock()
    }

    private func isInvalidated() -> Bool {
        invalidationLock.lock()
        let value = invalidated
        invalidationLock.unlock()
        return value
    }

    private func render(targetTime: CFTimeInterval) {
        // A driver stopped while its render waits for a drawable keeps rendering on its own
        // queue after the next driver starts: one render at a time owns the render state.
        guard renderLock.try() else { return }
        defer { renderLock.unlock() }
        let now = CACurrentMediaTime()
        guard throttle.shouldRender(at: now, interval: frameInterval) else { return }
        autoreleasepool {
        guard !isInvalidated(), let layer = metalLayer, let renderer = renderer else { return }
        let size = layer.drawableSize
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0 else { return }

        // Lazy pipeline setup
        if waveformPipeline == nil { setupPipeline(device: renderer.device) }
        lock.lock()
        let waveform = self.waveform
        let version = waveformVersion
        let targetSeconds = targetVisibleSeconds
        let style = colorStyle
        let fraction = playheadFraction
        let offset = Double(playheadOffset)
        // A web video's peaks are normalized already.
        let gain = waveform?.detail != nil ? waveform?.detailGain ?? 1 : 1
        lock.unlock()
        if version != uploadedVersion {
            drawn = waveform.flatMap { upload($0, device: renderer.device) }
            // A buffer the GPU did not give is asked for again next frame.
            if drawn != nil || waveform.map(Self.waitsForLevels) ?? true { uploadedVersion = version }
        }
        // Marks and lanes are sized in points, whatever the display's scale.
        let pointScale = max(Double(layer.contentsScale), 1)
        let lanes = WaveformLanes(stripHeight: Double(h) / pointScale)
        prepareHotCueDigits(side: Int((lanes.badgeSide * pointScale).rounded()), device: renderer.device)
        guard let pipeline = waveformPipeline, !frameBuffers.isEmpty, let hotCueDigits,
              let binsBuffer = drawn?.bins ?? noBins else {
            if let drawable = layer.nextDrawable() {
                renderer.clearDrawable(drawable)
            }
            return
        }

        let semaphore = inFlightSemaphore
        guard semaphore.wait(timeout: .now()) == .success else { return }
        var submittedCommandBuffer = false
        defer {
            if !submittedCommandBuffer {
                semaphore.signal()
            }
        }

        guard let drawable = layer.nextDrawable() else { return }
        let bufferIndex = frameBufferIndex
        let buffers = frameBuffers[bufferIndex]

        let renderSnapshot = playerViewModel?.frameOutput.renderSnapshot()
        let mediaDuration = renderSnapshot.map { $0.duration.isFinite ? $0.duration : 0 } ?? 0
        // Where the playhead is when this frame reaches the screen, in
        // seconds: `lead` after the display link's target. Local audio moves
        // between its callbacks; a linked web video moves on from the page's
        // last exact time.
        let lead = latency.lead(at: targetTime)
        let shownAt = targetTime + lead
        let playheadSeconds: Double
        let heardTempo: Double
        let deckTempo = renderSnapshot?.tempo ?? 1
        if let state = playerViewModel?.playerService.audioDisplayState(at: targetTime, lead: lead,
                                                                         deckTempo: deckTempo) {
            webClock = nil
            webClockSmoother.reset()
            playheadSeconds = state.seconds
            heardTempo = state.tempo
        } else if let clock = playerViewModel?.frameOutput.browserVideoClock(),
                  case let generation = clock.drawGeneration,
                  let reading = clock.reading(atUptime: targetTime, lead: lead) {
            // Another tab's video is another time: start over from it.
            if webClock !== clock {
                webClock = clock
                webClockSmoother.reset()
            }
            playheadSeconds = webClockSmoother.seconds(for: reading, at: shownAt)
            // A pause keeps this frame's time (`WebBrowserDeckClock.heldTime`).
            clock.noteDrawn(seconds: playheadSeconds, at: targetTime, rate: reading.rate, generation: generation)
            heardTempo = deckTempo
        } else {
            webClock = nil
            webClockSmoother.reset()
            playheadSeconds = (renderSnapshot?.normalizedPosition ?? 0) * mediaDuration
            heardTempo = deckTempo
        }
        let tempoTarget = heardTempo.isFinite
            ? min(max(heardTempo, Self.tempoRange.lowerBound), Self.tempoRange.upperBound) : 1
        let tempo = smoothedTempo.move(toward: tempoTarget, at: targetTime, smoothing: Self.tempoSmoothingTime)
        let seconds = smoothedSeconds.move(toward: targetSeconds, at: targetTime, smoothing: Self.zoomSmoothingTime)
        let curMarkers = renderSnapshot?.markers ?? []
        let curHotCues = renderSnapshot?.hotCues ?? []
        let curCuePointRaw: Double = renderSnapshot?.cuePoint ?? -1
        let curRange = renderSnapshot?.playbackRange

        // The strip spans `seconds × tempo` of audio with the playhead
        // `fraction` of the way across, and `offset` points more; every pixel covers `secondsPerPixel` of it.
        let span = seconds * tempo
        lock.lock()
        lastDrawnSpan = span
        lock.unlock()
        let secondsPerPixel = span / Double(w)
        let playheadX = Double(w) * fraction + offset * pointScale
        // A web tab can report a live stream's duration as infinite.
        let playhead = playheadSeconds.isFinite ? playheadSeconds : 0
        let leftSeconds = playhead - playheadX * secondsPerPixel
        // Pixel x of a time in seconds, or of a position normalized to the media.
        func pixelX(seconds: Double) -> Float {
            Float(playheadX + (seconds - playhead) / secondsPerPixel)
        }
        func pixelX(normalized: Double) -> Float {
            pixelX(seconds: normalized * mediaDuration)
        }
        // Until a track's levels arrive, the marks are drawn over no waveform.
        let detail = drawn?.detail
        func levelUniform(_ index: Int) -> WaveformLevelUniform {
            guard let detail, detail.levels.indices.contains(index) else { return .none }
            let level = detail.levels[index]
            let startBin = leftSeconds / level.binDuration
            guard startBin.isFinite else { return .none }
            let base = min(max(startBin.rounded(.down), Double(Int32.min)), Double(Int32.max))
            return WaveformLevelUniform(
                offset: Int32(level.offset), count: Int32(level.count),
                base: Int32(base), frac: Float(startBin - base),
                binsPerPixel: Float(secondsPerPixel / level.binDuration))
        }
        let choice = detail?.levelChoice(secondsPerPixel: secondsPerPixel)
            ?? WaveformDetail.LevelChoice(level: 0, next: 0, blend: 0)

        // Markers, cues and range edges are stored as positions in the media;
        // they are drawn on the same time axis as the audio.
        let canPlaceMarks = mediaDuration > 0
        let markerCount = canPlaceMarks ? min(curMarkers.count, maxMarkers) : 0
        if markerCount > 0 {
            let mPtr = buffers.markers.contents().bindMemory(to: Float.self, capacity: markerCount)
            for i in 0..<markerCount { mPtr[i] = pixelX(normalized: curMarkers[i]) }
        }

        // Preserve empty slot indices so colors stay fixed when cues are removed.
        let hotCuePtr = buffers.hotCues.contents().bindMemory(to: SIMD4<Float>.self,
                                                             capacity: HotCuePalette.slotCount)
        for index in 0..<HotCuePalette.slotCount {
            let position = index < curHotCues.count ? curHotCues[index] : nil
            let x = canPlaceMarks ? position.map { pixelX(normalized: $0) } : nil
            hotCuePtr[index] = SIMD4(HotCuePalette.rgb(for: index), x ?? -Self.offscreen)
        }

        // The beat grid's lines on screen, ascending, as strongly as the zoom leaves them.
        var gridCount = 0
        var gridStrength = (beats: 0.0, bars: 0.0)
        if let grid = waveform?.beatGrid {
            gridStrength = grid.visibility(secondsPerPoint: secondsPerPixel * pointScale,
                                           minimumSpacing: Self.gridMinimumSpacing)
            if gridStrength.beats > 0 || gridStrength.bars > 0 {
                let lines = buffers.gridLines.contents().bindMemory(to: SIMD2<Float>.self, capacity: Self.maxGridLines)
                let margin = 2 * secondsPerPixel
                let rightSeconds = leftSeconds + span + margin
                var index = grid.firstIndex(atOrAfter: leftSeconds - margin)
                while index < grid.times.count, gridCount < Self.maxGridLines, grid.times[index] <= rightSeconds {
                    let isBar = grid.startsBar[index]
                    if (isBar ? gridStrength.bars : gridStrength.beats) > 0 {
                        lines[gridCount] = SIMD2(pixelX(seconds: grid.times[index]), isBar ? 1 : 0)
                        gridCount += 1
                    }
                    index += 1
                }
            }
        }

        let cueX = (canPlaceMarks && curCuePointRaw >= 0) ? pixelX(seconds: curCuePointRaw) : -Self.offscreen
        var rangeStartX = -Self.offscreen
        var rangeEndX = Self.offscreen
        if canPlaceMarks, let curRange {
            if curRange.start > 0 { rangeStartX = pixelX(normalized: curRange.start) }
            if curRange.end < 1 { rangeEndX = pixelX(normalized: curRange.end) }
        }

        // Fill uniforms
        let uPtr = buffers.uniforms.contents().bindMemory(to: WaveformUniforms.self, capacity: 1)
        uPtr.pointee = WaveformUniforms(
            viewWidth: Float(w),
            viewHeight: Float(h),
            fine: levelUniform(choice.level),
            coarse: levelUniform(choice.next),
            blend: Float(choice.blend),
            gain: gain,
            colorStyle: style.shaderValue,
            hasRMS: detail?.hasRMS == true ? 1 : 0,
            hasBands: drawn?.hasBands == true ? 1 : 0,
            markerCount: Int32(markerCount),
            playheadX: Float(playheadX),
            audioStartX: pixelX(seconds: 0),
            audioEndX: pixelX(seconds: detail?.duration ?? 0),
            cueX: cueX,
            rangeStartX: rangeStartX,
            rangeEndX: rangeEndX,
            gridCount: Int32(gridCount),
            gridBeatAlpha: Float(gridStrength.beats),
            gridBarAlpha: Float(gridStrength.bars),
            pointScale: Float(pointScale),
            laneHeight: Float(lanes.height * pointScale),
            badgeSide: Float(lanes.badgeSide * pointScale)
        )

        // Render directly to drawable
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].texture = drawable.texture
        guard let cb = renderer.commandQueue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBuffer(buffers.uniforms, offset: 0, index: 0)
        enc.setFragmentBuffer(binsBuffer, offset: 0, index: 1)
        enc.setFragmentBuffer(buffers.markers, offset: 0, index: 3)
        enc.setFragmentBuffer(buffers.hotCues, offset: 0, index: 4)
        enc.setFragmentBuffer(buffers.gridLines, offset: 0, index: 5)
        enc.setFragmentTexture(hotCueDigits, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        cb.addCompletedHandler { _ in
            semaphore.signal()
        }
        latency.track(drawable, target: targetTime)
        cb.present(drawable)
        frameBufferIndex = (bufferIndex + 1) % frameBuffers.count
        submittedCommandBuffer = true
        cb.commit()
        } // autoreleasepool
    }

    /// Puts a waveform's bins on the GPU once; frames after it only write uniforms.
    /// A web video's waveform has no levels of its own; they are built from its peaks.
    private func upload(_ waveform: WaveformData, device: MTLDevice) -> DrawnWaveform? {
        let fileDetail = waveform.detail
        // A file's levels are on their way: draw no waveform for the moment, not its peaks.
        if Self.waitsForLevels(waveform) { return nil }
        guard let detail = fileDetail ?? WaveformDetail(legacy: waveform), !detail.bins.isEmpty,
              let bins = detail.bins.withUnsafeBytes({ bytes in
                  device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
              }) else { return nil }
        return DrawnWaveform(
            detail: detail, bins: bins,
            hasBands: fileDetail != nil || waveform.bands.count == waveform.samples.count)
    }

    /// Draws the hot cues' numbers again when their size in pixels changes.
    private func prepareHotCueDigits(side: Int, device: MTLDevice) {
        guard side > 0, hotCueDigits?.height != side else { return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: side * HotCuePalette.slotCount, height: side, mipmapped: false)
        desc.usage = .shaderRead
        // Without it the numbers keep their last size, and are asked for again next frame.
        guard let pixels = HotCueBadge.digitAtlas(side: side), let texture = device.makeTexture(descriptor: desc)
        else { return }
        texture.replace(region: MTLRegionMake2D(0, 0, desc.width, side), mipmapLevel: 0,
                        withBytes: pixels, bytesPerRow: desc.width)
        hotCueDigits = texture
    }

    private func setupPipeline(device: MTLDevice) {
        guard let library = device.makeDefaultLibrary()
                ?? (try? device.makeDefaultLibrary(bundle: Bundle(for: WaveformMetalDriver.self))),
              let vertFn = library.makeFunction(name: "waveformVertex"),
              let fragFn = library.makeFunction(name: "waveformFragment") else { return }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertFn
        desc.fragmentFunction = fragFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else { return }

        let newFrameBuffers = (0..<Self.maxFramesInFlight).compactMap { _ -> WaveformFrameBuffers? in
            guard let uniforms = device.makeBuffer(length: MemoryLayout<WaveformUniforms>.size, options: .storageModeShared),
                  let markers = device.makeBuffer(length: maxMarkers * MemoryLayout<Float>.size, options: .storageModeShared),
                  let hotCues = device.makeBuffer(length: HotCuePalette.slotCount * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
                  let gridLines = device.makeBuffer(length: Self.maxGridLines * MemoryLayout<SIMD2<Float>>.stride,
                                                    options: .storageModeShared) else {
                return nil
            }
            return WaveformFrameBuffers(uniforms: uniforms, markers: markers, hotCues: hotCues, gridLines: gridLines)
        }
        guard newFrameBuffers.count == Self.maxFramesInFlight,
              let noBins = device.makeBuffer(length: MemoryLayout<WaveformDetail.Bin>.stride, options: .storageModeShared)
        else { return }

        self.noBins = noBins
        waveformPipeline = pipeline
        frameBuffers = newFrameBuffers
        frameBufferIndex = 0
    }

}

/// A value that eases exponentially toward a target, taken at once on the first
/// frame or after a pause in drawing. Render queue only.
struct SmoothedValue {
    private var value: Double = 0
    private var time: CFTimeInterval = 0
    private var hasValue = false

    mutating func move(toward target: Double, at now: CFTimeInterval, smoothing: Double) -> Double {
        let elapsed = now - time
        if !hasValue || elapsed > 0.5 {
            value = target
            hasValue = true
        } else if elapsed > 0 {
            value += (target - value) * (1 - exp(-elapsed / smoothing))
        }
        time = now
        return value
    }
}
