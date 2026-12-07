import AVFoundation
import CoreAudio
import XCTest

final class AudioSyncOrchestratorLifecycleTests: XCTestCase {
    private final class FakeCapture: AudioSyncMicrophoneCapturing {
        var bufferHandler: MicCaptureService.AudioBufferHandler?
        var failureHandler: MicCaptureService.CaptureFailureHandler?
        var noticeHandler: MicCaptureService.InputNoticeHandler?
        var oldBufferHandlers: [MicCaptureService.AudioBufferHandler] = []
        var oldFailureHandlers: [MicCaptureService.CaptureFailureHandler] = []
        var selectedDevice: AudioDeviceSelection?
        var starts = 0
        var stops = 0
        var isCapturing = false
        var failNextStart = false
        var activity = MicCaptureService.CaptureActivity(isRestarting: false, captureStartedHostTime: nil)

        func selectDevice(_ selection: AudioDeviceSelection) { selectedDevice = selection }
        func setAudioBufferHandler(_ handler: MicCaptureService.AudioBufferHandler?) {
            bufferHandler = handler
            if let handler { oldBufferHandlers.append(handler) }
        }
        func setCaptureFailureHandler(_ handler: MicCaptureService.CaptureFailureHandler?) {
            failureHandler = handler
            if let handler { oldFailureHandlers.append(handler) }
        }
        func setInputNoticeHandler(_ handler: MicCaptureService.InputNoticeHandler?) {
            noticeHandler = handler
        }
        func startContinuousCapture() async throws {
            starts += 1
            if failNextStart {
                failNextStart = false
                throw StartError.failed
            }
            isCapturing = true
        }
        func stopCapture() {
            stops += 1
            isCapturing = false
        }
        func captureActivity() -> MicCaptureService.CaptureActivity { activity }

        enum StartError: Error { case failed }
    }

    private final class EventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var messagesStorage: [String] = []
        let finished: XCTestExpectation
        let currentFailure: XCTestExpectation?

        init(finished: XCTestExpectation, currentFailure: XCTestExpectation? = nil) {
            self.finished = finished
            self.currentFailure = currentFailure
        }

        func consume(_ stream: AsyncStream<AudioSyncEvent>) async {
            for await event in stream {
                if case .failure(let failure) = event {
                    recordFailure(failure.message)
                }
            }
            finished.fulfill()
        }

        private func recordFailure(_ message: String) {
            lock.lock()
            messagesStorage.append(message)
            lock.unlock()
            if message == "current capture" { currentFailure?.fulfill() }
        }

