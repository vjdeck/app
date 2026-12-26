import XCTest

final class PCMAudioEngineTests: XCTestCase {
    private func varispeed(_ samples: [Float], start: Double, rate: Float) -> PCMAudioEngine {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: samples)
        player.setMasterTempo(false)
        player.seek(to: start / 44_100)
        player.setRate(rate)
        player.play()
        _ = player.renderOffline(frameCount: 256) // Finish the voice fade-in.
        return player
    }

    private func referenceHermite(_ samples: [Float], at position: Double) -> Float {
        let i = Int(position)
        let t = Float(position - Double(i))
        let a = samples[max(0, i - 1)]
        let b = samples[i]
        let c = samples[min(samples.count - 1, i + 1)]
        let d = samples[min(samples.count - 1, i + 2)]
        let c1 = (c - a) * 0.5
        let c2 = a - b * 2.5 + c * 2 - d * 0.5
        let c3 = (d - a) * 0.5 + (b - c) * 1.5
        return ((c3 * t + c2) * t + c1) * t + b
    }

    func testVarispeedMatchesHermiteAcrossChunksAndPartialVectors() {
        var seed: UInt32 = 17
        let samples = (0..<16_384).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(seed) / Float(UInt32.max) * 2 - 1
        }
        for rate: Float in [0.5, 0.93, 1.07, 1.5, -1] {
            let player = varispeed(samples, start: 8_192.375, rate: rate)
            let start = player.offlinePositionSamples
            let output = player.renderOffline(frameCount: 2_051)
            for (i, sample) in output.enumerated() {
                let expected = referenceHermite(samples, at: start + Double(i) * Double(rate))
                XCTAssertEqual(sample, expected, accuracy: 0.000002, "rate \(rate), frame \(i)")
            }
        }
    }

    func testVarispeedStaysContinuousWhenNextCallbackNeedsClampedTaps() {
        let samples = (0..<1_024).map { Float(sin(Double($0) * 1.7)) }
        let player = varispeed(samples, start: 638.25, rate: 0.5)
        let start = player.offlinePositionSamples
        let interior = player.renderOffline(frameCount: 256)
        let edge = player.renderOffline(frameCount: 260)
        // Check both sides of the join and the final fractional read at 1023.75.
        for (i, sample) in (interior + edge).enumerated() {
            XCTAssertEqual(sample, referenceHermite(samples, at: start + Double(i) * 0.5), accuracy: 0.000002)
        }
    }

    func testVarispeedHighFrequencySineHasLessErrorThanLinear() {
        let omega = 2 * Double.pi * 12_000 / 44_100
        let samples = (0..<4_096).map { Float(sin(Double($0) * omega)) }
        let rate: Float = 1.07
        let player = varispeed(samples, start: 16, rate: rate)
        let start = player.offlinePositionSamples
        var cubicError = 0.0
        var linearError = 0.0
        for (i, sample) in player.renderOffline(frameCount: 2_048).enumerated() {
            let position = start + Double(i) * Double(rate)
            let index = Int(position)
            let t = position - Double(index)
            let linear = Double(samples[index]) * (1 - t) + Double(samples[index + 1]) * t
            let ideal = sin(position * omega)
            cubicError += pow(Double(sample) - ideal, 2)
            linearError += pow(linear - ideal, 2)
        }
        XCTAssertLessThan(cubicError, linearError * 0.5)
    }

    func testAVarispeedVoiceFadesOutReadingLikeItPlayed() {
        // Noise, then silence: a seek into the silence leaves only the tail
        // of the voice that was playing, which must read as it did live.
        var seed: UInt32 = 29
        let samples = (0..<16_384).map { i -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return i < 8_192 ? Float(seed) / Float(UInt32.max) * 2 - 1 : 0
        }
        let player = varispeed(samples, start: 2_000.375, rate: 1.07)
        let tailStart = player.offlinePositionSamples
        player.seek(to: 12_000.0 / 44_100)
        for (i, sample) in player.renderOffline(frameCount: 256).enumerated() {
            let fadeOut = Float(0.5 + 0.5 * cos(Double.pi * (Double(i) + 0.5) / 256))
            let expected = referenceHermite(samples, at: tailStart + Double(i) * 1.07) * fadeOut
            // The tail steps its own position, a hair off this one; linear
            // interpolation misses by well over 1e-4 on most frames.
            XCTAssertEqual(sample, expected, accuracy: 0.00002, "frame \(i)")
        }
    }

    func testOneXJustBeforeTheStartWaitsForIt() {
        let samples = [Float](repeating: 0.5, count: 4_096)
        let player = varispeed(samples, start: 400, rate: -1.3)
        _ = player.renderOffline(frameCount: 52) // Stops about 0.4 before the start.
        let resumed = player.offlinePositionSamples
        XCTAssert(resumed < 0 && resumed > -1, "resumed at \(resumed)")
        player.setRate(1)
        let output = player.renderOffline(frameCount: 4)
        XCTAssertEqual(output[0], 0)
        XCTAssertEqual(output[1], 0.5)
    }

    func testReversePlayIsSilentPastTheStart() {
        let samples = [Float](repeating: 0.5, count: 4_096)
        let player = varispeed(samples, start: 400, rate: -1.3)
        let start = player.offlinePositionSamples
        for (i, sample) in player.renderOffline(frameCount: 100).enumerated() {
            let position = start - Double(i) * 1.3
            XCTAssertEqual(sample, position < 0 ? 0 : 0.5, accuracy: 0.000002, "position \(position)")
        }
        // Back to 1x from before the start stays silent until it gets there.
        player.setRate(1)
        let resumed = player.offlinePositionSamples
        for (i, sample) in player.renderOffline(frameCount: 128).enumerated() where resumed + Double(i) < 0 {
            XCTAssertEqual(sample, 0, "position \(resumed + Double(i))")
        }
    }

    /// A pure tone's next sample follows from its last two; how far the
    /// samples stray from that shows a jump.
    private func largestBreak(_ samples: [Float], omega: Double) -> Float {
        let k = Float(2 * cos(omega))
        var largest: Float = 0
        for i in 1..<(samples.count - 1) {
            let predicted: Float = k * samples[i] - samples[i - 1]
            largest = max(largest, abs(samples[i + 1] - predicted))
        }
        return largest
    }

    func testSwitchingBetweenOneXAndVarispeedOffAWholeSampleDoesNotJump() {
        // A 3 kHz tone moves 0.21 radians in half a sample: a jump that size
        // breaks it by up to 0.1. A crossfade breaks it by under 0.003.
        let omega = 2 * Double.pi * 3_000 / 44_100
        let samples = (0..<44_100).map { 0.5 * Float(sin(Double($0) * omega)) }
        for (from, to): (Float, Float) in [(1.0075, 1), (1, 1.0075)] {
            for offset in 0..<8 {
                let player = varispeed(samples, start: 8_000.5 + Double(offset) * 7.3, rate: from)
                var output = player.renderOffline(frameCount: 256)
                let switchedAt = player.offlinePositionSamples
                player.setRate(to)
                output += player.renderOffline(frameCount: 512)
                XCTAssertLessThan(largestBreak(output, omega: omega), 0.006,
                                  "\(from)x to \(to)x at \(switchedAt)")
            }
        }
    }

    private func engine(sampleCount: Int = 1_000_000, looping: Bool = false) -> PCMAudioEngine {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: sampleCount), looping: looping)
        player.setMasterTempo(true)
        player.play()
        return player
    }

    func testSustainedMasterTempoRatesStayWithinOneInputSample() {
        for rate: Float in [0.8, 1.0, 1.01, 1.2] {
            let player = engine()
            player.setRate(rate)
            var output: [Float] = []
            for _ in 0..<1_000 {
                output = player.renderOffline(frameCount: 512)
            }
            let expected = 512_000 * Double(rate)
            XCTAssertLessThan(abs(player.offlinePositionSamples - expected), 1,
                              "rate \(rate) must not drift by a sample over 1,000 callbacks")
            XCTAssertTrue(output.contains { abs($0) > 0.05 }, "rate \(rate) produced no audio")
        }
    }

    func testStretchReentryAndPauseDiscardOldFraction() {
        let player = engine()
        player.setRate(1.01)
        for _ in 0..<3 { _ = player.renderOffline(frameCount: 128) }
        XCTAssertEqual(player.offlinePositionSamples, 387)

        player.setMasterTempo(false)
        _ = player.renderOffline(frameCount: 128)
        let normalPosition = player.offlinePositionSamples
        XCTAssertEqual(normalPosition, 387 + 128 * Double(Float(1.01)), accuracy: 0.001)

        player.setMasterTempo(true)
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, normalPosition + 129, accuracy: 0.001)

        player.pause()
        let pausedPosition = player.offlinePositionSamples
        XCTAssertFalse(player.isPlaying)
        let fadeOut = player.renderOffline(frameCount: 256)
        XCTAssertGreaterThan(fadeOut[0], 0.1, "pause fades out instead of cutting")
        XCTAssertLessThan(abs(fadeOut[255]), 0.01)
        XCTAssertTrue(player.renderOffline(frameCount: 128).allSatisfy { $0 == 0 })
        XCTAssertEqual(player.offlinePositionSamples, pausedPosition)
        player.play()
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, pausedPosition + 129, accuracy: 0.001)
    }

    func testCallbackSizeAndRateChangesCarryFractionAcrossCalls() {
        let player = engine()
        let frameCounts = [64, 127, 512, 1024, 255, 511]
        let rates: [Float] = [0.8, 1.01, 1.2, 0.93, 1.0, 1.07]
        var requestedInput = 0.0
        for callback in 0..<600 {
            let frames = frameCounts[callback % frameCounts.count]
            let rate = rates[(callback / 3) % rates.count]
            player.setRate(rate)
            let output = player.renderOffline(frameCount: frames)
            requestedInput += Double(frames) * Double(rate)
            XCTAssertEqual(output.count, frames)
            XCTAssertLessThan(abs(player.offlinePositionSamples - requestedInput), 1,
                              "callback \(callback) lost fractional input")
        }
    }

    func testSeekScratchStopLoadAndLoopResetFractionalInput() {
        let player = engine()
        player.setRate(1.01)
        for _ in 0..<3 { _ = player.renderOffline(frameCount: 128) }
        XCTAssertEqual(player.offlinePositionSamples, 387)

        let target = 5_000.0
        player.seek(to: target / 44_100)
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, target + 129, accuracy: 0.001)

        for _ in 0..<2 { _ = player.renderOffline(frameCount: 128) }
        player.startScratch(initialDisplacementSeconds: 0.02)
        _ = player.renderOffline(frameCount: 128)
        player.endScratch()
        let scratchEnd = player.offlinePositionSamples
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, scratchEnd + 129, accuracy: 0.001)

        player.stop()
        XCTAssertEqual(player.offlinePositionSamples, 0)
        player.play()
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 129)

        player.prepareOffline(samples: [Float](repeating: 0.25, count: 1_000))
        _ = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 129)

        let looped = engine(sampleCount: 258, looping: true)
        looped.setRate(1.01)
        _ = looped.renderOffline(frameCount: 256)
        XCTAssertEqual(looped.offlinePositionSamples, 0)
        _ = looped.renderOffline(frameCount: 256)
        XCTAssertEqual(looped.offlinePositionSamples, 0)
    }

    /// A start from silence keeps the attack: full level after 64 frames.
    func testPlayFromSilenceFadesInQuickly() {
        for masterTempo in [false, true] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: [Float](repeating: 0.25, count: 100_000))
            player.setMasterTempo(masterTempo)
            player.seek(to: 1)
            player.play()
            let start = player.renderOffline(frameCount: 256)
            XCTAssertLessThan(start[0], 0.001)
            XCTAssertEqual(start[32], 0.125, accuracy: 0.01)
            XCTAssertEqual(start[64], 0.25, accuracy: 0.001)
            for i in 1..<256 { XCTAssertLessThan(abs(start[i] - start[i - 1]), 0.01, "no step at frame \(i)") }
        }
    }

    /// Play right after a pause, while the old voice still fades out: the
    /// new one takes as long as it, so they do not add up past full level.
    func testPlayOverAPausesFadeOutStaysAtFullLevel() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: 100_000))
        player.setMasterTempo(false)
        player.play()
        _ = player.renderOffline(frameCount: 512)
        player.pause()
        _ = player.renderOffline(frameCount: 32)
        player.play()
        let resumed = player.renderOffline(frameCount: 512)
        XCTAssertLessThanOrEqual(resumed.max() ?? 1, 0.2501)
        XCTAssertEqual(resumed[511], 0.25)
    }

    func testNormalPlaybackReverseAndSilentTailRemainUsable() {
        let player = engine(sampleCount: 4_096)
        player.setMasterTempo(false)
        player.setRate(1.01)
        let fadeIn = player.renderOffline(frameCount: 256)
        XCTAssertLessThan(fadeIn[0], 0.01, "playback fades in from silence")
        let forward = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 384 * Double(Float(1.01)), accuracy: 0.001)
        XCTAssertEqual(forward[64], 0.25, accuracy: 0.001)

        player.seek(to: 2_000 / 44_100)
        player.setRate(-1)
        let reverse = player.renderOffline(frameCount: 128)
        XCTAssertEqual(player.offlinePositionSamples, 1_872, accuracy: 0.001)
        XCTAssertEqual(reverse[64], 0.25, accuracy: 0.001)

        player.seek(to: 5_000 / 44_100)
        player.setRate(1)
        // The reverse voice fades out over the silence past the samples.
        let pastEnd = player.renderOffline(frameCount: 256)
        XCTAssertLessThan(abs(pastEnd[255]), 0.01)
        XCTAssertTrue(player.renderOffline(frameCount: 128).allSatisfy { $0 == 0 })
        XCTAssertEqual(player.offlinePositionSamples, 5_384, accuracy: 0.001)
    }

    func testPlayableEndSilencesAudioPastTheOutPointWhileTheClockAdvances() {
        let player = engine(sampleCount: 4_096)
        player.setMasterTempo(false)
        player.setRate(1)
        player.setPlayableEnd(seconds: 1_000 / 44_100)
        player.seek(to: 644 / 44_100)
        _ = player.renderOffline(frameCount: 256)  // fades in
        let output = player.renderOffline(frameCount: 200)
        XCTAssertTrue(output[..<98].allSatisfy { abs($0 - 0.25) < 0.001 })
        XCTAssertTrue(output[102...].allSatisfy { $0 == 0 })
        XCTAssertEqual(player.offlinePositionSamples, 1_100, accuracy: 1)

        player.setPlayableEnd(seconds: nil)
        XCTAssertTrue(player.renderOffline(frameCount: 128).allSatisfy { abs($0 - 0.25) < 0.001 })
    }

    // MARK: - A track that is still being decoded

    private func decoded(_ samples: [Float], in buffer: PCMBuffer, from start: Int = 0) -> DeckPCM {
        for i in start..<samples.count { buffer.left[i] = samples[i] }
        return DeckPCM(buffer, count: samples.count)
    }

    /// The parts come in while it plays: what is heard is the whole track.
    func testATrackPlaysTheSameWhileItIsDecoded() {
        let track = sine(seconds: 2)
        for (rate, masterTempo): (Float, Bool) in [(1, false), (1.3, false), (1.3, true)] {
            let whole = PCMAudioEngine()
            whole.prepareOffline(samples: track)
            let buffer = PCMBuffer(capacity: track.count, isMono: true)
            let growing = PCMAudioEngine()
            growing.prepareOffline(samples: decoded(Array(track[..<12_000]), in: buffer))
            for player in [whole, growing] {
                player.setMasterTempo(masterTempo)
                player.setRate(rate)
                player.play()
            }
            var count = 12_000
            while whole.offlinePositionSamples < 80_000 {
                XCTAssertEqual(growing.renderOffline(frameCount: 512), whole.renderOffline(frameCount: 512))
                count = min(track.count, count + 1_500)
                growing.extendSamples(decoded(Array(track[..<count]), in: buffer, from: count - 1_500))
            }
            XCTAssertEqual(growing.offlinePositionSamples, whole.offlinePositionSamples)
        }
    }

    /// A jump past what is decoded is silent and goes on; the sound fades in there once it is.
    func testPlaybackPastTheDecodedPartFadesInWhenItIsThere() {
        let track = sine(seconds: 2)
        let step = 0.5 * 2 * Float.pi * 440 / 44_100
        for masterTempo in [false, true] {
            let buffer = PCMBuffer(capacity: track.count, isMono: true)
            let player = PCMAudioEngine()
            player.prepareOffline(samples: decoded(Array(track[..<10_000]), in: buffer))
            player.setMasterTempo(masterTempo)
            player.play()
            _ = player.renderOffline(frameCount: 512)
            player.seek(to: 1)
            _ = player.renderOffline(frameCount: 512)
            for _ in 0..<4 { XCTAssertEqual(player.renderOffline(frameCount: 512).map(abs).max()!, 0, accuracy: 0.001) }
            XCTAssertEqual(player.offlinePositionSamples, 44_100 + 5 * 512, accuracy: 1)

            player.extendSamples(decoded(track, in: buffer, from: 10_000))
            let output = player.renderOffline(frameCount: 2_048)
            XCTAssertEqual(output.map(abs).max()!, 0.5, accuracy: 0.03, "tempo \(masterTempo)")
            XCTAssertLessThan(abs(output[0]), 0.01)
            let largest = zip(output, output.dropFirst()).map { abs($0 - $1) }.max()!
            XCTAssertLessThan(largest, step * 1.3, "tempo \(masterTempo)")
            if !masterTempo { XCTAssertEqual(output[1_000], track[44_100 + 5 * 512 + 1_000], accuracy: 0.0001) }
        }
    }

    /// The timeline is dragged on ahead of the decoder: where it was is there now, but was not heard.
    func testAJumpFromSilenceToSilenceStaysSilentWhenTheFirstIsDecodedMeanwhile() {
        let track = sine(seconds: 2)
        for masterTempo in [false, true] {
            let buffer = PCMBuffer(capacity: track.count, isMono: true)
            let player = PCMAudioEngine()
            player.prepareOffline(samples: decoded(Array(track[..<10_000]), in: buffer))
            player.setMasterTempo(masterTempo)
            player.seek(to: 0.5)
            player.play()
            _ = player.renderOffline(frameCount: 512)
            player.extendSamples(decoded(Array(track[..<44_100]), in: buffer, from: 10_000))
            player.seek(to: 1.5)
            XCTAssertEqual(player.renderOffline(frameCount: 512).map(abs).max()!, 0, accuracy: 0.001, "tempo \(masterTempo)")
        }
    }

    /// Master tempo reads ahead of what is heard, there past what is decoded.
    func testMasterTempoJustBeforeTheDecodedEndHasNoGapOnceMoreIsThere() {
        let track = sine(seconds: 2)
        let step = 0.5 * 2 * Float.pi * 440 / 44_100
        for distance in [1_000, 3_000] {
            let buffer = PCMBuffer(capacity: track.count, isMono: true)
            let player = PCMAudioEngine()
            player.prepareOffline(samples: decoded(Array(track[..<44_100]), in: buffer))
            player.setMasterTempo(true)
            player.seek(to: Double(44_100 - distance) / 44_100)
            player.play()
            var output = player.renderOffline(frameCount: 512)
            player.extendSamples(decoded(track, in: buffer, from: 44_100))
            for _ in 0..<20 { output += player.renderOffline(frameCount: 512) }
            let largest = zip(output, output.dropFirst()).map { abs($0 - $1) }.max()!
            XCTAssertLessThan(largest, step * 1.5, "\(distance) before")
            for start in stride(from: 512, to: output.count, by: 512) {
                XCTAssertGreaterThan(output[start..<(start + 512)].map(abs).max()!, 0.35, "\(distance) before, at \(start)")
            }
        }
    }

    /// Decoding goes on for a moment after the deck dropped the track.
    func testACleanedUpEngineTakesNoMoreSamples() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: sine(seconds: 1))
        player.cleanup()
        player.extendSamples(DeckPCM(mono: sine(seconds: 2)))
        player.play()
        XCTAssertEqual(player.renderOffline(frameCount: 1_024).map(abs).max(), 0)
    }

    /// Heard, a normalized deck gets to its level slowly; paused, at once.
    func testTheLevelMovesSlowlyWhenThePeakIsKnownOnlyWhilePlaying() {
        let quarter = [Float](repeating: 0.25, count: 44_100 * 4)
        let level = Float(0.5).squareRoot()
        for plays in [true, false] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: quarter)
            player.setSamples(DeckPCM(mono: quarter), originalPeak: 1, normalizeAudio: true)
            player.setMasterTempo(false)
            if plays {
                player.play()
                XCTAssertEqual(player.renderOffline(frameCount: 512).last!, 0.25 * level, accuracy: 0.0001)
            }
            player.setOriginalPeak(0.25)
            if !plays { player.play() }
            // The deck may set Normalize again.
            player.setNormalize(true)
            var last = plays ? 0.25 * level : level
            var frames = 0
            if !plays { _ = player.renderOffline(frameCount: 512) }
            while frames < 44_100 * 5 / 2 {
                let value = player.renderOffline(frameCount: 512).last!
                XCTAssertGreaterThanOrEqual(value, last - 0.0001)
                XCTAssertLessThan(value, last * 1.02 + 0.0001)
                last = value
                frames += 512
                if frames == 44_032 { XCTAssertEqual(value, plays ? 0.5 * level : level, accuracy: 0.01) }
            }
            XCTAssertEqual(last, level, accuracy: 0.0001)
        }
    }

    func testStereoPlainReverseScratchAndGainRamp() {
        let pcm = DeckPCM(left: sine(seconds: 2), right: sine(seconds: 2, frequency: 870, amplitude: 0.8))
        for rate: Float in [1, 1.25, -0.75] {
            for scratch in [false, true] {
                let player = PCMAudioEngine()
                player.prepareOffline(samples: pcm)
                player.setMasterTempo(false)
                player.setRate(rate)
                player.seek(to: 1)
                // A paused render settles the new samples at unity gain, as
                // the output does before playback, so the volume below ramps.
                _ = player.renderStereoOffline(frameCount: 512)
                if scratch {
                    player.startScratch(initialDisplacementSeconds: Double(rate) * 0.05)
                } else {
                    player.play()
                }
                let start = player.offlinePositionSamples
                player.setVolume(0.5)
                let output = player.renderStereoOffline(frameCount: 512)
                for i in stride(from: 256, to: 512, by: 7) {
                    let position = start + Double(i) * Double(rate)
                    let gain = 1 - Float(i) / 1024
                    for (channel, hz, amplitude) in [(output.left, 440.0, Float(0.5)), (output.right, 870.0, 0.8)] {
                        let expected = amplitude * Float(sin(2 * .pi * hz * position / 44_100))
                        XCTAssertEqual(channel[i], expected * gain, accuracy: 0.002, "scratch=\(scratch), rate=\(rate)")
                    }
                }
            }
        }
    }

    func testStereoLoopAndDeclickKeepBothVoicesInBalance() {
        // The loop's head and tail have opposite signs and different stereo balances.
        let first = [Float](repeating: 0.25, count: 22_050)
        let second = [Float](repeating: -0.5, count: 44_100)
        let pcm = DeckPCM(left: first + second, right: first.map { -3 * $0 } + second.map { -0.25 * $0 })
        for looping in [true, false] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: pcm)
            player.setMasterTempo(false)
            if looping { player.setLoop(start: 0.1, end: 0.75) }
            player.seek(to: 0.75 - 512.0 / 44_100)
            player.play()
            _ = player.renderStereoOffline(frameCount: 512)
            if !looping { player.seek(to: 0.1) }
            let fade = player.renderStereoOffline(frameCount: 512)
            XCTAssertEqual(fade.left[0], -0.5, accuracy: 0.001)
            XCTAssertEqual(fade.right[0], 0.125, accuracy: 0.001)
            XCTAssertEqual(fade.left[128], -0.125, accuracy: 0.01)
            XCTAssertEqual(fade.right[128], -0.3125, accuracy: 0.01)
            XCTAssertEqual(fade.left[256], 0.25)
            XCTAssertEqual(fade.right[256], -0.75)
        }
    }

    func testStereoKeyLockLoopAndRenderedFadePreserveChannelFrequencies() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: DeckPCM(left: sine(seconds: 2), right: sine(seconds: 2, frequency: 880)))
        player.setMasterTempo(true)
        player.setRate(1.2)
        player.setLoop(start: 0.25, end: 0.75)
        player.seek(to: 0.7)
        player.play()
        var left = [Float](), right = [Float]()
        for _ in 0..<16 {
            let block = player.renderStereoOffline(frameCount: 512)
            left += block.left
            right += block.right
        }
        XCTAssertLessThan(player.offlinePositionSamples, 0.5 * 44_100)
        for (samples, hz) in [(left, 440.0), (right, 880.0)] {
            let crossings = zip(samples, samples.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
            XCTAssertEqual(Double(crossings) * 44_100 / Double(samples.count), hz, accuracy: 12)
            XCTAssertLessThan(largestStep(samples), 0.1)
        }
        player.pause()
        let fade = player.renderStereoOffline(frameCount: 512)
        for (channel, previous) in [(fade.left, left), (fade.right, right)] {
            XCTAssertLessThan(abs(channel[0] - previous.last!), 0.1)
            XCTAssertGreaterThan(channel.prefix(128).map(abs).max()!, 0.2)
            XCTAssertTrue(channel.suffix(256).allSatisfy { $0 == 0 })
        }
    }

    func testMonoPlaysIdenticallyOnBothChannels() {
        for keyLock in [false, true] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: sine(seconds: 1))
            player.setMasterTempo(keyLock)
            player.setRate(1.15)
            player.play()
            let block = player.renderStereoOffline(frameCount: 1024)
            XCTAssertGreaterThan(block.left.map(abs).max()!, 0.2)
            XCTAssertLessThan(zip(block.left, block.right).map { abs($0 - $1) }.max()!, 0.00001)
        }
    }

    // MARK: - Seams

    private func sine(seconds: Double, frequency: Double = 440, amplitude: Float = 0.5) -> [Float] {
        (0..<Int(seconds * 44_100)).map { amplitude * Float(sin(2 * .pi * frequency * Double($0) / 44_100)) }
    }

    private func render(_ player: PCMAudioEngine, frames: Int, buffer: Int = 512) -> [Float] {
        var output: [Float] = []
        while output.count < frames {
            output += player.renderOffline(frameCount: min(buffer, frames - output.count))
        }
        return output
    }

    /// The largest change between neighbouring samples. A 0.5 amplitude
    /// 440 Hz sine changes by at most 0.031; a cut can change by 1.
    private func largestStep<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    /// The longest run of samples quieter than `level`.
    private func longestRun<C: Collection>(below level: Float, in samples: C) -> Int where C.Element == Float {
        var longest = 0, run = 0
        for sample in samples {
            if abs(sample) < level { run += 1; longest = max(longest, run) } else { run = 0 }
        }
        return longest
    }

    func testLoopRunsFromItsEndIntoItsStartWithoutAGapOrAStep() {
        for masterTempo in [false, true] {
            // 0.45 s holds whole cycles, so the seam is in phase; 0.4011 s ends half a cycle off.
            for end in [0.55, 0.5011] {
                let player = PCMAudioEngine()
                player.prepareOffline(samples: sine(seconds: 1))
                player.setMasterTempo(masterTempo)
                player.setLoop(start: 0.1, end: end)
                player.seek(to: end - 0.05)
                player.play()
                let output = render(player, frames: 8_820)
                let settled = output[2_048...]
                print(String(format: "[Seam] mt=%@ end=%.4f step=%.4f quiet=%d pos=%.4f",
                             masterTempo ? "on" : "off", end, largestStep(settled),
                             longestRun(below: 0.001, in: settled), player.offlinePositionSamples / 44_100))
                XCTAssertLessThanOrEqual(longestRun(below: 0.001, in: settled), 2, "gap at the seam")
                XCTAssertLessThan(largestStep(settled), 0.045, "step at the seam")
                let position = player.offlinePositionSamples / 44_100
                XCTAssertTrue(position > 0.1 && position < 0.3, "playback wrapped to the loop's start")
            }
        }
    }

    func testJumpsStopsAndVolumeMovesNeverStepTheWaveform() {
        for masterTempo in [false, true] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: sine(seconds: 2))
            player.setMasterTempo(masterTempo)
            player.play()
            var output = render(player, frames: 4_096)
            player.seek(to: 1.0011)
            output += render(player, frames: 4_096)
            player.setVolume(0.2)
            output += render(player, frames: 1_024)
            player.setVolume(1)
            output += render(player, frames: 2_048)
            player.pause()
            output += render(player, frames: 1_024)
            player.play()
            output += render(player, frames: 2_048)
            player.setMasterTempo(!masterTempo)
            output += render(player, frames: 2_048)
            print(String(format: "[Steps] mt=%@ step=%.4f", masterTempo ? "on" : "off", largestStep(output)))
            XCTAssertLessThan(largestStep(output), 0.045)
        }
    }

    /// Plays from 1.0 s in a 0.1–1.6 s loop with 1 s of output latency,
    /// rendering past the wrap at once: the render is at 0.2 s while the
    /// output, a second behind, plays 0.7 s. The long latency keeps a busy
    /// machine from reaching the wrap's audible time before the checks.
    private func engineJustPastAWrap() -> PCMAudioEngine {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: sine(seconds: 2))
        player.setMasterTempo(false)
        player.setOutputLatencyForTesting(1)
        player.setLoop(start: 0.1, end: 1.6)
        player.seek(to: 1.0)
        player.play()
        _ = render(player, frames: 512)
        Thread.sleep(forTimeInterval: 1.05)  // past the start-up freeze
        _ = render(player, frames: Int(0.7 * 44_100) - 512)
        return player
    }

    /// How far a pause or a scratch started right after `render` lands from
    /// the render's own position: it keeps the display, which runs from the
    /// start of the render's last buffer to a few ms past its end.
    private let shownSlack = 512.0 / 44_100

    func testClockFollowsTheLoopEndUntilTheWrapIsHeard() {
        let player = engineJustPastAWrap()
        XCTAssertEqual(player.offlinePositionSamples / 44_100, 0.2, accuracy: 0.001)
        XCTAssertEqual(player.currentTime, 0.7, accuracy: 0.001)
        XCTAssertFalse(player.takeLoopWrap(), "the wrap is not heard yet")

        Thread.sleep(forTimeInterval: 1.05)
        XCTAssertEqual(player.currentTime, 0.1, accuracy: 0.001)
        XCTAssertTrue(player.takeLoopWrap())
        XCTAssertFalse(player.takeLoopWrap(), "each wrap is reported once")
    }

    func testPausingBeforeTheWrapIsHeardPlaysTheLoopEndAgain() {
        let player = engineJustPastAWrap()
        player.pause()
        XCTAssertEqual(player.currentTime, 0.7, accuracy: shownSlack)
        XCTAssertFalse(player.takeLoopWrap())

        player.play()
        _ = render(player, frames: 44_100)
        XCTAssertEqual(player.offlinePositionSamples / 44_100, 0.2, accuracy: shownSlack, "wrapped again")
    }

    func testScratchStartsWhereTheAudioIsHeardBeforeAWrapIsHeard() {
        let player = engineJustPastAWrap()
        player.startScratch()
        XCTAssertEqual(player.currentTime, 0.7, accuracy: shownSlack)
        player.endScratch()
        XCTAssertEqual(player.offlinePositionSamples / 44_100, 0.7, accuracy: shownSlack, "not the render's 0.2")
        XCTAssertFalse(player.takeLoopWrap())
    }

    func testPausingAfterTheWrapIsHeardLeavesNoWrapToFollow() {
        let player = engineJustPastAWrap()
        Thread.sleep(forTimeInterval: 1.05)
        player.pause()
        // The player restarts decoding at the paused position.
        XCTAssertEqual(player.currentTime, 0.1, accuracy: 0.001)
        XCTAssertFalse(player.hasPendingLoopWrap)
        XCTAssertFalse(player.takeLoopWrap())
    }

    func testMasterTempoLoopTurnedOffAfterItsInputWrappedPlaysOnWithTheClock() {
        // A ramp tells which part of the source plays; master tempo at 1x passes it through.
        let count = 2 * 44_100
        let player = PCMAudioEngine()
        player.prepareOffline(samples: (0..<count).map { Float($0) / Float(count) })
        player.setMasterTempo(true)
        player.setLoop(start: 0.1, end: 0.6)
        player.seek(to: 0.5)
        player.play()
        // Signalsmith's input runs 0.14 s ahead, so it has wrapped 0.05 s before the end.
        _ = render(player, frames: Int(0.05 * 44_100))
        XCTAssertEqual(player.offlinePositionSamples / 44_100, 0.55, accuracy: 0.001)
        player.clearLoop()
        let output = render(player, frames: Int(0.3 * 44_100))
        XCTAssertEqual(player.offlinePositionSamples / 44_100, 0.85, accuracy: 0.001)
        XCTAssertEqual(Double(output.last!) * 2, 0.85, accuracy: 0.03, "plays past the old end, not the loop's start")
    }

    func testALoopEndMovedBeforeThePlayheadGoesToTheLoopStart() {
        for masterTempo in [false, true] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: sine(seconds: 2))
            player.setMasterTempo(masterTempo)
            player.setLoop(start: 0.1, end: 1.6)
            player.seek(to: 1.0)
            player.play()
            _ = render(player, frames: 2_048)
            // The out point moves 0.25 s behind the playhead, as the video's
            // loop goes to the start, not 0.25 s into the loop.
            player.setLoop(start: 0.1, end: 0.8)
            _ = render(player, frames: 1_024)
            XCTAssertEqual(player.offlinePositionSamples / 44_100, 0.1, accuracy: 0.03, "master tempo \(masterTempo)")
        }
    }

    func testALoopShorterThanTheLatencyReportsEachWrapWhenItIsHeard() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: sine(seconds: 1))
        player.setMasterTempo(false)
        player.setOutputLatencyForTesting(0.2)
        player.setLoop(start: 0.1, end: 0.15)
        player.seek(to: 0.1)
        player.play()
        // Callbacks at the output's pace: a wrap every 50 ms, each heard 200 ms
        // later, while four more are on the way.
        let period = 512 / 44_100.0
        var reports = 0
        for _ in 0..<70 {
            _ = player.renderOffline(frameCount: 512)
            if player.takeLoopWrap() { reports += 1 }
            Thread.sleep(forTimeInterval: period)
        }
        // About 0.6 s of heard wraps: 12 at this pace, fewer when sleeps run long.
        XCTAssertGreaterThanOrEqual(reports, 6, "a report must not take the wraps not heard yet")
    }

    func testMasterTempoStartsAndRestartsWithoutAJumpOffOneX() {
        // Where Signalsmith's first block lands depends on the start, so try several.
        for rate: Float in [1.1, 0.9] {
            for k in 0..<6 {
                let offset = Double(k) * 0.00137
                let player = PCMAudioEngine()
                player.prepareOffline(samples: sine(seconds: 2))
                player.setMasterTempo(true)
                player.setRate(rate)
                player.seek(to: 0.1 + offset)
                player.play()
                var output = render(player, frames: 4_096)
                // A seek while playing, a render, then the play that follows it.
                player.seek(to: 1.0011 + offset)
                output += player.renderOffline(frameCount: 128)
                player.play()
                output += render(player, frames: 4_096)
                // Off 1x Signalsmith bends a sine's slope a little past 0.031;
                // a cut or a misplaced block steps 0.1 or more.
                XCTAssertLessThan(largestStep(output), 0.06, "rate \(rate), start \(k)")
            }
        }
    }

    func testMasterTempoStartsAtTheCueAndTheClockFollowsRateChanges() {
        // A 1 kHz burst, Hann-windowed over 4 ms, centred at 1.0 s.
        var samples = [Float](repeating: 0, count: 88_200)
        let half = 88
        for i in -half...half {
            let window = 0.5 + 0.5 * cos(Double.pi * Double(i) / Double(half))
            samples[44_100 + i] = Float(window * sin(2 * Double.pi * 1000 * Double(i) / 44_100))
        }
        /// The output frame at the burst's energy centre.
        func burstFrame(_ output: [Float]) -> Double {
            var weighted = 0.0, total = 0.0
            for (frame, value) in output.enumerated() {
                weighted += Double(value * value) * Double(frame)
                total += Double(value * value)
            }
            return weighted / total
        }

        for rate: Float in [1.0, 1.2] {
            let player = PCMAudioEngine()
            player.prepareOffline(samples: samples)
            player.setMasterTempo(true)
            player.setRate(rate)
            player.seek(to: 0.99)
            player.play()
            let output = render(player, frames: 4_096)
            XCTAssertEqual(burstFrame(output), 441 / Double(rate), accuracy: 3,
                           "rate \(rate) plays from the cue, not from before it")
        }

        // Primed at 1x, then sped up: the output trails the input further,
        // and the clock follows the output.
        let player = PCMAudioEngine()
        player.prepareOffline(samples: samples)
        player.setMasterTempo(true)
        player.seek(to: 0.5)
        player.play()
        var output = render(player, frames: 4_096)
        player.setRate(1.2)
        var times: [Double] = []
        while output.count < 44_100 {
            output += player.renderOffline(frameCount: 64)
            times.append(player.currentTime)
        }
        let centre = burstFrame(output)
        let buffer = Int((centre - 4_096) / 64)
        let framesAfterCentre = Double(4_096 + 64 * (buffer + 1)) - centre
        XCTAssertEqual(times[buffer], 1.0 + framesAfterCentre * 1.2 / 44_100, accuracy: 0.002)
    }

    // MARK: Display clock

    private let sampleRate = 44_100.0

    /// An engine playing without master tempo, so the offline clock has no latency to freeze for.
    private func plainEngine() -> PCMAudioEngine {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: 1_000_000))
        player.setMasterTempo(false)
        player.play()
        return player
    }

    func testARateChangeBendsTheClockInsteadOfJumping() {
        let player = plainEngine()
        player.setOutputLatencyForTesting(0.05)
        player.seek(to: 1)
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.06)  // past the start-up freeze
        _ = player.renderOffline(frameCount: 512)

        var last = player.currentTime
        player.setRate(1.5)
        XCTAssertEqual(player.currentTime, last, accuracy: 1e-9, "nothing at the new rate is heard yet")

        // The 50 ms (2205 samples) already waiting in the output plays out at
        // 1x, a little over four buffers, then 1.5x is heard.
        var steps: [Double] = []
        for _ in 0..<10 {
            _ = player.renderOffline(frameCount: 512)
            let now = player.currentTime
            steps.append((now - last) * sampleRate)
            last = now
        }
        for step in steps.prefix(4) { XCTAssertEqual(step, 512, accuracy: 1e-3) }
        XCTAssertEqual(steps[4], 768 - 0.5 * (2205 - 2048), accuracy: 1e-3)
        for step in steps.suffix(5) { XCTAssertEqual(step, 768, accuracy: 1e-3) }
    }

    func testAMasterTempoRateChangeBendsTheClockInsteadOfJumping() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: 441_000))
        player.setMasterTempo(true)
        player.setOutputLatencyForTesting(0.05)
        player.seek(to: 1)
        player.play()
        _ = render(player, frames: 4_096)
        Thread.sleep(forTimeInterval: 0.06)  // past the start-up freeze
        _ = render(player, frames: 4_096)

        var last = player.currentTime
        player.setRate(1.2)
        XCTAssertEqual(player.currentTime, last, accuracy: 1e-9, "nothing at the new rate is heard yet")

        // The output latency and master tempo's own (6174 samples, twelve
        // buffers) play out at 1x, then 1.2x is heard. The input is read in
        // whole samples, so a step can be one off.
        var steps: [Double] = []
        for _ in 0..<24 {
            _ = player.renderOffline(frameCount: 512)
            let now = player.currentTime
            steps.append((now - last) * sampleRate)
            last = now
        }
        for step in steps.prefix(12) { XCTAssertEqual(step, 512, accuracy: 1) }
        for step in steps.suffix(10) { XCTAssertEqual(step, 614.4, accuracy: 1) }
    }

    func testTheWaveformTempoFollowsTheDeckTempoAsItIsHeardButNotANudge() {
        let player = plainEngine()
        player.setOutputLatencyForTesting(0.05)
        player.seek(to: 1)
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.06)  // past the start-up freeze
        // Frames are asked for as the last render starts, so the test's own
        // pace does not move the scale along.
        var lastRenderStart = CACurrentMediaTime()
        func render(_ count: Int) {
            for _ in 0..<count {
                lastRenderStart = CACurrentMediaTime()
                _ = player.renderOffline(frameCount: 512)
            }
        }
        func tempo(deck: Double) -> Double {
            player.displayState(at: lastRenderStart, deckTempo: deck).tempo
        }
        render(1)
        XCTAssertEqual(tempo(deck: 1), 1)

        // A nudge plays faster but leaves the deck's tempo, and so the scale.
        player.setRate(1.2)
        render(10)
        XCTAssertEqual(tempo(deck: 1), 1)
        player.setRate(1)
        render(10)

        // The fader moves to 1.5x: the scale follows once that is heard, over
        // the 50 ms (2205 samples) the output holds.
        player.setRate(1.5)
        XCTAssertEqual(tempo(deck: 1.5), 1, "nothing at the new rate is heard yet")
        render(2)
        XCTAssertEqual(tempo(deck: 1.5), 1 + 0.5 * 512 / 2205, accuracy: 1e-9)
        render(4)
        XCTAssertEqual(tempo(deck: 1.5), 1.5)

        // Paused, a fader move shows at once.
        player.pause()
        XCTAssertEqual(tempo(deck: 0.9), 0.9)
    }

    func testARateSetBeforeTheFirstRenderAfterASeekIsHeardAtOnce() {
        let player = plainEngine()
        player.setOutputLatencyForTesting(0.05)
        player.seek(to: 1)
        // Auto Sync seeks and sets its rate in one go: no audio at the old rate is rendered.
        player.setRate(1.5)
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.06)  // past the start-up freeze
        _ = player.renderOffline(frameCount: 512)

        var last = player.currentTime
        for _ in 0..<6 {
            _ = player.renderOffline(frameCount: 512)
            let now = player.currentTime
            XCTAssertEqual((now - last) * sampleRate, 768, accuracy: 1e-3)
            last = now
        }
    }

    func testTheWaveformHoldsAtTheOutPointWhileTheClockRunsPastIt() {
        let player = engine(sampleCount: 4_096)
        player.setMasterTempo(false)
        player.setRate(1)
        player.setPlayableEnd(seconds: 1_000 / 44_100)
        player.setDisplayEnd(seconds: 1_000 / 44_100)
        player.seek(to: 644 / 44_100)
        _ = player.renderOffline(frameCount: 256)
        _ = player.renderOffline(frameCount: 200)
        XCTAssertEqual(player.offlinePositionSamples, 1_100, accuracy: 1)

        let shown = player.displayState(at: CACurrentMediaTime() + 0.05, deckTempo: 1).seconds
        XCTAssertEqual(shown, 1_000 / 44_100, accuracy: 1 / 44_100)
    }

    func testTheWaveformMovesOnThroughSilencePastTheAudiosEnd() {
        let player = engine(sampleCount: 4_096)
        player.setMasterTempo(false)
        player.setRate(1)
        player.seek(to: 3_840 / 44_100)
        _ = player.renderOffline(frameCount: 256)
        _ = player.renderOffline(frameCount: 512)
        XCTAssertEqual(player.offlinePositionSamples, 4_608, accuracy: 1)

        // The video runs longer than its audio: the deck's end lies past the samples.
        player.setDisplayEnd(seconds: 8_192 / 44_100)
        let shown = player.displayState(at: CACurrentMediaTime() + 0.05, deckTempo: 1).seconds
        XCTAssertGreaterThan(shown, 4_096 / 44_100)
    }

    func testTheWaveformHoldsAtTheMediasEndWithoutAnOutPoint() {
        let player = engine(sampleCount: 4_096)
        player.setMasterTempo(false)
        player.setRate(1)
        player.setDisplayEnd(seconds: 4_096 / 44_100)
        player.seek(to: 3_840 / 44_100)
        _ = player.renderOffline(frameCount: 256)
        _ = player.renderOffline(frameCount: 512)

        let shown = player.displayState(at: CACurrentMediaTime() + 0.05, deckTempo: 1).seconds
        XCTAssertEqual(shown, 4_096 / 44_100, accuracy: 1 / 44_100)
    }

    func testTheWaveformAppearsAtTheDeckTempoInsteadOfStretchingToIt() {
        let player = plainEngine()
        player.setOutputLatencyForTesting(0.05)
        player.setRate(1.5)
        player.seek(to: 1)
        _ = player.renderOffline(frameCount: 512)
        let renderStart = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        // The first frame on this engine, while it already plays at the deck's 1.5x.
        XCTAssertEqual(player.displayState(at: renderStart, deckTempo: 1.5).tempo, 1.5)
    }

    func testDisplayTimeCarriesOnFromTheLastRenderAtItsSpeed() {
        let player = plainEngine()
        player.setRate(1.5)
        _ = player.renderOffline(frameCount: 512)
        // At the moment a render starts, the display is where that render began.
        let secondRenderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let secondStart = 512 * 1.5 / sampleRate
        XCTAssertEqual(player.displayTime(at: secondRenderTime), secondStart, accuracy: 1e-9)
        // The render moved 768 source samples; currentTime already shows its end.
        XCTAssertEqual(player.currentTime, 2 * secondStart, accuracy: 1e-9)

        // Between renders it moves at the playback rate.
        let now = CACurrentMediaTime()
        let a = player.displayTime(at: now)
        let b = player.displayTime(at: now + 0.004)
        XCTAssertEqual(b - a, 0.004 * 1.5, accuracy: 1e-9)
        XCTAssertGreaterThan(a, secondStart)

        // A late callback holds it a little past one buffer instead of running on.
        let held = player.displayTime(at: now + 10)
        XCTAssertEqual(held, secondStart + (512 / sampleRate + 0.05) * 1.5, accuracy: 1e-9)
    }

    func testALeadShowsWhereTheAudioIsWhenTheFrameReachesTheScreen() {
        let player = plainEngine()
        player.setRate(1.5)
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let start = 512 * 1.5 / sampleRate
        // Aimed 10 ms after the render, shown 60 ms after that: further past the render than a
        // frame without a lead is carried.
        let shown = player.displayState(at: renderTime + 0.01, lead: 0.06, deckTempo: 1.5).seconds
        XCTAssertEqual(shown, start + 0.07 * 1.5, accuracy: 0.005)
        let held = player.displayTime(at: renderTime + 0.07)
        XCTAssertEqual(held, start + (512 / sampleRate + 0.05) * 1.5, accuracy: 0.005)
    }

    func testANegativeLeadShowsWhereTheAudioWasBeforeTheLastRender() {
        let player = plainEngine()
        player.setRate(1.5)
        player.seek(to: 1)
        _ = player.renderOffline(frameCount: 512)
        // Well past the play press, so the frame asked for is not before it.
        Thread.sleep(forTimeInterval: 0.05)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let start = 1 + 512 * 1.5 / sampleRate
        // A negative fine offset larger than the measured delay: the frame shows what was heard
        // 25 ms before the last render, not that render's start held.
        let shown = player.displayState(at: renderTime + 0.005, lead: -0.03, deckTempo: 1.5).seconds
        XCTAssertEqual(shown, start - 0.025 * 1.5, accuracy: 0.005)
        XCTAssertEqual(player.playingVideoFrameTime(at: renderTime + 0.005, lead: -0.03) ?? 0,
                       start - 0.025 * 1.5, accuracy: 0.005)
    }

    func testAPauseKeepsThePositionTheLeadShowed() throws {
        let player = plainEngine()
        player.setRate(1.5)
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        // A frame aimed 8 ms after the render, shown 40 ms after that.
        let shown = player.displayState(at: renderTime + 0.008, lead: 0.04, deckTempo: 1.5).seconds
        player.pause()
        guard CACurrentMediaTime() - renderTime < 0.008 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertGreaterThan(shown, 512 * 1.5 / sampleRate + 0.04 * 1.5)
        XCTAssertEqual(player.currentTime, shown, accuracy: 1e-9, "the waveform does not step back by the lead")
        XCTAssertEqual(player.displayState(at: renderTime + 0.025, lead: 0.04, deckTempo: 1.5).seconds, shown,
                       accuracy: 1e-9)
    }

    func testAPauseKeepsThePositionANegativeLeadShowed() throws {
        let player = plainEngine()
        player.setRate(1.5)
        player.seek(to: 1)
        _ = player.renderOffline(frameCount: 512)
        // Well past the play press, so the frame asked for is not before it.
        Thread.sleep(forTimeInterval: 0.05)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let shown = player.displayState(at: renderTime + 0.008, lead: -0.03, deckTempo: 1.5).seconds
        player.pause()
        guard CACurrentMediaTime() - renderTime < 0.008 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertLessThan(shown, 1 + 512 * 1.5 / sampleRate)
        XCTAssertEqual(player.currentTime, shown, accuracy: 1e-9)
    }

    func testAPauseCarriedAcrossALoopsEndIsInALaterPass() throws {
        for (lead, later) in [(0.04, true), (0.005, false)] {
            let player = plainEngine()
            player.setLoop(start: 0, end: 1)
            player.seek(to: 0.95)
            _ = player.renderOffline(frameCount: 512)
            let renderTime = CACurrentMediaTime()
            _ = player.renderOffline(frameCount: 512)
            // About 23 ms before the loop's end: a 40 ms lead carries the waveform into the next pass.
            let shown = player.displayState(at: renderTime + 0.008, lead: lead, deckTempo: 1).seconds
            player.pause()
            guard CACurrentMediaTime() - renderTime < 0.008 else { throw XCTSkip("the machine was too busy to time this") }
            XCTAssertEqual(player.currentTime, shown, accuracy: 1e-9)
            XCTAssertEqual(shown < 0.5, later)
            XCTAssertEqual(player.pausedInALaterLoopPass, later, "lead \(lead)")
            player.play()
            XCTAssertFalse(player.pausedInALaterLoopPass)
        }
    }

    func testAPauseWithoutALoopIsNeverInALaterPass() throws {
        let player = plainEngine()
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        _ = player.displayState(at: renderTime + 0.008, lead: 0.04, deckTempo: 1)
        player.pause()
        XCTAssertFalse(player.pausedInALaterLoopPass)
    }

    func testAPauseBehindTheVsyncMidLoopIsInTheSamePass() throws {
        let player = plainEngine()
        player.setLoop(start: 0, end: 1)
        player.seek(to: 0.5)
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.05)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        // A negative fine offset: the waveform shows a time before now, mid-loop.
        _ = player.displayState(at: renderTime + 0.008, lead: -0.03, deckTempo: 1)
        player.pause()
        XCTAssertFalse(player.pausedInALaterLoopPass)
    }

    func testAPausePastARenderedWrapIsInALaterPassEvenWithTheLoopTurnedOff() throws {
        let player = plainEngine()
        player.setLoop(start: 0, end: 1)
        player.seek(to: 0.995)
        // This render crosses the loop's end; nothing has taken the wrap yet.
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        player.clearLoop()
        let shown = player.displayState(at: renderTime + 0.008, lead: 0.04, deckTempo: 1).seconds
        player.pause()
        guard CACurrentMediaTime() - renderTime < 0.008 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertLessThan(shown, 0.5)
        XCTAssertTrue(player.pausedInALaterLoopPass)
    }

    func testAReversePauseKeepsNoLead() throws {
        let player = plainEngine()
        player.seek(to: 1)
        player.setRate(-1)
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        // Carried back by the lead, the hold could land before the in point.
        let shown = player.displayState(at: renderTime + 0.008, lead: 0.04, deckTempo: 1).seconds
        player.pause()
        guard CACurrentMediaTime() - renderTime < 0.008 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertGreaterThan(player.currentTime, shown + 0.03)
    }

    func testAPauseKeepsNoLeadAfterTheWaveformStopsDrawing() throws {
        let player = plainEngine()
        _ = player.displayState(at: CACurrentMediaTime(), lead: 0.04, deckTempo: 1)
        // The waveform was hidden; the deck plays on.
        Thread.sleep(forTimeInterval: 0.6)
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let heard = player.videoFrameTime(at: CACurrentMediaTime())  // leaves the waveform's lead alone
        player.pause()
        let elapsed = CACurrentMediaTime() - renderTime
        guard elapsed < 0.008 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertGreaterThanOrEqual(player.currentTime, heard - 1e-9)
        XCTAssertLessThan(player.currentTime, heard + 0.01, "a stale lead is not kept")
    }

    func testAScratchWhilePlayingStartsWhereTheLeadShowed() throws {
        let player = plainEngine()
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let shown = player.displayState(at: renderTime + 0.008, lead: 0.04, deckTempo: 1).seconds
        let start = player.startScratch()
        guard CACurrentMediaTime() - renderTime < 0.008 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertEqual(start, shown, accuracy: 1e-9, "touching the waveform does not step it back by the lead")
        XCTAssertEqual(player.displayTime(at: renderTime + 0.02), shown, accuracy: 1e-9)
        player.endScratch()
    }

    func testDisplayTimeFollowsCurrentTimeWhenNothingIsMoving() {
        let player = plainEngine()
        _ = player.renderOffline(frameCount: 512)
        let later = CACurrentMediaTime() + 0.01

        player.pause()
        XCTAssertEqual(player.displayTime(at: later), player.currentTime, accuracy: 1e-9)

        player.play()
        player.seek(to: 2)
        // No render since the seek: the display waits at the target.
        XCTAssertEqual(player.displayTime(at: later), 2, accuracy: 1e-9)
        XCTAssertEqual(player.currentTime, 2, accuracy: 1e-9)
        _ = player.renderOffline(frameCount: 512)
        XCTAssertEqual(player.displayTime(at: 0), 2, accuracy: 1e-9, "before the render: still the target")

        player.startScratch()
        player.updateScratch(seconds: 3)
        XCTAssertEqual(player.displayTime(at: later + 1), 3, accuracy: 1e-9)
        player.endScratch()
    }

    func testDisplayTimeKeepsThePostPlayFreezeAndItsLatency() {
        let player = plainEngine()
        player.setOutputLatencyForTesting(0.1)
        _ = player.renderOffline(frameCount: 512)
        let renderedAt = CACurrentMediaTime()
        // Inside the freeze after play the display holds at the start.
        XCTAssertEqual(player.displayTime(at: renderedAt), 0, accuracy: 1e-9)
        XCTAssertEqual(player.currentTime, 0, accuracy: 1e-9)
        // After it, the last render's start carried on (up to its limit),
        // less the latency.
        for _ in 0..<9 { _ = player.renderOffline(frameCount: 512) }
        let expected = (4_608 + 512) / sampleRate + 0.05 - 0.1
        XCTAssertEqual(player.displayTime(at: renderedAt + 10), expected, accuracy: 1e-9)
    }

    func testVideoFramesMoveEveryRefreshWithoutChangingWhatAPauseKeeps() throws {
        let player = plainEngine()
        _ = player.renderOffline(frameCount: 512)
        _ = player.renderOffline(frameCount: 512)
        let renderedAt = CACurrentMediaTime()

        // A video frame sits where the waveform would for the same refresh,
        // and the next one a whole refresh later, not a callback's worth.
        let refresh = 1.0 / 60
        let first = player.videoFrameTime(at: renderedAt + 0.001)
        let next = player.videoFrameTime(at: renderedAt + 0.001 + refresh)
        // A video frame drawn after the waveform's does not become the
        // position a pause keeps.
        let shown = player.displayTime(at: renderedAt + 0.02)
        let videoShown = player.videoFrameTime(at: renderedAt + 0.045)
        player.pause()
        // Past one buffer since the render, callbacks count as stalled and
        // both clocks stop at the render's end instead.
        guard CACurrentMediaTime() - renderedAt < 0.01 else { throw XCTSkip("the machine was too busy to time this") }

        XCTAssertEqual(next - first, refresh, accuracy: 1e-9)
        XCTAssertEqual(shown - first, 0.019, accuracy: 1e-9)
        XCTAssertEqual(videoShown - shown, 0.025, accuracy: 1e-9)
        XCTAssertEqual(player.currentTime, shown, accuracy: 1e-9)
    }

    func testAVideoFrameWaitsAtTheRenderedEndWhileCallbacksAreLate() {
        let player = plainEngine()
        _ = player.renderOffline(frameCount: 512)
        _ = player.renderOffline(frameCount: 512)
        let renderedEnd = player.currentTime
        // The next callback is overdue, as during a device switch.
        Thread.sleep(forTimeInterval: 0.03)
        let next = CACurrentMediaTime() + 0.01
        XCTAssertEqual(player.videoFrameTime(at: next), renderedEnd, accuracy: 1e-9,
                       "a frame past the rendered audio could stop the deck at an out point it has not reached")
        XCTAssertGreaterThan(player.displayTime(at: next), renderedEnd, "the waveform still runs on a little")
    }

    func testAVideoFrameShownWellAfterItsVsyncIsCarriedThatFar() throws {
        let player = plainEngine()
        player.setRate(1.5)
        _ = player.renderOffline(frameCount: 512)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let start = 512 * 1.5 / sampleRate
        // A window's frame drawn for when it reaches the screen: further past the render than a
        // frame for the coming vsync is carried.
        let shown = player.videoFrameTime(at: renderTime + 0.07)
        guard CACurrentMediaTime() - renderTime < 0.01 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertEqual(shown, start + 0.07 * 1.5, accuracy: 0.005)
    }

    func testAVideoFrameForATimeBeforeTheLastRenderIsCarriedBack() throws {
        let player = plainEngine()
        player.setRate(1.5)
        player.seek(to: 1)
        _ = player.renderOffline(frameCount: 512)
        // Well past the play press, so the frame asked for is not before it.
        Thread.sleep(forTimeInterval: 0.05)
        let renderTime = CACurrentMediaTime()
        _ = player.renderOffline(frameCount: 512)
        let start = 1 + 512 * 1.5 / sampleRate
        // A negative fine offset larger than the measured delay asks for what was heard before it.
        let shown = player.videoFrameTime(at: renderTime - 0.02)
        guard CACurrentMediaTime() - renderTime < 0.01 else { throw XCTSkip("the machine was too busy to time this") }
        XCTAssertEqual(shown, start - 0.02 * 1.5, accuracy: 0.005)
    }

    func testPauseKeepsThePositionTheWaveformShows() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: 44_100))
        player.setMasterTempo(false)
        player.setOutputLatencyForTesting(0.05)
        player.seek(to: 0.3)
        player.play()
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.06)  // past the start-up freeze
        _ = player.renderOffline(frameCount: 512)

        // Bounded by the display read before and the time passed since, not
        // a fixed tolerance a busy machine could exceed.
        let rendered = player.currentTime
        let before = CACurrentMediaTime()
        let shown = player.displayTime(at: before)
        player.pause()
        let elapsed = CACurrentMediaTime() - before
        let paused = player.currentTime
        XCTAssertGreaterThanOrEqual(paused, min(shown, rendered) - 1e-9)
        XCTAssertLessThanOrEqual(paused, shown + elapsed + 1e-9, "pausing does not move the waveform on by a buffer")
    }

    func testPauseAfterCallbacksStallHoldsAtTheRenderedEnd() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: 44_100))
        player.setMasterTempo(false)
        player.setOutputLatencyForTesting(0.05)
        player.seek(to: 0.3)
        player.play()
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.06)  // past the start-up freeze
        _ = player.renderOffline(frameCount: 512)
        let rendered = player.currentTime

        // No callback comes, as during a device switch.
        Thread.sleep(forTimeInterval: 0.03)
        XCTAssertGreaterThan(player.displayTime(at: CACurrentMediaTime()), rendered + 0.01, "the display runs on a little")
        player.pause()
        XCTAssertEqual(player.currentTime, rendered, accuracy: 1e-9, "nothing past the last render is kept")
    }

    func testScratchStartsWhereTheWaveformShows() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: 44_100))
        player.setMasterTempo(false)
        player.setOutputLatencyForTesting(0.05)
        player.seek(to: 0.3)
        player.play()
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.06)  // past the start-up freeze
        _ = player.renderOffline(frameCount: 512)

        // Bounded by the display read before and the time passed since, not
        // a fixed tolerance a busy machine could exceed.
        let rendered = player.currentTime
        let before = CACurrentMediaTime()
        let shown = player.displayTime(at: before)
        let start = player.startScratch()
        let elapsed = CACurrentMediaTime() - before
        let scratched = player.currentTime
        XCTAssertEqual(start, scratched, accuracy: 1e-9, "a jog moves on from where the scratch holds it")
        XCTAssertGreaterThanOrEqual(scratched, min(shown, rendered) - 1e-9)
        XCTAssertLessThanOrEqual(scratched, shown + elapsed + 1e-9, "touching the waveform does not move it on by a buffer")
    }

    func testDisplayTimeRunsThroughALoopWrapWithoutAJump() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: [Float](repeating: 0.25, count: 44_100))
        player.setMasterTempo(false)
        // A long latency keeps the wrap unheard however slowly the renders
        // below run, so only the display's own steps are measured.
        player.setOutputLatencyForTesting(0.2)
        player.setLoop(start: 0.1, end: 0.6)
        player.seek(to: 0.55)
        player.play()
        _ = player.renderOffline(frameCount: 512)
        Thread.sleep(forTimeInterval: 0.21)  // past the start-up freeze

        // The display read four times per buffer, at the times it would be
        // if callbacks came at the output's pace; no sleep can run long.
        let period = 512 / sampleRate
        var shown: [Double] = []
        for _ in 0..<40 {
            _ = player.renderOffline(frameCount: 512)
            let rendered = CACurrentMediaTime()
            for k in 1...4 {
                shown.append(player.displayTime(at: rendered + period * Double(k) / 4))
            }
        }
        var wraps = 0
        for (earlier, later) in zip(shown, shown.dropFirst()) {
            var step = later - earlier
            if step < -0.25 {
                wraps += 1
                step += 0.5
            }
            XCTAssertGreaterThan(step, -0.005, "the display never runs back")
            XCTAssertLessThan(step, 0.03, "the display never leaps")
        }
        XCTAssertEqual(wraps, 1)
    }

    // MARK: - Joining a video that already plays

    /// Samples that say where they are.
    private func ramp(seconds: Double) -> [Float] {
        let count = Int(seconds * 44_100)
        return (0..<count).map { Float($0) / Float(count) }
    }

    func testAJoinedClockIsHeardWhereTheVideoIsByThen() {
        let sampleRate = 44_100.0
        let latency = 0.2
        for rate: Float in [1, 1.5] {
            let samples = ramp(seconds: 10)
            let player = PCMAudioEngine()
            player.prepareOffline(samples: samples)
            player.setOutputLatencyForTesting(latency)
            player.setRate(rate)
            let started = CACurrentMediaTime() - 1  // the video has played for a second, from 2 s
            func video(at time: CFTimeInterval) -> Double { 2 + (time - started) * Double(rate) }
            player.join(at: 2, time: started, notBefore: started)
            for ahead in [0, 0.01, 0.5] {
                let time = CACurrentMediaTime() + ahead
                XCTAssertEqual(player.videoFrameTime(at: time), video(at: time), accuracy: 1e-6, "not rendered yet")
            }

            let before = CACurrentMediaTime()
            let output = player.renderOffline(frameCount: 512)
            let after = CACurrentMediaTime()
            let position = Double(output[400]) * Double(samples.count) - 400 * Double(rate)
            XCTAssertGreaterThan(position / sampleRate, video(at: before + latency) - 0.0005)
            XCTAssertLessThan(position / sampleRate, video(at: after + latency) + 0.0005)

            // Rendered, but not heard for another 200 ms.
            let time = CACurrentMediaTime()
            XCTAssertEqual(player.videoFrameTime(at: time), video(at: time), accuracy: 1e-6)
            // As it is first heard, the audio's clock takes over in the same place.
            XCTAssertEqual(player.videoFrameTime(at: after + latency + 0.0001), video(at: after + latency), accuracy: 0.002)
        }
    }

    /// The video loops on while the output's latency passes, more than once if the loop is shorter.
    func testAJoinedClockLoopsBeforeItIsHeard() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: ramp(seconds: 4))
        player.setOutputLatencyForTesting(0.25)
        player.setLoop(start: 1, end: 1.1)
        let started = CACurrentMediaTime()
        func video(at time: CFTimeInterval) -> Double { 1 + (0.05 + time - started).truncatingRemainder(dividingBy: 0.1) }
        player.join(at: 1.05, time: started, notBefore: started)
        XCTAssertFalse(player.takeLoopWrap())
        _ = player.renderOffline(frameCount: 512)
        for ahead in stride(from: 0, to: 0.2, by: 0.013) {
            XCTAssertEqual(player.videoFrameTime(at: started + ahead), video(at: started + ahead), accuracy: 1e-4)
        }
        XCTAssertTrue(player.hasPendingLoopWrap)
        while CACurrentMediaTime() < started + 0.06 { usleep(500) }
        XCTAssertTrue(player.takeLoopWrap(), "the video's first wrap, before any audio is heard")
        XCTAssertGreaterThanOrEqual(player.offlinePositionSamples, 44_100)
        XCTAssertLessThan(player.offlinePositionSamples, 1.1 * 44_100 + 1)
    }

    func testAPauseOrARateChangeBeforeAJoinIsRenderedFollowsTheVideo() {
        let player = PCMAudioEngine()
        player.prepareOffline(samples: ramp(seconds: 10))
        player.setOutputLatencyForTesting(0.2)
        let started = CACurrentMediaTime() - 1
        player.join(at: 2, time: started, notBefore: started)
        let before = CACurrentMediaTime()
        player.setRate(2)
        let after = CACurrentMediaTime()
        let later = after + 0.5
        XCTAssertEqual(player.videoFrameTime(at: later), 3 + (before - started - 1) + (later - before) * 2,
                       accuracy: 0.0001 + (after - before) * 2)
        player.pause()
        let paused = player.currentTime
        XCTAssertEqual(paused, 3, accuracy: 0.1)
        usleep(20_000)
        XCTAssertEqual(player.currentTime, paused)
        player.seek(to: 5)
        XCTAssertEqual(player.currentTime, 5)
    }
}
