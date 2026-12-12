import CryptoKit
import XCTest

final class WaveformDetailTests: XCTestCase {
    private func tone(_ frequency: Double, amplitude: Float = 0.5, seconds: Double = 2) -> [Float] {
        let count = Int(seconds * 44_100)
        return (0..<count).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / 44_100)) }
    }

    private func detail(_ samples: [Float]) throws -> WaveformDetail {
        try XCTUnwrap(WaveformExtractor().generateDetail(from: samples, duration: Double(samples.count) / 44_100))
    }

    func testLevelsHaveAFixedHopAndAQuarterOfTheBinsEach() throws {
        let detail = try detail(tone(1_000, seconds: 10))
        XCTAssertEqual(detail.levels.map(\.count), [1_723, 431, 108, 27], "441000 samples over a 256-sample hop")
        XCTAssertEqual(detail.levels.map(\.offset), [0, 1_723, 2_154, 2_262])
        XCTAssertEqual(detail.levels[0].binDuration, 256.0 / 44_100)
        XCTAssertEqual(detail.levels[3].binDuration, 256.0 * 64 / 44_100)
        XCTAssertEqual(detail.bins.count, 2_289)
        XCTAssertEqual(detail.duration, 10)
        XCTAssertTrue(detail.hasRMS)
    }

    func testBinsHoldThePeakAndRMS() throws {
        let detail = try detail(tone(1_000, amplitude: 0.5))
        let bin = detail.bins[100]
        XCTAssertEqual(Float(bin.peak), 0.5, accuracy: 0.002)
        XCTAssertEqual(Float(bin.rms), 0.5 / Float(2).squareRoot(), accuracy: 0.003)
        XCTAssertEqual(detail.peak, 0.5, accuracy: 0.001)
    }

    func testCoarserLevelsKeepTheLoudestPeakAndAverageThePower() throws {
        var samples = [Float](repeating: 0, count: 256 * 8)
        samples[256 * 2 + 10] = 0.9   // in level-0 bin 2
        for i in (256 * 4)..<(256 * 5) { samples[i] = 0.4 }  // all of level-0 bin 4
        let detail = try detail(samples)
        let level1 = detail.levels[1]
        XCTAssertEqual(level1.count, 2)
        let first = detail.bins[level1.offset]
        let second = detail.bins[level1.offset + 1]
        XCTAssertEqual(Float(first.peak), 0.9, accuracy: 0.001)
        XCTAssertEqual(Float(second.peak), 0.4, accuracy: 0.001)
        // One of four bins at 0.4: the mean power is 0.16 / 4.
        XCTAssertEqual(Float(second.rms), (0.16 / 4 as Float).squareRoot(), accuracy: 0.002)
    }

    func testBandsFollowWhereTheToneIs() throws {
        for (frequency, loudest) in [(60.0, 0), (1_000.0, 1), (9_000.0, 2)] {
            let bin = try detail(tone(frequency)).bins[150]
            let levels = [bin.low, bin.mid, bin.high]
            XCTAssertEqual(levels.firstIndex(of: levels.max()!), loudest, "\(frequency) Hz: \(levels)")
        }
    }

    func testBandLevelsSpanSeventyTwoDecibels() {
        XCTAssertEqual(BandLevel.encode(meanSquare: 1), 255)
        XCTAssertEqual(BandLevel.encode(meanSquare: 0), 0)
        XCTAssertEqual(BandLevel.encode(meanSquare: 1e-9), 0, "below -72 dB")
        XCTAssertEqual(BandLevel.amplitude(255), 1, accuracy: 0.0001)
        XCTAssertEqual(BandLevel.amplitude(BandLevel.encode(meanSquare: 0.01)), 0.1, accuracy: 0.004)
    }

    func testFileRoundTripsAndRejectsOtherVersionsAndShortFiles() throws {
        let detail = try detail(tone(440, seconds: 3))
        let data = detail.encoded()
        let decoded = try XCTUnwrap(WaveformDetail.decode(data))
        XCTAssertEqual(decoded.levels, detail.levels)
        XCTAssertEqual(decoded.bins, detail.bins)
        XCTAssertEqual(decoded.duration, detail.duration)
        XCTAssertEqual(decoded.peak, detail.peak)
        XCTAssertEqual(decoded.hasRMS, detail.hasRMS)

        var otherVersion = data
        otherVersion[4] &+= 1
        XCTAssertNil(WaveformDetail.decode(otherVersion), "analyzed by another version: analyze again")
        XCTAssertNil(WaveformDetail.decode(data.dropLast()))
        XCTAssertNil(WaveformDetail.decode(Data()))

        // Level 0's bin duration follows the 28-byte header.
        var damaged = data
        withUnsafeBytes(of: Double.leastNonzeroMagnitude.bitPattern.littleEndian) { damaged.replaceSubrange(28..<36, with: $0) }
        XCTAssertNil(WaveformDetail.decode(damaged), "a bin duration the analysis never writes")
    }

    func testAWebVideosPeaksAreLevelsWithoutRMS() throws {
        let waveform = WaveformData(samples: [0.5, 1, 0.25, 0], bands: [
            FrequencyBand(low: 1, mid: 0.5, high: 0), FrequencyBand(low: 0, mid: 1, high: 0),
            FrequencyBand(low: 0, mid: 0, high: 1), FrequencyBand(low: 0, mid: 0, high: 0),
        ], sampleRate: 44_100, duration: 2)
        let detail = try XCTUnwrap(WaveformDetail(legacy: waveform))
        XCTAssertEqual(detail.levels, [WaveformDetail.Level(binDuration: 0.5, offset: 0, count: 4),
                                       WaveformDetail.Level(binDuration: 2, offset: 4, count: 1)])
        XCTAssertFalse(detail.hasRMS)
        XCTAssertEqual(detail.bins.map { Float($0.peak) }, [0.5, 1, 0.25, 0, 1])
        XCTAssertGreaterThan(detail.bins[0].low, detail.bins[0].mid)
        XCTAssertEqual(detail.bins[0].high, 0)
        XCTAssertGreaterThan(detail.bins[2].high, 0)
        XCTAssertEqual(detail.peak, 1)

        // A short clip's peaks are dense: zoomed out, a pixel reads a coarser level.
        let clip = WaveformData(samples: [Float](repeating: 0.5, count: 5000), bands: [],
                                sampleRate: 44_100, duration: 10)
        let clipDetail = try XCTUnwrap(WaveformDetail(legacy: clip))
        XCTAssertEqual(clipDetail.levelChoice(secondsPerPixel: 0.036).level, 2)
        XCTAssertEqual(clipDetail.levels.last?.count, 1)
        let widest = clipDetail.levelChoice(secondsPerPixel: 30 * 4 / 400.0)
        XCTAssertLessThanOrEqual(30 * 4 / 400.0 / clipDetail.levels[widest.level].binDuration, 16,
                                 "at the widest span a pixel still reads no more bins than the shader merges")
    }

    func testAPixelReadsTheLevelWithOneToFourBinsAndFadesIntoTheNext() throws {
        let detail = try detail(tone(440, seconds: 60))
        let bin = detail.levels[0].binDuration
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: bin / 2), .init(level: 0, next: 0, blend: 0),
                       "finer than a bin a pixel: level 0, interpolated")
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: bin * 2), .init(level: 0, next: 1, blend: 0))
        let nearTop = detail.levelChoice(secondsPerPixel: bin * 3.9)
        XCTAssertEqual(nearTop.level, 0)
        XCTAssertGreaterThan(nearTop.blend, 0.8)
        let next = detail.levelChoice(secondsPerPixel: bin * 4.0001)
        XCTAssertEqual(next.level, 1)
        XCTAssertEqual(next.blend, 0, accuracy: 0.001, "the fade ends where the next level starts")
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: 100), .init(level: 3, next: 3, blend: 0))
        XCTAssertEqual(detail.levelChoice(secondsPerPixel: .infinity), .init(level: 3, next: 3, blend: 0))
    }

    func testZoomIsInSecondsAndAnOldBarCountCarriesOver() throws {
        let suiteName = "WaveformZoomTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 10)
        defaults.set(200, forKey: WaveformZoom.legacyDefaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 10, "200 bars showed about ten seconds of a 4-minute track")
        defaults.set(600, forKey: WaveformZoom.legacyDefaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 30)
        defaults.set(50, forKey: WaveformZoom.legacyDefaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 2.5)
        defaults.set(5.0, forKey: WaveformZoom.defaultsKey)
        XCTAssertEqual(WaveformZoom.stored(in: defaults), 5, "seconds win over the old bar count")

        XCTAssertEqual(WaveformZoom.step(10, by: 1), 12)
        XCTAssertEqual(WaveformZoom.step(10, by: -1), 8)
        XCTAssertEqual(WaveformZoom.step(30, by: 1), 30)
        XCTAssertEqual(WaveformZoom.step(2, by: -1), 2)
        XCTAssertEqual(WaveformZoom.label(2.5), "2.5s")
        XCTAssertEqual(WaveformZoom.label(10), "10s")
    }

    func testThreeBandIsTheDefaultColorStyleAndAChosenStyleStays() throws {
        let suiteName = "WaveformColorStyleTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .threeBand)
        defaults.set("energy", forKey: WaveformColorStyle.defaultsKey)
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .energy)
        defaults.set("classic", forKey: WaveformColorStyle.defaultsKey)
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .classic)
        defaults.set("unknown", forKey: WaveformColorStyle.defaultsKey)
        XCTAssertEqual(WaveformColorStyle.stored(in: defaults), .threeBand)

        // The shader tells the styles apart by these numbers.
        XCTAssertEqual(WaveformColorStyle.energy.shaderValue, 0)
        XCTAssertEqual(WaveformColorStyle.classic.shaderValue, 1)
        XCTAssertEqual(WaveformColorStyle.threeBand.shaderValue, 2)
    }

    func testTheLeftPlayheadIsTheDefaultAndAChosenPositionStays() throws {
        let suiteName = "WaveformPlayheadPositionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(WaveformPlayheadPosition.stored(in: defaults), .left)
        defaults.set("center", forKey: WaveformPlayheadPosition.defaultsKey)
        XCTAssertEqual(WaveformPlayheadPosition.stored(in: defaults), .center)
        defaults.set("unknown", forKey: WaveformPlayheadPosition.defaultsKey)
        XCTAssertEqual(WaveformPlayheadPosition.stored(in: defaults), .left)

        XCTAssertLessThan(WaveformPlayheadPosition.left.fraction, 0.5)
        XCTAssertEqual(WaveformPlayheadPosition.center.fraction, 0.5)
    }
}

