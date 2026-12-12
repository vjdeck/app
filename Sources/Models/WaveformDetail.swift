import Foundation

/// The deck strip's waveform: bins at a fixed hop through the audio, at several levels of detail.
/// Level 0 has a bin every `baseHop` samples (about 172 a second); each level after it merges
/// `reduction` bins of the one before, so a zoomed-out strip reads few bins per pixel.
/// A web video's waveform, which only has its fixed number of peaks, has levels without RMS.
final class WaveformDetail: Sendable {
    /// Bump whenever the analysis or the file layout changes, so cached detail
    /// written by an older version is analyzed again.
    static let formatVersion: UInt32 = 1
    static let sampleRate: Double = 44_100
    static let baseHop = 256
    static let reduction = 4
    static let levelCount = 4
    /// Seconds a bin of a file's level 0 covers.
    static let baseBinDuration = Double(baseHop) / sampleRate

    /// One bin as the shader reads it: 8 bytes.
    struct Bin: Equatable {
        /// The largest |sample|, 0…1.
        var peak: Float16
        /// 0 in a waveform without RMS.
        var rms: Float16
        /// Band levels from `BandLevel.encode`: below 250 Hz, 250 Hz–4 kHz, above 4 kHz.
        var low: UInt8
        var mid: UInt8
        var high: UInt8
        var reserved: UInt8 = 0

        static let silent = Bin(peak: 0, rms: 0, low: 0, mid: 0, high: 0)
    }

    struct Level: Equatable {
        /// Seconds each bin covers.
        let binDuration: Double
        /// The level's first bin in `bins`.
        let offset: Int
        let count: Int
    }

    /// The seconds of audio the bins span.
    let duration: Double
    let levels: [Level]
    /// Every level's bins, finest level first.
    let bins: [Bin]
    /// The loudest sample, which normalizing scales to full height.
    let peak: Float
    let hasRMS: Bool

    init(duration: Double, levels: [Level], bins: [Bin], peak: Float, hasRMS: Bool) {
        self.duration = duration
        self.levels = levels
        self.bins = bins
        self.peak = peak
        self.hasRMS = hasRMS
    }

    /// Builds the levels from per-bin values of level 0, each `binDuration` long.
    /// `meanSquares` and the band arrays hold mean squares; all arrays have the same count.
    convenience init?(duration: Double, peaks: [Float], meanSquares: [Float],
                      low: [Float], mid: [Float], high: [Float],
                      binDuration baseBinDuration: Double = baseBinDuration, hasRMS: Bool = true,
                      maxLevels: Int = levelCount) {
        let count = peaks.count
        guard count > 0, meanSquares.count == count, low.count == count,
              mid.count == count, high.count == count else { return nil }
        var levels: [Level] = []
        var bins: [Bin] = []
        bins.reserveCapacity(count + count / 3 + Self.levelCount)
        var level = (peaks: peaks, meanSquares: meanSquares, low: low, mid: mid, high: high)
        var binDuration = baseBinDuration
        for index in 0..<maxLevels {
            let levelCount = level.peaks.count
            levels.append(Level(binDuration: binDuration, offset: bins.count, count: levelCount))
            for i in 0..<levelCount {
                bins.append(Bin(
                    peak: Float16(min(level.peaks[i], 1)),
                    rms: Float16(min(level.meanSquares[i].squareRoot(), 1)),
                    low: BandLevel.encode(meanSquare: level.low[i]),
                    mid: BandLevel.encode(meanSquare: level.mid[i]),
                    high: BandLevel.encode(meanSquare: level.high[i])
                ))
            }
            guard index + 1 < maxLevels, levelCount > 1 else { break }
            level = (Self.reduced(level.peaks, by: max), Self.reduced(level.meanSquares, by: +, average: true),
                     Self.reduced(level.low, by: +, average: true), Self.reduced(level.mid, by: +, average: true),
                     Self.reduced(level.high, by: +, average: true))
            binDuration *= Double(Self.reduction)
        }
        self.init(duration: duration, levels: levels, bins: bins, peak: peaks.max() ?? 0, hasRMS: hasRMS)
    }

