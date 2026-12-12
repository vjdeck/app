import Foundation
import XCTest

enum BundledFFmpegForTests {
    static func executablePath() throws -> String {
        let productDirectory = Bundle(for: AudioExtractionLifecycleTests.self)
            .bundleURL.deletingLastPathComponent()
        let executable = productDirectory
            .appendingPathComponent("VJDeck.app/Contents/Resources/ffmpeg")
        let path = try XCTUnwrap(
            FileManager.default.isExecutableFile(atPath: executable.path) ? executable.path : nil,
            "The test scheme must build the app and its bundled FFmpeg"
        )
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-version"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let version = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(version?.hasPrefix("ffmpeg version 9.1 ") == true)
        return path
    }
}

final class AudioExtractionLifecycleTests: XCTestCase {
    private actor ExtractionGate {
        private var continuation: CheckedContinuation<[Float]?, Never>?
        private var released: [Float]??

        func wait() async -> [Float]? {
            if let released { return released }
            return await withCheckedContinuation { continuation = $0 }
        }

        func release(_ samples: [Float]?) {
            if let continuation {
                continuation.resume(returning: samples)
                self.continuation = nil
            } else {
                released = .some(samples)
            }
        }
    }

    private func chunk(_ name: String, _ payload: [UInt8]) -> [UInt8] {
        let length = UInt32(payload.count).littleEndian
        return Array(name.utf8) + withUnsafeBytes(of: length, Array.init) + payload + (payload.count.isMultiple(of: 2) ? [] : [0])
    }

    private func wav(_ samples: [Float], channels: UInt8 = 1, channelMask: UInt32? = nil, rf64: Bool = false, extraChunk: Bool = false) -> [UInt8] {
        let bytes = samples.flatMap { sample in
            withUnsafeBytes(of: sample.bitPattern.littleEndian, Array.init)
        }
        let dataSize = rf64 ? [UInt8](repeating: 255, count: 4) : withUnsafeBytes(of: UInt32(bytes.count).littleEndian, Array.init)
        let metadata = extraChunk ? chunk("JUNK", [1, 2, 3]) : []
        let byteRate = UInt32(channels) * 44_100 * 4
        var format: [UInt8] = [3, 0, channels, 0, 0x44, 0xac, 0, 0]
        format += withUnsafeBytes(of: byteRate.littleEndian, Array.init)
        format += [channels * 4, 0, 32, 0]
        if let channelMask {
            // WAVE_FORMAT_EXTENSIBLE with the IEEE Float subformat.
            format[0] = 0xfe
            format[1] = 0xff
            format += [22, 0, 32, 0]
            format += withUnsafeBytes(of: channelMask.littleEndian, Array.init)
            format += [3, 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113]
        }
        let payload = chunk("fmt ", format) + metadata + Array("data".utf8) + dataSize + bytes
        let riffSize = withUnsafeBytes(of: UInt32(payload.count + 4).littleEndian, Array.init)
        return Array((rf64 ? "RF64" : "RIFF").utf8) + riffSize + Array("WAVE".utf8) + payload
    }

    private func read(_ bytes: [UInt8]) throws -> DeckPCM {
        let pipe = Pipe()
        let writing = pipe.fileHandleForWriting
        let writer = DispatchQueue.global(qos: .userInitiated)
        writer.async {
            for offset in stride(from: 0, to: bytes.count, by: 3) {
                writing.write(Data(bytes[offset..<min(offset + 3, bytes.count)]))
            }
            try? writing.close()
        }
        defer { try? pipe.fileHandleForReading.close() }
        return try FFmpegDecoder.readWAVSamplesForTesting(from: pipe.fileHandleForReading)
    }

    func testStreamingWAVParserHandlesSmallWritesMetadataAndRF64() throws {
        let samples: [Float] = [0, 0.25, -0.5, 1]
        XCTAssertEqual(try read(wav(samples, extraChunk: true)).left, samples)
        XCTAssertEqual(try read(wav(samples, rf64: true)).left, samples)
        let stereo = try read(wav(samples, channels: 2, rf64: true, extraChunk: true))
        XCTAssertEqual(stereo.left, [0, -0.5])
        XCTAssertEqual(stereo.right, [0.25, 1])
        XCTAssertThrowsError(try read(wav([0.25], channels: 2)))
    }

    func testStreamingWAVParserRejectsTruncationAndIncompleteSamples() throws {
        XCTAssertThrowsError(try read([UInt8]("RIFF".utf8)))
        let complete = wav([0.25, -0.5])
        XCTAssertThrowsError(try read(Array(complete.dropLast())))
        var partial = wav([0.25])
        partial[partial.count - 8] = 3 // data chunk byte count, ending mid-float
        XCTAssertThrowsError(try read(Array(partial.dropLast())))
    }