/// A cached waveform without levels, as every track cached before them has,
/// is analyzed again on load. Its cues stay.
@MainActor
final class WaveformLevelCacheTests: XCTestCase {
    private var sourceURL: URL!
    private var audioURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("waveform-level-cache-\(UUID().uuidString).wav")
        audioURL = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
    }

    override func tearDown() async throws {
        AudioUtils.clearPCMCache(for: audioURL)
        WaveformCache.clearHotCueSessionForTesting(for: sourceURL)
        // A missing source uses the filename/size key.
        let key = SHA256.hash(data: Data("\(sourceURL.lastPathComponent)|0".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
        for suffix in [".json", ".metadata.json", ".detail"] {
            try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent(key + suffix))
        }
        try await super.tearDown()
    }

    private func waitForLevels(_ model: WaveformViewModel) async throws {
        let deadline = Date().addingTimeInterval(10)
        while model.waveformData?.detail == nil || model.isLoading {
            guard Date() < deadline else { return XCTFail("the levels never arrived") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAWaveformCachedWithoutLevelsIsAnalyzedAgainAndKeepsItsCues() async throws {
        let oldPeaks = WaveformData(samples: [0.2, 0.8], bands: [], sampleRate: 44_100, duration: 2)
        WaveformCache.saveWaveform(oldPeaks, for: sourceURL)
        WaveformCache.mutateHotCue(at: 2, mutation: .assignIfEmpty(0.5), for: sourceURL)
        WaveformCache.saveMarkers([0.25], for: sourceURL)
        XCTAssertNil(WaveformCache.loadDetail(for: sourceURL))
        let pcm = (0..<88_200).map { 0.5 * Float(sin(2 * Double.pi * 440 * Double($0) / 44_100)) }
        AudioUtils.putCachedPCM(pcm, for: audioURL)

        let model = WaveformViewModel()
        var restoredHotCues: [Double?] = []
        var restoredMarkers: [Double] = []
        model.cachedHotCuesCallback = { restoredHotCues = $0 }
        model.cachedMarkersCallback = { restoredMarkers = $0 }
        model.loadWaveform(from: audioURL, cacheKey: sourceURL)
        XCTAssertEqual(restoredHotCues.dropFirst(2).first ?? nil, 0.5, "cues come at once, before the analysis")
        XCTAssertEqual(model.waveformData?.samples.count, 2, "the cached peaks show at once")
        XCTAssertEqual(restoredMarkers, [0.25])

        try await waitForLevels(model)
        let shown = try XCTUnwrap(model.waveformData)
        XCTAssertNotNil(shown.detail)
        XCTAssertEqual(shown.samples.count, 5_000, "the cached peaks were analyzed again")
        XCTAssertNotNil(WaveformCache.loadDetail(for: sourceURL))
        XCTAssertEqual(WaveformCache.loadHotCues(for: sourceURL)[2], 0.5)
        let entry = try XCTUnwrap(WaveformCache.loadIncludingPendingMetadata(for: sourceURL).entry)
        XCTAssertEqual(entry.markers, [0.25])
        XCTAssertEqual(entry.waveform.samples.count, 5_000)

        // The levels now come from the cache: without the audio, they still load.
        AudioUtils.clearPCMCache(for: audioURL)
        let reloaded = WaveformViewModel()
        reloaded.loadWaveform(from: audioURL, cacheKey: sourceURL)
        XCTAssertEqual(reloaded.waveformData?.detailPending, true, "the peaks at once; the strip waits for the levels")
        try await waitForLevels(reloaded)
        XCTAssertEqual(reloaded.waveformData?.detailPending, false)

        // Its audio from another file a moment later: the levels it has stay.
        let levels = try XCTUnwrap(reloaded.waveformData?.detail)
        reloaded.loadWaveform(from: audioURL.appendingPathExtension("early"), cacheKey: sourceURL)
        XCTAssertTrue(reloaded.waveformData?.detail === levels)
        XCTAssertFalse(reloaded.isLoading)
    }
}