    /// A web video's waveform: levels of its peaks, colored by its band ratios. A short
    /// clip's peaks are dense, so a zoomed-out pixel reads a coarser level as with a file;
    /// they go on down to a bin or two, so even a clip of a second fits the widest span.
    convenience init?(legacy waveform: WaveformData) {
        let count = waveform.samples.count
        let duration = waveform.duration
        guard count > 0, duration.isFinite, duration > 0 else { return nil }
        let hasBands = waveform.bands.count == count
        let peaks = waveform.samples.map { min(abs($0), 1) }
        var low = [Float](repeating: 0, count: count)
        var mid = low, high = low
        if hasBands {
            // The ratios say which band is loudest, not how loud: scale them by the peak.
            for i in 0..<count {
                let band = waveform.bands[i]
                low[i] = (band.low * peaks[i]) * (band.low * peaks[i])
                mid[i] = (band.mid * peaks[i]) * (band.mid * peaks[i])
                high[i] = (band.high * peaks[i]) * (band.high * peaks[i])
            }
        }
        self.init(duration: duration, peaks: peaks, meanSquares: [Float](repeating: 0, count: count),
                  low: low, mid: mid, high: high, binDuration: duration / Double(count), hasRMS: false,
                  maxLevels: 8)
    }

    private static func reduced(_ values: [Float], by combine: (Float, Float) -> Float,
                                average: Bool = false) -> [Float] {
        let count = (values.count + reduction - 1) / reduction
        var result = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let start = i * reduction
            let end = min(start + reduction, values.count)
            var value = values[start]
            for j in (start + 1)..<max(end, start + 1) { value = combine(value, values[j]) }
            result[i] = average ? value / Float(end - start) : value
        }
        return result
    }

    // MARK: Level choice

    /// The level a pixel covering `secondsPerPixel` reads, the coarser one it fades
    /// into, and how far (0…1). A level is read at 1–4 bins a pixel; finer than one
    /// bin a pixel, level 0 is interpolated. Near the top of a level's range it fades
    /// into the next, so zooming never switches levels in one frame.
    struct LevelChoice: Equatable {
        let level: Int
        let next: Int
        let blend: Double
    }

    func levelChoice(secondsPerPixel: Double) -> LevelChoice {
        let last = levels.count - 1
        guard last > 0, let first = levels.first, secondsPerPixel > 0, first.binDuration > 0 else {
            return LevelChoice(level: 0, next: 0, blend: 0)
        }
        let position = log(secondsPerPixel / first.binDuration) / log(Double(Self.reduction))
        guard position > 0 else { return LevelChoice(level: 0, next: 0, blend: 0) }
        guard position < Double(last) else { return LevelChoice(level: last, next: last, blend: 0) }
        let level = Int(position)
        let fraction = position - Double(level)
        // smoothstep(0.75, 1, fraction)
        let t = min(max((fraction - 0.75) / 0.25, 0), 1)
        return LevelChoice(level: level, next: level + 1, blend: t * t * (3 - 2 * t))
    }

    // MARK: File

    private static let magic: UInt32 = 0x4457_4A56 // "VJWD"

    /// The binary cache file: a versioned header, the levels, then the bins.
    func encoded() -> Data {
        var data = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
        append(Self.magic.littleEndian)
        append(Self.formatVersion.littleEndian)
        append(duration.bitPattern.littleEndian)
        append(peak.bitPattern.littleEndian)
        append(UInt32(hasRMS ? 1 : 0).littleEndian)
        append(UInt32(levels.count).littleEndian)
        for level in levels {
            append(level.binDuration.bitPattern.littleEndian)
            append(UInt32(level.offset).littleEndian)
            append(UInt32(level.count).littleEndian)
        }
        append(UInt32(bins.count).littleEndian)
        bins.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    /// Nil for a file from another format version, or one that is cut short or inconsistent.
    static func decode(_ data: Data) -> WaveformDetail? {
        var cursor = 0
        func read<T: FixedWidthInteger>(_: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard cursor + size <= data.count else { return nil }
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { data.copyBytes(to: $0, from: (data.startIndex + cursor)..<(data.startIndex + cursor + size)) }
            cursor += size
            return T(littleEndian: value)
        }
        guard read(UInt32.self) == magic, read(UInt32.self) == formatVersion,
              let durationBits = read(UInt64.self), let peakBits = read(UInt32.self),
              let rmsFlag = read(UInt32.self), let levelCount = read(UInt32.self),
              levelCount > 0, levelCount <= Self.levelCount else { return nil }
        var levels: [Level] = []
        for _ in 0..<levelCount {
            guard let binDuration = read(UInt64.self), let offset = read(UInt32.self),
                  let count = read(UInt32.self) else { return nil }
            levels.append(Level(binDuration: Double(bitPattern: binDuration), offset: Int(offset), count: Int(count)))
        }
        guard let binCount = read(UInt32.self).map(Int.init),
              data.count - cursor == binCount * MemoryLayout<Bin>.stride else { return nil }
        let duration = Double(bitPattern: durationBits)
        // Each level's bins cover what the analysis makes them cover; anything else is damage.
        guard duration.isFinite, duration > 0,
              levels.enumerated().allSatisfy({ index, level in
                  level.binDuration == baseBinDuration * pow(Double(reduction), Double(index))
                      && level.count > 0 && level.offset + level.count <= binCount
              }) else {
            return nil
        }
        var bins = [Bin](repeating: .silent, count: binCount)
        bins.withUnsafeMutableBytes { buffer in
            data.copyBytes(to: buffer, from: (data.startIndex + cursor)..<data.endIndex)
        }
        return WaveformDetail(duration: duration, levels: levels, bins: bins,
                              peak: Float(bitPattern: peakBits), hasRMS: rmsFlag != 0)
    }
}