    func testSyntheticPCMLeaseIsPerURLAndEvictionDoesNotLeak() async {
        let a = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        let b = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        defer {
            AudioUtils.clearPCMCache(for: a)
            AudioUtils.clearPCMCache(for: b)
        }
        AudioUtils.putCachedPCM([0.25, -0.5], for: a)
        AudioUtils.putCachedPCM([0.75], for: b)
        let cachedA = await AudioUtils.extractPCM(from: a)
        let cachedB = await AudioUtils.extractPCM(from: b)
        XCTAssertEqual(cachedA, [0.25, -0.5])
        XCTAssertEqual(cachedB, [0.75])
        AudioUtils.clearPCMCache(for: a)
        let evictedA = await AudioUtils.extractPCM(from: a)
        let retainedB = await AudioUtils.extractPCM(from: b)
        XCTAssertNil(evictedA)
        XCTAssertEqual(retainedB, [0.75])
    }

    func testAStereoDeckFoldsItsMonoWithoutReplacingItsPlanes() async throws {
        let url = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        defer { AudioUtils.clearPCMCache(for: url) }
        AudioUtils.putCachedPCM(DeckPCM(left: [0.5, 0.25], right: [0.25, -0.25]), for: url)
        for _ in 0..<2 {
            let extracted = await AudioUtils.extractPCM(from: url)
            let mono = try XCTUnwrap(extracted)
            XCTAssertEqual(mono[0], 0.75 * Float(0.5).squareRoot(), accuracy: 0.000001)
            XCTAssertEqual(mono[1], 0, accuracy: 0.000001)
            XCTAssertEqual(AudioUtils.playbackPCM(for: url)?.right, [0.25, -0.25])
        }
    }

    func testAStereoDecksWaveformReadsItsPlanesAsItsFoldedMono() throws {
        var seed: UInt32 = 7
        func noise() -> Float {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(seed) / Float(UInt32.max) * 2 - 1
        }
        let left = (0..<300_000).map { _ in noise() }
        let right = (0..<300_000).map { _ in noise() * 0.5 }
        let audio = AnalysisAudio(DeckPCM(left: left, right: right))
        let folded = audio.samples()
        XCTAssertEqual(folded[12_345], (left[12_345] + right[12_345]) * Float(0.5).squareRoot())
        let extractor = WaveformExtractor()
        let duration = Double(folded.count) / 44_100
        XCTAssertEqual(extractor.generateWaveform(from: audio, duration: duration),
                       extractor.generateWaveform(from: folded, duration: duration))
        XCTAssertEqual(extractor.generateDetail(from: audio, duration: duration)?.bins,
                       extractor.generateDetail(from: folded, duration: duration)?.bins)
    }

    func testCancellingOneSharedExtractionKeepsOtherConsumerAlive() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shared-pcm-\(UUID().uuidString).wav")
        let gate = ExtractionGate()
        AudioUtils.setExtractionForTesting { _, _ in await gate.wait() }
        defer {
            AudioUtils.clearPCMCache(for: url)
            AudioUtils.setExtractionForTesting(nil)
        }