        var messages: [String] {
            lock.lock()
            defer { lock.unlock() }
            return messagesStorage
        }
    }

    private final class ExtractionGate: @unchecked Sendable {
        let entered: XCTestExpectation
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?

        init(entered: XCTestExpectation) { self.entered = entered }

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                entered.fulfill()
            }
        }

        func release() {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    private func referenceURL() -> URL {
        URL(string: "vjdeck-audio://orchestrator-\(UUID().uuidString)")!
    }

    private func referenceSamples() -> [Float] {
        let rate = ShazamSignatureBuilder.sampleRate
        return (0..<Int(3 * rate)).map { index -> Float in
            let time = Double(index) / rate
            let sweepPhase: Double = 2 * Double.pi * (173 + 8 * time) * time
            let chirpPhase: Double = 2 * Double.pi * (461 + 3 * time * time) * time
            let sample: Double = 0.3 * sin(sweepPhase) + 0.2 * sin(chirpPhase)
            return Float(sample)
        }
    }

    private func audioBuffer() -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            standardFormatWithSampleRate: ShazamSignatureBuilder.sampleRate,
            channels: 1
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256)!
        buffer.frameLength = 256
        for index in 0..<256 { buffer.floatChannelData![0][index] = 0.1 }
        return buffer
    }

    func testRealOrchestratorStartStopRestartIgnoresOldCaptureCallbacks() async throws {
        let capture = FakeCapture()
        let orchestrator = AudioSyncOrchestrator(micCapture: capture)
        let url = referenceURL()
        AudioUtils.putCachedPCM(referenceSamples(), for: url)
        defer {
            orchestrator.stopListening()
            AudioUtils.clearPCMCache(for: url)
        }
        await orchestrator.prepareVideoAudio(url: url)
        orchestrator.setInputDevice(.device(uid: "usb-mic", name: "USB Mic"))
        XCTAssertEqual(capture.selectedDevice?.uid, "usb-mic")

        let first = try await orchestrator.startListening()
        let firstEnded = expectation(description: "first stream finished")
        let firstRecorder = EventRecorder(finished: firstEnded)
        let firstReader = Task { await firstRecorder.consume(first) }
        XCTAssertTrue(capture.isCapturing)
        XCTAssertNotNil(orchestrator.activitySnapshot())
        let initialAudioTime = try XCTUnwrap(orchestrator.activitySnapshot()).lastAudioHostTime
        capture.bufferHandler?(audioBuffer(), nil)
        XCTAssertGreaterThanOrEqual(
            try XCTUnwrap(orchestrator.activitySnapshot()).lastAudioHostTime,
            initialAudioTime
        )

        orchestrator.stopListening()
        await fulfillment(of: [firstEnded], timeout: 2)
        await firstReader.value
        XCTAssertNil(orchestrator.activitySnapshot())
        XCTAssertNil(capture.bufferHandler)
        XCTAssertNil(capture.failureHandler)
        XCTAssertNil(capture.noticeHandler)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual(capture.stops, 1)

        let second = try await orchestrator.startListening()
        let secondEnded = expectation(description: "second stream finished")
        let currentFailure = expectation(description: "current failure delivered")
        let secondRecorder = EventRecorder(finished: secondEnded, currentFailure: currentFailure)
        let secondReader = Task { await secondRecorder.consume(second) }
        let baseline = try XCTUnwrap(orchestrator.activitySnapshot()).lastAudioHostTime
        capture.oldBufferHandlers[0](audioBuffer(), nil)
        capture.oldFailureHandlers[0](AudioSyncFailure("old capture"))
        XCTAssertEqual(try XCTUnwrap(orchestrator.activitySnapshot()).lastAudioHostTime, baseline)
        capture.failureHandler?(AudioSyncFailure("current capture"))
        await fulfillment(of: [currentFailure], timeout: 2)
        XCTAssertEqual(firstRecorder.messages, [])
        XCTAssertEqual(secondRecorder.messages, ["current capture"])

        orchestrator.stopListening()
        await fulfillment(of: [secondEnded], timeout: 2)
        await secondReader.value
        XCTAssertEqual(capture.starts, 2)
        XCTAssertEqual(capture.stops, 2)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertNil(capture.bufferHandler)
        XCTAssertNil(capture.failureHandler)
        XCTAssertNil(orchestrator.activitySnapshot())
    }

    func testActivitySnapshotFollowsCaptureRestarts() async throws {
        let capture = FakeCapture()
        let orchestrator = AudioSyncOrchestrator(micCapture: capture)
        let url = referenceURL()
        AudioUtils.putCachedPCM(referenceSamples(), for: url)
        defer {
            orchestrator.stopListening()
            AudioUtils.clearPCMCache(for: url)
        }
        await orchestrator.prepareVideoAudio(url: url)
        _ = try await orchestrator.startListening()

        func liveness(at hostTime: TimeInterval) throws -> AudioSyncLiveness {
            try XCTUnwrap(orchestrator.activitySnapshot()).liveness(
                at: hostTime,
                audioTimeout: 2.5,
                matcherTimeout: 6,
                matcherFailureTimeout: 12,
                queryTimeout: 4
            )
        }

        let baseline = try XCTUnwrap(orchestrator.activitySnapshot())
        XCTAssertFalse(baseline.captureRestartInProgress)
        XCTAssertEqual(try liveness(at: baseline.lastAudioHostTime + 3), .audioStalled)

        // While capture restarts, neither audio nor the matcher can stall the run.
        capture.activity = .init(isRestarting: true, captureStartedHostTime: nil)
        XCTAssertTrue(try XCTUnwrap(orchestrator.activitySnapshot()).captureRestartInProgress)
        XCTAssertEqual(try liveness(at: baseline.lastAudioHostTime + 100), .healthy)

        // The restarted capture is a fresh baseline for both.
        let restartedAt = baseline.lastAudioHostTime + 50
        capture.activity = .init(isRestarting: false, captureStartedHostTime: restartedAt)
        let restarted = try XCTUnwrap(orchestrator.activitySnapshot())
        XCTAssertFalse(restarted.captureRestartInProgress)
        XCTAssertEqual(restarted.lastAudioHostTime, restartedAt)
        XCTAssertEqual(restarted.lastMatcherHostTime, restartedAt)
        XCTAssertEqual(try liveness(at: restartedAt + 2), .healthy)
        XCTAssertEqual(try liveness(at: restartedAt + 3), .audioStalled)

        // An older capture start never moves the baseline back.
        capture.activity = .init(isRestarting: false, captureStartedHostTime: baseline.lastAudioHostTime - 10)
        XCTAssertEqual(
            try XCTUnwrap(orchestrator.activitySnapshot()).lastAudioHostTime,
            baseline.lastAudioHostTime
        )
    }

    func testCaptureStartFailureCleansUpAndAllowsRestart() async throws {
        let capture = FakeCapture()
        let orchestrator = AudioSyncOrchestrator(micCapture: capture)
        let url = referenceURL()
        AudioUtils.putCachedPCM(referenceSamples(), for: url)
        defer {
            orchestrator.stopListening()
            AudioUtils.clearPCMCache(for: url)
        }
        await orchestrator.prepareVideoAudio(url: url)
        capture.failNextStart = true
        do {
            _ = try await orchestrator.startListening()
            XCTFail("Expected capture-start failure")
        } catch FakeCapture.StartError.failed {
            // The actual start error must be propagated after cleanup.
        }
        XCTAssertNil(orchestrator.activitySnapshot())
        XCTAssertNil(capture.bufferHandler)
        XCTAssertNil(capture.failureHandler)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual(capture.stops, 1)

        let stream = try await orchestrator.startListening()
        let ended = expectation(description: "restart stream finished")
        let recorder = EventRecorder(finished: ended)
        let reader = Task { await recorder.consume(stream) }
        XCTAssertNotNil(orchestrator.activitySnapshot())
        orchestrator.stopListening()
        await fulfillment(of: [ended], timeout: 2)
        await reader.value
        XCTAssertEqual(capture.starts, 2)
        XCTAssertEqual(capture.stops, 2)
        XCTAssertFalse(capture.isCapturing)
    }

    func testKeptReferenceServesStartsUntilItsReplacementIsReady() async throws {
        let capture = FakeCapture()
        let orchestrator = AudioSyncOrchestrator(micCapture: capture)
        let currentURL = referenceURL()
        let replacementURL = URL(fileURLWithPath: "/tmp/vjdeck-replacement-\(UUID().uuidString).wav")
        let samples = referenceSamples()
        let gate = ExtractionGate(entered: expectation(description: "replacement extraction entered"))
        AudioUtils.setExtractionForTesting { url, _ in
            guard url == replacementURL else { return nil }
            await gate.wait()
            return samples
        }
        defer {
            gate.release()
            orchestrator.stopListening()
            AudioUtils.setExtractionForTesting(nil)
            AudioUtils.clearPCMCache(for: currentURL)
            AudioUtils.clearPCMCache(for: replacementURL)
        }

        AudioUtils.putCachedPCM(samples, for: currentURL)
        let currentReady = await orchestrator.prepareVideoAudio(url: currentURL)
        XCTAssertTrue(currentReady)

        let replacement = Task {
            await orchestrator.prepareVideoAudio(url: replacementURL, keepingCurrentReference: true)
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        _ = try await orchestrator.startListening()
        orchestrator.stopListening()
        gate.release()
        let replacementReady = await replacement.value
        XCTAssertTrue(replacementReady)

        let missingReady = await orchestrator.prepareVideoAudio(
            url: URL(fileURLWithPath: "/nonexistent/no-audio.mov"),
            keepingCurrentReference: true
        )
        XCTAssertFalse(missingReady)
        _ = try await orchestrator.startListening()
        orchestrator.stopListening()
        XCTAssertEqual(capture.starts, 2, "both starts found a prepared reference")
    }

    func testResetInvalidatesInFlightPreparationAndRequiresFreshReference() async throws {
        let capture = FakeCapture()
        let orchestrator = AudioSyncOrchestrator(micCapture: capture)
        let staleURL = URL(fileURLWithPath: "/tmp/vjdeck-stale-\(UUID().uuidString).wav")
        let freshURL = referenceURL()
        let samples = referenceSamples()
        let gate = ExtractionGate(entered: expectation(description: "stale extraction entered"))
        AudioUtils.setExtractionForTesting { url, _ in
            guard url == staleURL else { return nil }
            await gate.wait()
            return samples
        }
        defer {
            gate.release()
            orchestrator.stopListening()
            AudioUtils.setExtractionForTesting(nil)
            AudioUtils.clearPCMCache(for: staleURL)
            AudioUtils.clearPCMCache(for: freshURL)
        }

        let preparation = Task { await orchestrator.prepareVideoAudio(url: staleURL) }
        await fulfillment(of: [gate.entered], timeout: 2)
        orchestrator.resetPreparedVideoAudio()
        gate.release()
        let staleReady = await preparation.value
        XCTAssertFalse(staleReady, "a preparation a reset overtook is not ready")
        do {
            _ = try await orchestrator.startListening()
            XCTFail("Reset must reject the stale preparation")
        } catch AudioSyncOrchestrator.SyncError.noVideoAudio {
            // The stale completion must not install a reference.
        }
        XCTAssertEqual(capture.starts, 0)

        AudioUtils.putCachedPCM(samples, for: freshURL)
        let freshReady = await orchestrator.prepareVideoAudio(url: freshURL)
        XCTAssertTrue(freshReady)
        let cachedReady = await orchestrator.prepareVideoAudio(url: freshURL)
        XCTAssertTrue(cachedReady, "the URL's reference is already prepared")
        let stream = try await orchestrator.startListening()
        let ended = expectation(description: "fresh stream finished")
        let recorder = EventRecorder(finished: ended)
        let reader = Task { await recorder.consume(stream) }
        XCTAssertEqual(capture.starts, 1)
        orchestrator.resetPreparedVideoAudio()
        await fulfillment(of: [ended], timeout: 2)
        await reader.value
        XCTAssertNil(orchestrator.activitySnapshot())
        XCTAssertFalse(capture.isCapturing)
        do {
            _ = try await orchestrator.startListening()
            XCTFail("Reset must clear the fresh reference")
        } catch AudioSyncOrchestrator.SyncError.noVideoAudio {
            // The real prepared-reference guard is exercised.
        }

        let missingReady = await orchestrator.prepareVideoAudio(
            url: URL(fileURLWithPath: "/nonexistent/no-audio.mov")
        )
        XCTAssertFalse(missingReady, "media without extractable audio is not ready")
    }
}