/// A band's mean square stored in a byte: −72 dBFS and below at 0, 0 dBFS at 255.
enum BandLevel {
    static let floorDecibels: Float = -72

    static func encode(meanSquare: Float) -> UInt8 {
        guard meanSquare > 0, meanSquare.isFinite else { return 0 }
        let decibels = 10 * log10(meanSquare)
        let level = (decibels - floorDecibels) / -floorDecibels
        return UInt8((min(max(level, 0), 1) * 255).rounded())
    }

    /// The band's RMS amplitude.
    static func amplitude(_ level: UInt8) -> Float {
        guard level > 0 else { return 0 }
        let decibels = Float(level) / 255 * -floorDecibels + floorDecibels
        return pow(10, decibels / 20)
    }
}

/// How much of the audio the deck strip shows, in seconds at 1×.
enum WaveformZoom {
    static let defaultsKey = "VJDeck.waveformZoomSeconds"
    /// The zoom before it was in seconds: the number of bars across the strip,
    /// out of 5000 for the whole track.
    static let legacyDefaultsKey = "VJDeck.waveformZoom"
    static let stops: [Double] = [2, 2.5, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30]
    static let defaultSeconds: Double = 10

    /// The stored zoom. An old bar count is read as for a four-minute track,
    /// where 200 bars showed about ten seconds.
    static func stored(in defaults: UserDefaults = .standard) -> Double {
        if let seconds = defaults.object(forKey: defaultsKey) as? Double { return nearestStop(seconds) }
        if let bars = defaults.object(forKey: legacyDefaultsKey) as? Int, bars > 0 {
            return nearestStop(Double(bars) * 240 / 5000)
        }
        return defaultSeconds
    }

    static func nearestStop(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return defaultSeconds }
        return stops.min { abs(log($0 / seconds)) < abs(log($1 / seconds)) } ?? defaultSeconds
    }

    /// The stop `steps` away; positive shows more seconds (zooms out).
    static func step(_ seconds: Double, by steps: Int) -> Double {
        let index = stops.firstIndex(of: nearestStop(seconds)) ?? 0
        return stops[min(max(index + steps, 0), stops.count - 1)]
    }

    static func label(_ seconds: Double) -> String {
        seconds == seconds.rounded() ? "\(Int(seconds))s" : String(format: "%.1fs", seconds)
    }
}

/// How the deck waveform is colored.
enum WaveformColorStyle: String, CaseIterable, Sendable {
    /// Bass, mids and highs each as their own envelope, overlaid: bass blue,
    /// mids amber, highs white. The default.
    case threeBand
    /// Bass red, mids green and highs blue: the band balance sets the hue at one
    /// perceived brightness, and loudness sets how bright it is.
    case energy
    /// The band balance straight into red, green and blue, like the look before
    /// levels. The bands are now measured as filtered power, not the loudest FFT
    /// bin, so broadband highs such as cymbals show bluer than they did.
    case classic

    static let defaultsKey = "waveformColorStyle"
    static let standard = WaveformColorStyle.threeBand

    /// The stored style, or the default when none is stored or it is unknown.
    static func stored(in defaults: UserDefaults = .standard) -> WaveformColorStyle {
        defaults.string(forKey: defaultsKey).flatMap(WaveformColorStyle.init(rawValue:)) ?? standard
    }

    var shaderValue: Int32 {
        switch self {
        case .energy: 0
        case .classic: 1
        case .threeBand: 2
        }
    }
}

/// Where the deck waveform's playhead sits across the strip.
enum WaveformPlayheadPosition: String, CaseIterable, Sendable {
    /// Toward the left, like a CDJ-3000: more of what is coming is in view. The default.
    case left
    /// In the middle, as much behind as ahead.
    case center

    static let defaultsKey = "waveformPlayheadPosition"
    static let standard = WaveformPlayheadPosition.left

    /// The stored position, or the default when none is stored or it is unknown.
    static func stored(in defaults: UserDefaults = .standard) -> WaveformPlayheadPosition {
        defaults.string(forKey: defaultsKey).flatMap(WaveformPlayheadPosition.init(rawValue:)) ?? standard
    }

    /// The playhead's distance from the strip's left edge, as a fraction of its width.
    var fraction: Double {
        switch self {
        case .left: 0.28
        case .center: 0.5
        }
    }
}
