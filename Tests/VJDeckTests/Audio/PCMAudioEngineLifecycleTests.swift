import AVFoundation
import Combine
import CoreAudio
import XCTest

/// Regression tests for vjdeck/app#12. Switching a deck's output device and
/// restarting after `AVAudioEngineConfigurationChange` used to run
/// AVAudioEngine and Core Audio calls on the main thread; with a Bluetooth
/// headset changing profile, every restart froze the UI and the video for
/// about 80 ms. Both requests arrive on the main thread in the app (the
/// deck's output controller, and the notification when it is posted there).
///
/// A fake output stands in for the engine, so these tests never open an
/// audio device. Stalls release themselves after a few seconds and every
/// wait is bounded, so a regression fails an assertion instead of hanging.
final class PCMAudioEngineLifecycleTests: XCTestCase {
    /// Main-thread time allowed for a request while Core Audio is stalled.
    private let mainThreadBudget: TimeInterval = 0.25
    /// Upper bound for every wait on background work.
    private let waitTimeout: TimeInterval = 3
    /// Tests that do not wait for a restart retry use this delay, so none
    /// comes due while they run.
    private static let lateRetryDelay: TimeInterval = 600
    /// AVAudioEngineExceptionGuard's error domain.
    private static let exceptionGuardDomain = "com.bada.VJDeck.AVAudioEngineExceptionGuard"
    private static let badDevice = OSStatus(kAudioHardwareBadDeviceError)

    private static let speakers = AudioDeviceInfo(
        id: 1, uid: "speakers", name: "Speakers", inputChannelCount: 0, outputChannelCount: 2
    )
    private static let headset = AudioDeviceInfo(
        id: 42, uid: "headset", name: "Headset", inputChannelCount: 1, outputChannelCount: 2
    )
    private static let latencies: [AudioDeviceID: Double] = [1: 0.010, 42: 0.150, 10: 0.020, 20: 0.030, 30: 0.040]

    // MARK: - Main thread stays responsive