        let first = Task { await AudioUtils.extractPCM(from: url) }
        let second = Task { await AudioUtils.extractPCM(from: url) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(500))
        while AudioUtils.inFlightConsumerCountForTesting(for: url) != 2 && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(AudioUtils.inFlightConsumerCountForTesting(for: url), 2)
        first.cancel()
        await gate.release([0.25, -0.5])
        let cancelled = await first.value
        let retained = await second.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(retained, [0.25, -0.5])
        XCTAssertEqual(AudioUtils.inFlightConsumerCountForTesting(for: url), 0)
    }

    func testRealFFmpegExtractionPopulatesAndReleasesSyntheticPCM() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("vjdeck-audio-test-\(UUID().uuidString).wav")
        try Data(wav([0, 0.25, -0.5, 1])).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: source)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: source) }
        let handle = try await FFmpegDecoder.extractAudio(from: source)
        defer { AudioUtils.clearPCMCache(for: handle) }
        XCTAssertTrue(AudioUtils.isSyntheticPCMURL(handle))
        let loaded = await AudioUtils.extractPCM(from: handle)
        let samples = try XCTUnwrap(loaded)
        let pcm = try XCTUnwrap(AudioUtils.playbackPCM(for: handle))
        XCTAssertEqual(pcm.left, samples)
        XCTAssertEqual(pcm.right, samples)
        XCTAssertEqual(samples.count, 4)
        XCTAssertEqual(samples[1], 0.25, accuracy: 0.001)
        AudioUtils.clearPCMCache(for: handle)
        let evicted = await AudioUtils.extractPCM(from: handle)
        XCTAssertNil(evicted)
    }

    func testStereoKeepsChannelsAndMatchesBothOriginalMonoDecoders() async throws {
        let values: [Float] = [0.25, 0.5, 0.75, -0.75, 0, -0.4, 0.9, 0.8]
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try Data(wav(values, channels: 2)).write(to: source)
        defer {
            try? FileManager.default.removeItem(at: source)
            AudioUtils.clearPCMCache(for: source)
            FFmpegDecoder.setExecutableForTesting(nil, for: source)
        }
        let executable = try BundledFFmpegForTests.executablePath()
        FFmpegDecoder.setExecutableForTesting(executable, for: source)
        let handle = try await FFmpegDecoder.extractAudio(from: source)
        defer { AudioUtils.clearPCMCache(for: handle) }
        let pcm = try XCTUnwrap(AudioUtils.playbackPCM(for: handle))
        XCTAssertEqual(pcm.left, [0.25, 0.75, 0, 0.9])
        XCTAssertEqual(pcm.right, [0.5, -0.75, -0.4, 0.8])

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-loglevel", "error", "-i", source.path, "-vn", "-ac", "1", "-ar", "44100",
                             "-c:a", "pcm_f32le", "-f", "wav", "-"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let old = try FFmpegDecoder.readWAVSamplesForTesting(from: pipe.fileHandleForReading).left
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let av = await AudioUtils.extractPCM(from: source)
        let derived = await AudioUtils.extractPCM(from: handle)
        let mono = try XCTUnwrap(derived)
        XCTAssertEqual(mono.count, 4)
        for reference in [old, try XCTUnwrap(av)] {
            XCTAssertEqual(reference.count, mono.count)
            for (actual, expected) in zip(mono, reference) {
                XCTAssertEqual(actual, expected, accuracy: 0.000001)
            }
        }
    }

    func testSurroundIsDownmixedToStereoByFFmpeg() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try Data(wav([0.1, 0.2, 0.3, 0.4, 0.5, 0.6], channels: 6)).write(to: source)
        defer {
            try? FileManager.default.removeItem(at: source)
            FFmpegDecoder.setExecutableForTesting(nil, for: source)
        }
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: source)
        let handle = try await FFmpegDecoder.extractAudio(from: source)
        defer { AudioUtils.clearPCMCache(for: handle) }
        let pcm = try XCTUnwrap(AudioUtils.playbackPCM(for: handle))
        XCTAssertEqual(pcm.count, 1)
        XCTAssertEqual(try XCTUnwrap(pcm.left.first), 0.6656854, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(pcm.right.first), 0.8363961, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(AnalysisAudio(pcm).samples().first), 1.062132, accuracy: 0.000001)
    }

    func testRearCenterReachesTheMonoThroughTheStereoMix() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        // Front left, right, center and rear center (4.0).
        try Data(wav([0, 0, 0, 1], channels: 4, channelMask: 0x107)).write(to: source)
        defer {
            try? FileManager.default.removeItem(at: source)
            FFmpegDecoder.setExecutableForTesting(nil, for: source)
        }
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: source)
        let handle = try await FFmpegDecoder.extractAudio(from: source)
        defer { AudioUtils.clearPCMCache(for: handle) }
        let mono = await AudioUtils.extractPCM(from: handle)
        XCTAssertEqual(try XCTUnwrap(mono?.first), 0.7071068, accuracy: 0.000001)
        let pcm = try XCTUnwrap(AudioUtils.playbackPCM(for: handle))
        XCTAssertEqual(try XCTUnwrap(pcm.left.first), 0.5, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(pcm.right.first), 0.5, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(AnalysisAudio(pcm).samples().first), 0.7071068, accuracy: 0.000001)
    }

    func testCancellingRunningFFmpegTerminatesChildPromptly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vjdeck-ffmpeg-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("ffmpeg")
        let source = directory.appendingPathComponent("input.wav")
        try Data([0]).write(to: source)
        try Data("#!/bin/sh\nexec /bin/sleep 1.5\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        FFmpegDecoder.setExecutableForTesting(script.path, for: source)
        let started = expectation(description: "FFmpeg child started")
        FFmpegDecoder.setProcessStartedHookForTesting({ started.fulfill() }, for: source)
        defer {
            FFmpegDecoder.setExecutableForTesting(nil, for: source)
            FFmpegDecoder.setProcessStartedHookForTesting(nil, for: source)
        }

        let task = Task { try await FFmpegDecoder.extractAudio(from: source) }
        await fulfillment(of: [started], timeout: 2)
        let clock = ContinuousClock()
        let cancelledAt = clock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled FFmpeg unexpectedly produced audio")
        } catch { }
        XCTAssertLessThan(cancelledAt.duration(to: clock.now), .seconds(1))
    }
}

final class WaveformExtractorBinTests: XCTestCase {
    /// The bars are laid out evenly over the duration, so together they
    /// must cover every sample, even when the count does not divide evenly.
    func testBinsCoverEverySampleUpToTheEnd() throws {
        var samples = [Float](repeating: 0, count: 10_007)
        samples[samples.count - 1] = 1
        samples[5_003] = 0.5  // the middle sample lands in the middle bar
        let waveform = try XCTUnwrap(WaveformExtractor().generateWaveform(
            from: samples, duration: Double(samples.count) / 44_100, targetSampleCount: 5
        ))
        XCTAssertEqual(waveform.samples, [0, 0, 0.5, 0, 1])
    }
}