    @MainActor
    func testDeviceSwitchDoesNotBlockMainThreadWhileCoreAudioStalls() {
        for step in [FakeOutput.Step.stop, .setDevice, .start, .latency] {
            let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: 1)
            let factory = FakeOutputFactory()
            let engine = makeLoadedEngine(factory: factory, devices: devices)
            let output = factory.output
            let controller = makeController(for: engine)
            let gate = output.stallNext(step)

            let requestTime = measureMainThreadCall {
                controller.select(.device(uid: Self.headset.uid, name: Self.headset.name))
            }
            waitUntil("\(step) stalled") { gate.isEntered }
            // While Core Audio is stuck, every call the deck makes on the
            // main thread still returns at once.
            let stalledTime = measureMainThreadCall {
                controller.select(.systemDefault)
                engine.play()
                _ = engine.currentTime
                engine.seek(to: 1)
                engine.pause()
                engine.setOutputDevice(Self.headset.id)
            }
            gate.release()

            XCTAssertLessThan(requestTime, mainThreadBudget,
                              "selecting an output held the main thread for \(Self.format(requestTime)) (\(step))")
            XCTAssertLessThan(stalledTime, mainThreadBudget,
                              "deck calls held the main thread for \(Self.format(stalledTime)) during a stalled \(step)")
            drain(engine)
            XCTAssertEqual(output.currentDevice, Self.headset.id, "\(step)")
            XCTAssertTrue(output.runningState, "\(step)")
            XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[Self.headset.id], "\(step)")
            XCTAssertEqual(output.mainThreadCalls, 0, "\(step)")
            XCTAssertEqual(devices.mainThreadCalls, 0, "\(step)")
            controller.stop()
            engine.cleanup()
            drain(engine)
        }
    }

    func testConfigurationChangeRestartDoesNotBlockMainThreadWhileStartStalls() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        // The headset reconfigured into its call profile, which plays later.
        output.setLatency(0.2, for: Self.speakers.id)
        let gate = output.stallNext(.start)

        // AVAudioEngine may post on the main thread; the worst case.
        let changeTime = measureMainThreadCall { output.postConfigurationChange() }
        waitUntil("restart stalled") { gate.isEntered }
        let stalledTime = measureMainThreadCall {
            // A change posted while the restart is in flight; the restart
            // leaves the output running.
            output.postConfigurationChange(stopsOutput: false)
            engine.play()
            _ = engine.currentTime
            engine.pause()
        }
        XCTAssertEqual(engine.outputLatencyForTesting, 0.010, "the clock keeps the old latency until the restart finishes")
        gate.release()

        XCTAssertLessThan(changeTime, mainThreadBudget,
                          "a configuration change held the main thread for \(Self.format(changeTime))")
        XCTAssertLessThan(stalledTime, mainThreadBudget,
                          "deck calls held the main thread for \(Self.format(stalledTime)) during a stalled restart")
        drain(engine)
        XCTAssertEqual(output.count(.start), 2, "load, then one restart; the later change found it running")
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, 0.2)
        XCTAssertEqual(factory.mainThreadCalls, 0)
    }

    // MARK: - Configuration changes

    func testConfigurationChangeLeavesARunningOutputAlone() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output

        output.postConfigurationChange(stopsOutput: false)
        drain(engine)

        XCTAssertEqual(output.count(.start), 1)
        XCTAssertEqual(output.count(.stop), 0)
    }

    func testBurstOfConfigurationChangesSharesOneRestart() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        // The device is still switching profile, so starts fail; one check
        // per change would retry once per change.
        output.setStartsFail(true)
        let gate = output.stallNext(.start)
        output.postConfigurationChange()
        waitUntil("restart stalled") { gate.isEntered }

        DispatchQueue.concurrentPerform(iterations: 20) { _ in
            output.postConfigurationChange()
        }
        gate.release()
        drain(engine)
        XCTAssertEqual(output.count(.start), 3, "load, the stalled restart, and one restart for the whole burst")
        XCTAssertFalse(output.runningState)

        // The device settled: the next change brings playback back.
        output.setStartsFail(false)
        output.setLatency(0.05, for: Self.speakers.id)
        output.postConfigurationChange()
        drain(engine)
        XCTAssertEqual(output.count(.start), 4)
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, 0.05)
    }

    // MARK: - Ordering

    func testNewestDeviceRequestWinsAndReplacedRequestsAreSkipped() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        let gate = output.stallNext(.setDevice)

        engine.setOutputDevice(10)
        waitUntil("switch stalled") { gate.isEntered }
        engine.setOutputDevice(20)
        engine.setOutputDevice(nil)
        // A queued switch restarts the output, so this change needs no
        // restart of its own.
        output.postConfigurationChange()
        engine.setOutputDevice(30)
        gate.release()
        drain(engine)

        XCTAssertEqual(output.deviceSets, [10, 30])
        XCTAssertEqual(output.count(.start), 2, "load and the newest request; the replaced switch did not start")
        XCTAssertEqual(output.currentDevice, 30)
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[30])
    }

    func testSwitchAlsoStartsAnOutputThatStopped() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        output.setStartsFail(true)
        output.postConfigurationChange()
        drain(engine)
        XCTAssertFalse(output.runningState)

        output.setStartsFail(false)
        engine.setOutputDevice(Self.headset.id)
        drain(engine)

        XCTAssertEqual(output.count(.stop), 0, "nothing to stop")
        XCTAssertEqual(output.currentDevice, Self.headset.id)
        XCTAssertTrue(output.runningState)
    }

    // MARK: - Teardown

    func testCleanupDuringStalledSwitchDropsQueuedWorkWithoutBlockingMainThread() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        let gate = output.stallNext(.start)
        engine.setOutputDevice(10)
        waitUntil("switch stalled") { gate.isEntered }
        engine.setOutputDevice(20)
        output.postConfigurationChange()

        let cleanupTime = measureMainThreadCall { engine.cleanup() }
        XCTAssertLessThan(cleanupTime, mainThreadBudget,
                          "cleanup() held the main thread for \(Self.format(cleanupTime)) during a stalled start")
        XCTAssertEqual(output.count(.tearDown), 0, "teardown waits for the call in flight")
        gate.release()
        drain(engine)

        XCTAssertEqual(output.deviceSets, [10], "the queued request was dropped")
        XCTAssertEqual(output.count(.start), 2, "load and the stalled switch only")
        XCTAssertEqual(output.count(.tearDown), 1)
        XCTAssertEqual(output.calls.last, .tearDown)
        XCTAssertFalse(output.runningState)

        // Late requests and changes for the torn-down output do nothing.
        let callsAfterTeardown = output.calls.count
        engine.setOutputDevice(30)
        output.postConfigurationChange()
        drain(engine)
        XCTAssertEqual(output.calls.count, callsAfterTeardown)
        XCTAssertEqual(factory.mainThreadCalls, 0)
    }

    func testReleasingTheEngineDuringStalledWorkTearsDownTheOutputOffMain() {
        let factory = FakeOutputFactory()
        var engine: PCMAudioEngine? = makeLoadedEngine(factory: factory)
        let engineIsAlive = { [weak engine] in engine != nil }
        let output = factory.output
        let gate = output.stallNext(.start)
        engine?.setOutputDevice(10)
        waitUntil("switch stalled") { gate.isEntered }
        engine?.setOutputDevice(20)

        // The switch in flight still holds the engine, so it deinits on
        // the lifecycle queue once the stall ends.
        let releaseTime = measureMainThreadCall { engine = nil }
        XCTAssertLessThan(releaseTime, mainThreadBudget)
        gate.release()

        waitUntil("output torn down") { output.count(.tearDown) == 1 }
        XCTAssertFalse(engineIsAlive())
        XCTAssertEqual(output.deviceSets, [10], "the queued request went with the engine")
        XCTAssertEqual(output.calls.last, .tearDown)
        XCTAssertEqual(factory.mainThreadCalls, 0)
    }

    func testReleasingAnIdleEngineOnTheMainThreadTearsDownOffMain() {
        let factory = FakeOutputFactory()
        var engine: PCMAudioEngine? = makeLoadedEngine(factory: factory)
        let engineIsAlive = { [weak engine] in engine != nil }
        let output = factory.output

        engine = nil

        XCTAssertFalse(engineIsAlive())
        waitUntil("output torn down") { output.count(.tearDown) == 1 }
        XCTAssertEqual(factory.mainThreadCalls, 0)
    }

    // MARK: - State after a switch

    func testSwitchUpdatesLatencyAndKeepsPlaybackGoing() {
        let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: 1)
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, devices: devices)
        let output = factory.output
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[1], "known when load returns")

        engine.play()
        _ = engine.renderOffline(frameCount: 44_100)
        let gate = output.stallNext(.setDevice)
        engine.setOutputDevice(Self.headset.id)
        waitUntil("switch stalled") { gate.isEntered }
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[1],
                       "the output has stopped; the clock keeps the old latency until the new device starts")
        gate.release()
        drain(engine)

        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[Self.headset.id])
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.offlinePositionSamples, 44_100, "the switch keeps the position")
        // Past the priming freeze, the clock shows what the new device plays.
        settle(Self.latencies[Self.headset.id]! + 0.1)
        XCTAssertEqual(engine.currentTime, 1 - Self.latencies[Self.headset.id]!, accuracy: 0.001)
        XCTAssertEqual(devices.mainThreadCalls, 0)
    }

    func testLoadAppliesTheSavedOutputAndFallsBackWhenItIsGone() {
        let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: 1, resolvesNumberedUIDs: true)
        let factory = FakeOutputFactory()
        _ = makeLoadedEngine(factory: factory, devices: devices, outputDevice: .numbered(42))
        XCTAssertEqual(factory.output.loadDeviceSets, [42])

        devices.remove(uid: FakeAudioDeviceQuery.numberedUID(42))
        let fallbackFactory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: fallbackFactory, devices: devices, outputDevice: .numbered(42))
        XCTAssertEqual(fallbackFactory.output.loadDeviceSets, [1], "a missing device starts on the system default")
        XCTAssertTrue(fallbackFactory.output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[1])
    }

    /// The deck's device is handed to a new engine again after its load, in
    /// case it changed meanwhile; each start keeps the deck silent for long.
    @MainActor
    func testANewEngineOnTheDecksDeviceIsStartedOnce() {
        let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: Self.speakers.id)
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, devices: devices)
        let output = factory.output
        let controller = makeController(for: engine)
        defer { controller.stop() }

        controller.engineCreated()
        drain(engine)
        XCTAssertEqual(output.count(.start), 1)
        XCTAssertEqual(output.count(.stop), 0)
        engine.play()
        XCTAssertFalse(output.render(frameCount: 512).isSilence, "the skipped request leaves no silence behind")

        // The user choosing the same device restarts the output there.
        controller.select(.systemDefault)
        drain(engine)
        XCTAssertEqual(output.count(.start), 2)
        XCTAssertEqual(output.deviceSets, [Self.speakers.id])
    }

    @MainActor
    func testANewEngineMovesToADeviceChosenDuringItsLoad() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output

        engine.setOutputDevice(Self.headset.id, onlyIfNeeded: true)
        drain(engine)
        XCTAssertEqual(output.deviceSets, [Self.headset.id])
        XCTAssertEqual(output.count(.start), 2)
        XCTAssertTrue(output.runningState)
    }

    func testANewEngineThatDidNotStartIsStartedOnTheSameDevice() {
        let factory = FakeOutputFactory { $0.failNextStarts(1) }
        let engine = makeLoadedEngine(factory: factory)
        XCTAssertFalse(factory.output.runningState)

        engine.setOutputDevice(nil, onlyIfNeeded: true)
        drain(engine)
        XCTAssertTrue(factory.output.runningState)
    }

    func testSwitchToTheSystemDefaultUsesTheCurrentDefaultDevice() {
        let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: 1)
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, devices: devices)
        let output = factory.output
        engine.setOutputDevice(Self.headset.id)
        drain(engine)
        // The system default changed while the deck played on the headset.
        devices.setDefaultOutputDeviceID(30)

        engine.setOutputDevice(nil)
        drain(engine)

        XCTAssertEqual(output.deviceSets, [Self.headset.id, 30])
        XCTAssertEqual(output.count(.start), 3)
        XCTAssertEqual(output.currentDevice, 30)
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[30])
    }

    // MARK: - Fallbacks

    func testSwitchFallsBackToTheSystemDefaultWhenTheDeviceCannotBeSet() {
        let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: 1)
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, devices: devices)
        let output = factory.output
        output.setDeviceStatus(Self.badDevice, for: 10)
        // Another default than the load started on shows the fallback moved it.
        devices.setDefaultOutputDeviceID(30)

        engine.setOutputDevice(10)
        drain(engine)

        XCTAssertEqual(output.deviceSets, [10, 30])
        XCTAssertEqual(output.currentDevice, 30)
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[30])
    }

    func testLoadFallsBackToTheSystemDefaultWhenTheSavedDeviceCannotBeSet() {
        let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: 30, resolvesNumberedUIDs: true)
        let factory = FakeOutputFactory { $0.setDeviceStatus(Self.badDevice, for: 42) }
        let engine = makeLoadedEngine(factory: factory, devices: devices, outputDevice: .numbered(42))
        let output = factory.output

        XCTAssertEqual(output.loadDeviceSets, [42, 30])
        XCTAssertEqual(output.count(.start), 1)
        XCTAssertEqual(output.currentDevice, 30)
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[30])
    }

    func testLoadFallsBackToTheSystemDefaultWhenTheSavedDeviceFailsToStart() {
        let devices = FakeAudioDeviceQuery(defaultOutputDeviceID: 30, resolvesNumberedUIDs: true)
        let factory = FakeOutputFactory { $0.failNextStarts(1) }
        let engine = makeLoadedEngine(factory: factory, devices: devices, outputDevice: .numbered(42))
        let output = factory.output

        XCTAssertEqual(output.loadDeviceSets, [42, 30])
        XCTAssertEqual(output.count(.start), 2)
        XCTAssertEqual(output.currentDevice, 30)
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[30])
    }

    // MARK: - Restart retries

    func testFailedRestartIsRetriedUntilTheOutputStarts() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, restartRetryDelay: 0.01)
        let output = factory.output
        // The headset is still switching profile for the first two tries.
        output.failNextStarts(2)

        engine.setOutputDevice(Self.headset.id)
        waitUntil("two retries") { output.count(.start) == 4 }
        drain(engine)

        XCTAssertEqual(output.count(.start), 4, "load, the failed switch start, and two retries")
        XCTAssertTrue(output.runningState)
        XCTAssertEqual(output.currentDevice, Self.headset.id)
        XCTAssertEqual(engine.outputLatencyForTesting, Self.latencies[Self.headset.id])
        settle(0.1)
        XCTAssertEqual(output.count(.start), 4, "no retry once the output runs")
    }

    func testRestartAfterConfigurationChangeGivesUpAfterThreeRetries() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, restartRetryDelay: 0.01)
        let output = factory.output
        output.setStartsFail(true)

        output.postConfigurationChange()
        waitUntil("retries used up") { output.count(.start) == 5 }
        settle(0.1)
        drain(engine)

        XCTAssertEqual(output.count(.start), 5, "load, the restart, and three retries")
        XCTAssertFalse(output.runningState)
    }

    func testCleanupDuringTheRetryWaitDropsTheRetry() {
        let retryDelay: TimeInterval = 0.3
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, restartRetryDelay: retryDelay)
        let output = factory.output
        output.setStartsFail(true)
        engine.setOutputDevice(10)
        waitUntil("switch start failed") { output.count(.start) == 2 }

        engine.cleanup()
        settle(retryDelay + 0.3)
        drain(engine)

        XCTAssertEqual(output.count(.start), 2, "no retry after cleanup")
        XCTAssertEqual(output.calls.last, .tearDown)
    }

    func testRetryLeavesTheStartToANewerDeviceRequest() {
        let retryDelay: TimeInterval = 0.3
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory, restartRetryDelay: retryDelay)
        let output = factory.output
        output.failNextStarts(1)
        engine.setOutputDevice(10)
        waitUntil("switch start failed") { output.count(.start) == 2 }

        // The retry comes due while this switch is stuck, so it reaches the
        // lifecycle queue ahead of the newest request.
        let gate = output.stallNext(.setDevice)
        engine.setOutputDevice(20)
        waitUntil("switch stalled") { gate.isEntered }
        settle(retryDelay + 0.3)
        engine.setOutputDevice(30)
        gate.release()
        drain(engine)

        XCTAssertEqual(output.deviceSets, [10, 20, 30])
        XCTAssertEqual(output.count(.start), 3, "load, the failed switch start, and the newest switch")
        XCTAssertEqual(output.count(.stop), 1, "only the first switch found the output running")
        XCTAssertEqual(output.currentDevice, 30)
        XCTAssertTrue(output.runningState)
    }

    // MARK: - Silence while a switch is pending

    func testRenderIsSilentWhileADeviceSwitchIsPending() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        engine.play()
        assertFadesInToLoadedSamples(output.render(frameCount: 512).samples)
        // Arms the play-start anchor again.
        engine.seek(to: 1)
        let gate = output.stallNext(.stop)

        engine.setOutputDevice(Self.headset.id)
        waitUntil("switch stalled") { gate.isEntered }
        let pending = output.render(frameCount: 512)
        XCTAssertTrue(pending.isSilence)
        XCTAssertEqual(pending.samples, [Float](repeating: 0, count: 512), "nothing plays on the old device")
        XCTAssertEqual(engine.offlinePositionSamples, 44_100, "silence does not advance the position")
        // Outlasts the new device's latency, so an anchor taken during the
        // silence would have run out by the first audible render.
        settle(Self.latencies[Self.headset.id]! + 0.05)
        XCTAssertEqual(engine.currentTime, 1, accuracy: 0.0001,
                       "the display holds at the start until audio renders, however long the switch takes")
        gate.release()
        drain(engine)

        let resumed = output.render(frameCount: 512)
        XCTAssertFalse(resumed.isSilence)
        assertFadesInToLoadedSamples(resumed.samples)
        XCTAssertEqual(engine.offlinePositionSamples, 44_100 + 512)
        XCTAssertEqual(engine.currentTime, 1, accuracy: 0.0001,
                       "the first render on the new device anchors the priming freeze")
    }

    func testReplacedDeviceRequestLeavesTheSilenceToTheNewerOne() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        engine.play()
        let firstSwitch = output.stallNext(.setDevice)
        engine.setOutputDevice(10)
        waitUntil("first switch stalled") { firstSwitch.isEntered }
        let secondSwitch = output.stallNext(.setDevice)
        engine.setOutputDevice(20)
        firstSwitch.release()
        waitUntil("second switch stalled") { secondSwitch.isEntered }

        // The replaced switch finished without starting the output, and the
        // deck stays silent until the newer one does.
        XCTAssertEqual(output.count(.start), 1)
        XCTAssertTrue(output.render(frameCount: 512).isSilence)
        XCTAssertEqual(engine.offlinePositionSamples, 0)
        secondSwitch.release()
        drain(engine)

        assertFadesInToLoadedSamples(output.render(frameCount: 512).samples)
        XCTAssertEqual(output.currentDevice, 20)
    }

    func testFinishedRequestLeavesANewerRequestsSilenceInPlace() {
        let factory = FakeOutputFactory()
        let engine = makeLoadedEngine(factory: factory)
        let output = factory.output
        engine.play()
        // The first switch has started the output and is measuring latency.
        let firstSwitch = output.stallNext(.latency)
        engine.setOutputDevice(10)
        waitUntil("first switch measuring latency") { firstSwitch.isEntered }
        let secondSwitch = output.stallNext(.setDevice)
        engine.setOutputDevice(20)

        firstSwitch.release()
        waitUntil("second switch stalled") { secondSwitch.isEntered }

        // The first request finished after the second was made; the deck
        // stays silent until the second one has started on its device.
        XCTAssertTrue(output.render(frameCount: 512).isSilence)
        XCTAssertEqual(engine.offlinePositionSamples, 0)
        secondSwitch.release()
        drain(engine)

        assertFadesInToLoadedSamples(output.render(frameCount: 512).samples)
        XCTAssertEqual(output.currentDevice, 20)
    }

    // MARK: - Levels

    /// Decks used to reach the main mixer as mono, which spread them over
    /// both channels at -3 dB each. A mono deck and a normalized peak keep
    /// that level; a stereo deck plays its channels as they are.
    func testDecksPlayAtTheLevelTheMonoMixGaveThem() {
        let spread = Float(0.5).squareRoot()
        let tone = Self.quarterLevel
        let cases: [(name: String, pcm: DeckPCM, normalize: Bool, level: Float)] = [
            ("mono", DeckPCM(mono: tone), false, 0.25 * spread),
            ("stereo", DeckPCM(left: tone, right: tone), false, 0.25),
            ("normalized mono", DeckPCM(mono: tone), true, spread),
            ("normalized stereo", DeckPCM(left: tone, right: tone), true, spread),
        ]
        for item in cases {
            let factory = FakeOutputFactory()
            let engine = makeLoadedEngine(factory: factory, samples: item.pcm, normalizeAudio: item.normalize)
            engine.play()
            let samples = factory.output.render(frameCount: 512).samples
            XCTAssertEqual(Array(samples[256...]), [Float](repeating: item.level, count: 256), item.name)
        }
    }

    // MARK: - Objective-C exceptions

    func testEngineStartExceptionIsReturnedAsAnError() {
        let engine = VJDeckRaisingAudioEngine()
        var error: NSError?

        XCTAssertFalse(VJDeckStartAudioEngine(engine, &error))

        XCTAssertEqual(error?.domain, Self.exceptionGuardDomain)
        XCTAssertEqual(error?.code, 2)
        XCTAssertEqual(error?.userInfo["exceptionName"] as? String, VJDeckRaisingAudioEngineExceptionName)
        XCTAssertEqual(error?.userInfo["exceptionReason"] as? String, VJDeckRaisingAudioEngineExceptionReason)
    }

    func testConnectExceptionIsReturnedAsAnError() {
        let engine = VJDeckRaisingAudioEngine()
        engine.raisesOnConnect = true
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let node = AVAudioSourceNode(format: format) { isSilence, _, _, _ in
            isSilence.pointee = true
            return noErr
        }
        engine.attach(node)
        var error: NSError?

        XCTAssertFalse(VJDeckConnectToMainMixer(engine, node, format, &error))

        XCTAssertEqual(error?.domain, Self.exceptionGuardDomain)
        XCTAssertEqual(error?.code, 1)
        XCTAssertEqual(error?.userInfo["exceptionName"] as? String, VJDeckRaisingAudioEngineExceptionName)
        XCTAssertEqual(error?.userInfo["exceptionReason"] as? String, VJDeckRaisingAudioEngineExceptionReason)
    }

    // MARK: - Fakes

    /// Releases its waiter once, either explicitly or after its timeout.
    final class Gate: @unchecked Sendable {
        private let group = DispatchGroup()
        private let lock = NSLock()
        private var released = false
        private var entered = false

        init() {
            group.enter()
        }

        /// libdispatch traps when a group is freed while entered.
        deinit {
            release()
        }

        /// The stalled call has begun waiting.
        var isEntered: Bool {
            lock.withLock { entered }
        }

        func wait(upTo timeout: TimeInterval) {
            lock.withLock { entered = true }
            _ = group.wait(timeout: .now() + timeout)
        }

        func release() {
            lock.lock()
            defer { lock.unlock() }
            guard !released else { return }
            released = true
            group.leave()
        }
    }

    /// A stall that nobody releases ends after this long.
    private static let stallAutoRelease: TimeInterval = 4

    /// Records what PCMAudioEngine asks of Core Audio, and on which thread.
    final class FakeOutput: PCMAudioOutput, @unchecked Sendable {
        enum Call: Equatable {
            case start
            case stop
            case setDevice(AudioDeviceID)
            case latency
            case tearDown
        }

        enum Step: Hashable {
            case start
            case stop
            case setDevice
            case latency
        }

        struct StartFailure: Error {}

        private let request: PCMAudioOutputRequest
        private let lock = NSLock()
        private var latencies: [AudioDeviceID: Double]
        private var callsStorage: [Call] = []
        private var callsDuringLoad = 0
        private var mainThreadCallsStorage = 0
        private var stalls: [Step: Gate] = [:]
        private var running = false
        private var startsFail = false
        private var startsLeftToFail = 0
        private var setDeviceStatuses: [AudioDeviceID: OSStatus] = [:]
        private var setDevicesWhileRunningStorage = 0
        /// The system default until a device is set.
        private var device: AudioDeviceID = 1

        init(request: PCMAudioOutputRequest, latencies: [AudioDeviceID: Double]) {
            self.request = request
            self.latencies = latencies
        }

        var calls: [Call] { locked { callsStorage } }
        var mainThreadCalls: Int { locked { mainThreadCallsStorage } }
        var runningState: Bool { locked { running } }
        var currentDevice: AudioDeviceID { locked { device } }
        /// `setDevice` calls made while the output ran; AVAudioEngine's
        /// output unit only takes a device while stopped.
        var setDevicesWhileRunning: Int { locked { setDevicesWhileRunningStorage } }

        /// Devices set once the engine was loaded.
        var deviceSets: [AudioDeviceID] {
            Self.deviceSets(in: calls.dropFirst(locked { callsDuringLoad }))
        }

        /// Devices set by the load.
        var loadDeviceSets: [AudioDeviceID] {
            Self.deviceSets(in: calls.prefix(locked { callsDuringLoad }))
        }

        private static func deviceSets(in calls: ArraySlice<Call>) -> [AudioDeviceID] {
            calls.compactMap {
                guard case .setDevice(let deviceID) = $0 else { return nil }
                return deviceID
            }
        }

        func loadFinished() {
            locked { callsDuringLoad = callsStorage.count }
        }

        func count(_ call: Call) -> Int {
            calls.filter { $0 == call }.count
        }

        /// The next call of `step` waits until the gate is released.
        func stallNext(_ step: Step) -> Gate {
            let gate = Gate()
            locked { stalls[step] = gate }
            return gate
        }

        /// Every start fails until this is turned off.
        func setStartsFail(_ fails: Bool) {
            locked { startsFail = fails }
        }

        /// The next `count` starts fail.
        func failNextStarts(_ count: Int) {
            locked { startsLeftToFail = count }
        }

        /// `setDevice(deviceID)` returns `status`; on failure the device
        /// stays as it was.
        func setDeviceStatus(_ status: OSStatus, for deviceID: AudioDeviceID) {
            locked { setDeviceStatuses[deviceID] = status }
        }

        func setLatency(_ latency: Double, for deviceID: AudioDeviceID) {
            locked { latencies[deviceID] = latency }
        }

        /// What AVAudioEngine does when the hardware format changes: it
        /// stops itself, then posts on the calling thread.
        func postConfigurationChange(stopsOutput: Bool = true) {
            if stopsOutput {
                locked { running = false }
            }
            request.configurationChanged()
        }

        /// Calls the render block the engine gave this output, as the render
        /// thread does.
        func render(frameCount: Int) -> (samples: [Float], isSilence: Bool) {
            // The engine never writes this value, so untouched frames show.
            var samples = [Float](repeating: -1, count: frameCount)
            var isSilence = ObjCBool(false)
            var timestamp = AudioTimeStamp()
            XCTAssertEqual(request.format.channelCount, 2)
            XCTAssertFalse(request.format.isInterleaved)
            var right = samples
            let buffers = AudioBufferList.allocate(maximumBuffers: 2)
            defer { free(buffers.unsafeMutablePointer) }
            samples.withUnsafeMutableBytes { l in
                right.withUnsafeMutableBytes { r in
                    buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(l.count), mData: l.baseAddress)
                    buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r.count), mData: r.baseAddress)
                    _ = request.render(&isSilence, &timestamp, AVAudioFrameCount(frameCount), buffers.unsafeMutablePointer)
                }
            }
            XCTAssertEqual(samples, right)
            return (samples, isSilence.boolValue)
        }

        // MARK: PCMAudioOutput

        var isRunning: Bool {
            locked {
                recordThread()
                return running
            }
        }

        func start() throws {
            perform(.start, step: .start)
            try locked {
                if startsFail { throw StartFailure() }
                if startsLeftToFail > 0 {
                    startsLeftToFail -= 1
                    throw StartFailure()
                }
                running = true
            }
        }

        func stop() {
            perform(.stop, step: .stop)
            locked { running = false }
        }

        func setDevice(_ deviceID: AudioDeviceID) -> OSStatus {
            locked {
                if running { setDevicesWhileRunningStorage += 1 }
            }
            perform(.setDevice(deviceID), step: .setDevice)
            return locked {
                let status = setDeviceStatuses[deviceID] ?? noErr
                if status == noErr { device = deviceID }
                return status
            }
        }

        func deviceLatency() -> Double {
            perform(.latency, step: .latency)
            return locked { latencies[device] ?? 0 }
        }

        func tearDown() {
            perform(.tearDown, step: nil)
            locked { running = false }
        }

        private func perform(_ call: Call, step: Step?) {
            let gate: Gate? = locked {
                recordThread()
                callsStorage.append(call)
                return step.flatMap { stalls.removeValue(forKey: $0) }
            }
            gate?.wait(upTo: PCMAudioEngineLifecycleTests.stallAutoRelease)
        }

        /// Lock held.
        private func recordThread() {
            if Thread.isMainThread { mainThreadCallsStorage += 1 }
        }

        private func locked<T>(_ body: () throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body()
        }
    }

    final class FakeOutputFactory: @unchecked Sendable {
        private let lock = NSLock()
        private let prepare: (FakeOutput) -> Void
        private var outputs: [FakeOutput] = []

        /// `prepare` sets up each output before the engine uses it.
        init(prepare: @escaping (FakeOutput) -> Void = { _ in }) {
            self.prepare = prepare
        }

        /// The output the engine created.
        var output: FakeOutput {
            lock.withLock { outputs[0] }
        }

        var mainThreadCalls: Int {
            lock.withLock { outputs.map(\.mainThreadCalls).reduce(0, +) }
        }

        var setDevicesWhileRunning: Int {
            lock.withLock { outputs.map(\.setDevicesWhileRunning).reduce(0, +) }
        }

        func make(_ request: PCMAudioOutputRequest) -> PCMAudioOutput {
            let output = FakeOutput(request: request, latencies: PCMAudioEngineLifecycleTests.latencies)
            prepare(output)
            lock.withLock { outputs.append(output) }
            return output
        }
    }

    // MARK: - Helpers

    /// Loads on a background thread, as the app's load task does.
    private func makeLoadedEngine(
        factory: FakeOutputFactory,
        devices: FakeAudioDeviceQuery = FakeAudioDeviceQuery(defaultOutputDeviceID: 1),
        outputDevice: AudioDeviceSelection = .systemDefault,
        restartRetryDelay: TimeInterval = PCMAudioEngineLifecycleTests.lateRetryDelay,
        samples: DeckPCM = DeckPCM(mono: PCMAudioEngineLifecycleTests.quarterLevel),
        normalizeAudio: Bool = false
    ) -> PCMAudioEngine {
        addTeardownBlock {
            XCTAssertEqual(factory.setDevicesWhileRunning, 0, "setDevice ran while the output was running")
        }
        let engine = PCMAudioEngine(
            makeOutput: factory.make,
            deviceDirectory: AudioDeviceDirectory(query: devices),
            restartRetryDelay: restartRetryDelay
        )
        // The loading thread lets go of the engine before it signals, so
        // the test holds the only reference afterwards.
        let box = EngineBox(engine)
        let loaded = expectation(description: "engine loaded")
        DispatchQueue.global(qos: .userInitiated).async {
            box.engine?.load(
                samples: samples,
                originalPeak: (samples.left + samples.right).map(abs).max() ?? 0,
                normalizeAudio: normalizeAudio,
                outputDevice: outputDevice
            )
            box.engine = nil
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: waitTimeout)
        factory.output.loadFinished()
        return engine
    }

    private final class EngineBox: @unchecked Sendable {
        var engine: PCMAudioEngine?

        init(_ engine: PCMAudioEngine) {
            self.engine = engine
        }
    }

    /// Routes like PlayerViewModel: the deck's output controller hands each
    /// device to the engine on the main thread.
    @MainActor
    private func makeController(for engine: PCMAudioEngine) -> DeckAudioOutputController {
        let snapshot = AudioDeviceSnapshot(devices: [Self.speakers, Self.headset], defaultOutputDeviceID: Self.speakers.id)
        return DeckAudioOutputController(
            deviceSnapshots: CurrentValueSubject<AudioDeviceSnapshot?, Never>(snapshot).eraseToAnyPublisher(),
            appDefault: CurrentValueSubject<AudioDeviceSelection, Never>(.systemDefault).eraseToAnyPublisher()
        ) { [weak engine] deviceID, onlyIfNeeded in
            engine?.setOutputDevice(deviceID, onlyIfNeeded: onlyIfNeeded)
        }
    }

    private func drain(_ engine: PCMAudioEngine, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(engine.waitForLifecycleQueueForTesting(timeout: waitTimeout),
                      "lifecycle queue did not drain", file: file, line: line)
    }

    private func measureMainThreadCall(_ call: () -> Void) -> TimeInterval {
        let start = CFAbsoluteTimeGetCurrent()
        call()
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// Spins the main run loop until `condition` holds, failing after `waitTimeout`.
    private func waitUntil(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(waitTimeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Four seconds at a quarter of full scale.
    private static let quarterLevel = [Float](repeating: 0.25, count: 44_100 * 4)

    /// What the loaded engine renders at unity rate and volume.
    private static func loadedSamples(_ count: Int) -> [Float] {
        // A mono deck plays at the -3 dB the main mixer used to spread it at.
        [Float](repeating: 0.25 * Float(0.5).squareRoot(), count: count)
    }

    /// Playback that starts, or resumes on a new device, fades in from
    /// silence within its first 256 frames.
    private func assertFadesInToLoadedSamples(_ samples: [Float], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(samples[0], 0.01, "starts from silence", file: file, line: line)
        XCTAssertEqual(Array(samples[256...]), Self.loadedSamples(samples.count - 256), file: file, line: line)
    }

    private static func format(_ seconds: TimeInterval) -> String {
        String(format: "%.2fs", seconds)
    }
}

/// vjdeck/app#18: the output latency that the video clock subtracts was
/// always divided by the deck's 44.1 kHz, though Core Audio counts it in
/// the device's own frames.
final class PCMAudioOutputLatencyTests: XCTestCase {
    private func latency(_ frames: [UInt32], deviceRate: Double?) -> Double {
        AVAudioEngineOutput.latencySeconds(frames: frames, deviceSampleRate: deviceRate, fallbackSampleRate: 44_100)
    }

    func testLatencyIsCountedInTheDevicesFrames() {
        // The MacBook speakers at 44.1 kHz: 56 + 48 + 512 + 1181 frames.
        XCTAssertEqual(latency([56, 48, 512, 1181], deviceRate: 44_100), 1797.0 / 44_100, accuracy: 1e-12)
        // An interface at 48 kHz: 512 frames are 10.7 ms, not 11.6 ms.
        XCTAssertEqual(latency([0, 0, 512, 0], deviceRate: 48_000), 512.0 / 48_000, accuracy: 1e-12)
        XCTAssertEqual(latency([24, 16, 256, 32], deviceRate: 96_000), 328.0 / 96_000, accuracy: 1e-12)
        // A Bluetooth headset in its call profile runs at 16 kHz: frames
        // that read as 120.9 ms at 44.1 kHz are 333 ms.
        let callProfile = latency([5332], deviceRate: 16_000)
        XCTAssertEqual(callProfile, 0.33325, accuracy: 1e-9)
        XCTAssertEqual(callProfile / latency([5332], deviceRate: 44_100), 44_100.0 / 16_000, accuracy: 1e-9)
    }

    func testDeckRateStandsInForAnUnusableDeviceRate() {
        for rate in [nil, 0, -48_000, .nan, .infinity] as [Double?] {
            XCTAssertEqual(latency([441], deviceRate: rate), 0.01, accuracy: 1e-12, "\(String(describing: rate))")
        }
    }

    func testReportedFramesNeverOverflow() {
        let huge = latency([.max, .max, .max, .max], deviceRate: 48_000)
        XCTAssertEqual(huge, 4 * Double(UInt32.max) / 48_000, accuracy: 1e-6)
    }
}
