import Accelerate
import Foundation

final class WaveformExtractor {

    func extract(from url: URL, targetSampleCount: Int = 500) async -> WaveformData? {
        // Reuse shared PCM extraction (cached if sync already extracted)
        guard let audio = await AudioUtils.analysisAudio(from: url) else {
            print("[Waveform] Failed to extract PCM")
            return nil
        }
        guard !Task.isCancelled else { return nil }
        print("[Waveform] PCM samples: \(audio.count)")

        // Compute duration from sample count — FFmpegDecoder forces 44.1kHz,
        // so this is exact. Avoids AVURLAsset on synthetic in-memory audio handles.
        let duration = Double(audio.count) / 44100.0
        guard var waveform = generateWaveform(from: audio, duration: duration,
                                              targetSampleCount: targetSampleCount) else { return nil }
        waveform.detail = generateDetail(from: audio, duration: duration)
        guard !Task.isCancelled else { return nil }
        return waveform
    }

    /// The deck strip's levels. Per `WaveformDetail.baseHop` samples: the peak, the
    /// mean square, and the mean squares below 250 Hz, from 250 Hz to 4 kHz and above
    /// 4 kHz. The bands are split with second-order filters a block at a time, so the
    /// filtered audio never has to be held for the whole track.
    func generateDetail(from allSamples: [Float], duration: Double) -> WaveformDetail? {
        generateDetail(from: AnalysisAudio(mono: allSamples), duration: duration)
    }

    func generateDetail(from audio: AnalysisAudio, duration: Double) -> WaveformDetail? {
        let hop = WaveformDetail.baseHop
        let count = audio.count
        guard count > 0 else { return nil }
        let binCount = (count + hop - 1) / hop
        var peaks = [Float](repeating: 0, count: binCount)
        var meanSquares = [Float](repeating: 0, count: binCount)
        var low = [Float](repeating: 0, count: binCount)
        var mid = [Float](repeating: 0, count: binCount)
        var high = [Float](repeating: 0, count: binCount)
        let rate = WaveformDetail.sampleRate
        guard var lowPass = vDSP.Biquad(coefficients: Self.lowPass(250, rate), channelCount: 1,
                                        sectionCount: 1, ofType: Float.self),
              var bandPass = vDSP.Biquad(coefficients: Self.highPass(250, rate) + Self.lowPass(4000, rate),
                                         channelCount: 1, sectionCount: 2, ofType: Float.self),
              var highPass = vDSP.Biquad(coefficients: Self.highPass(4000, rate), channelCount: 1,
                                         sectionCount: 1, ofType: Float.self) else { return nil }

        let binsPerBlock = 512
        var cancelled = false
        // Each block is read into this, folded from a stereo deck's planes.
        var blockSamples = [Float](repeating: 0, count: min(binsPerBlock * hop, count))
        blockSamples.withUnsafeMutableBufferPointer { scratch in
            var bin = 0
            while bin < binCount {
                if Task.isCancelled { cancelled = true; return }
                let start = bin * hop
                let end = min(start + binsPerBlock * hop, count)
                audio.copy(start..<end, into: scratch.baseAddress!)
                let block = UnsafeBufferPointer(rebasing: scratch[0..<(end - start)])
                let lowBlock = lowPass.apply(input: block)
                let midBlock = bandPass.apply(input: block)
                let highBlock = highPass.apply(input: block)
                lowBlock.withUnsafeBufferPointer { lowBuffer in
                    midBlock.withUnsafeBufferPointer { midBuffer in
                        highBlock.withUnsafeBufferPointer { highBuffer in
                            var offset = 0
                            while offset < block.count {
                                let length = vDSP_Length(min(hop, block.count - offset))
                                vDSP_maxmgv(block.baseAddress! + offset, 1, &peaks[bin], length)
                                vDSP_measqv(block.baseAddress! + offset, 1, &meanSquares[bin], length)
                                vDSP_measqv(lowBuffer.baseAddress! + offset, 1, &low[bin], length)
                                vDSP_measqv(midBuffer.baseAddress! + offset, 1, &mid[bin], length)
                                vDSP_measqv(highBuffer.baseAddress! + offset, 1, &high[bin], length)
                                offset += hop
                                bin += 1
                            }
                        }
                    }
                }
            }
        }
        guard !cancelled else { return nil }
        return WaveformDetail(duration: duration, peaks: peaks, meanSquares: meanSquares,
                              low: low, mid: mid, high: high)
    }

    /// Butterworth sections (Q = 1/√2) as vDSP takes them: b0, b1, b2, a1, a2 over a0.
    private static func lowPass(_ frequency: Double, _ rate: Double) -> [Double] {
        let w = 2 * Double.pi * frequency / rate
        let alpha = sin(w) / 2.squareRoot()
        let a0 = 1 + alpha
        return [(1 - cos(w)) / 2 / a0, (1 - cos(w)) / a0, (1 - cos(w)) / 2 / a0, -2 * cos(w) / a0, (1 - alpha) / a0]
    }

    private static func highPass(_ frequency: Double, _ rate: Double) -> [Double] {
        let w = 2 * Double.pi * frequency / rate
        let alpha = sin(w) / 2.squareRoot()
        let a0 = 1 + alpha
        return [(1 + cos(w)) / 2 / a0, -(1 + cos(w)) / a0, (1 + cos(w)) / 2 / a0, -2 * cos(w) / a0, (1 - alpha) / a0]
    }

    /// Generate waveform from pre-extracted PCM samples
    func generateWaveform(from allSamples: [Float], duration: Double, targetSampleCount: Int = 500) -> WaveformData? {
        generateWaveform(from: AnalysisAudio(mono: allSamples), duration: duration, targetSampleCount: targetSampleCount)
    }

    func generateWaveform(from audio: AnalysisAudio, duration: Double, targetSampleCount: Int = 500) -> WaveformData? {
        let sampleCount = audio.count
        guard sampleCount > 0 else { return nil }

        // Downsample to target count. Bin edges fall at fractional positions
        // so the bins span every sample: the waveform lays them out evenly
        // over `duration`, and whole-sample bins would leave up to a bin's
        // worth of samples off the end, drawing the end of a track late.
        guard sampleCount >= targetSampleCount, targetSampleCount > 0 else { return nil }

        var downsampledAmplitudes = [Float](repeating: 0, count: targetSampleCount)
        var frequencyBands = [FrequencyBand](repeating: FrequencyBand(low: 0, mid: 0, high: 0), count: targetSampleCount)

        // FFT setup for frequency analysis
        let fftSize = 1024
        let log2n = vDSP_Length(log2(Float(fftSize)))
        let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        let halfN = fftSize / 2
        // Frequency band boundaries (at 44100 Hz sample rate)
        // Bass: 0-250 Hz, Mid: 250-4000 Hz, High: 4000-22050 Hz
        let binResolution = Float(44100) / Float(fftSize)
        let lowBinEnd = Int(250.0 / binResolution)
        let midBinEnd = Int(4000.0 / binResolution)

        // Hann window
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        // Pre-allocate reusable buffers outside loop
        var floatSamples = [Float](repeating: 0, count: fftSize)
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        var magnitudes = [Float](repeating: 0, count: halfN)
        // Each bin is read into this, folded from a stereo deck's planes.
        var binSamples = [Float](repeating: 0, count: (sampleCount + targetSampleCount - 1) / targetSampleCount)

        for i in 0..<targetSampleCount {
            let start = i * sampleCount / targetSampleCount
            let end = (i + 1) * sampleCount / targetSampleCount
            let binCount = end - start

            // Peak detection via vDSP
            var maxVal: Float = 0
            binSamples.withUnsafeMutableBufferPointer { buf in
                audio.copy(start..<end, into: buf.baseAddress!)
                vDSP_maxmgv(buf.baseAddress!, 1, &maxVal, vDSP_Length(binCount))
            }
            downsampledAmplitudes[i] = min(maxVal, 1.0)

            // FFT for frequency bands
            let fftCenter = (start + end) / 2
            let fftStart = max(0, fftCenter - halfN)
            let fftEnd = min(sampleCount, fftStart + fftSize)

            // Zero-fill then copy samples
            vDSP_vclr(&floatSamples, 1, vDSP_Length(fftSize))
            floatSamples.withUnsafeMutableBufferPointer { dst in
                audio.copy(fftStart..<fftEnd, into: dst.baseAddress!)
            }

            // Apply window
            vDSP_vmul(floatSamples, 1, window, 1, &floatSamples, 1, vDSP_Length(fftSize))

            // Forward FFT
            realp.withUnsafeMutableBufferPointer { realBuf in
                imagp.withUnsafeMutableBufferPointer { imagBuf in
                    var splitComplex = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                    floatSamples.withUnsafeBufferPointer { floatBuf in
                        floatBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                            vDSP_ctoz(complexPtr, 2, &splitComplex, 1, vDSP_Length(halfN))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &splitComplex, 1, log2n, FFTDirection(kFFTDirection_Forward))

                    // Compute magnitudes via vDSP
                    magnitudes.withUnsafeMutableBufferPointer { magBuf in
                        var magSplit = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                        vDSP_zvabs(&magSplit, 1, magBuf.baseAddress!, 1, vDSP_Length(halfN))

                        // Peak per band via vDSP_maxv (skip DC bin 0)
                        var lowEnergy: Float = 0
                        var midEnergy: Float = 0
                        var highEnergy: Float = 0

                        let lowCount = lowBinEnd      // bins 1...lowBinEnd
                        let midCount = midBinEnd - lowBinEnd  // bins (lowBinEnd+1)...midBinEnd
                        let highCount = halfN - 1 - midBinEnd // bins (midBinEnd+1)..<halfN

                        if lowCount > 0 {
                            vDSP_maxv(magBuf.baseAddress! + 1, 1, &lowEnergy, vDSP_Length(lowCount))
                        }
                        if midCount > 0 {
                            vDSP_maxv(magBuf.baseAddress! + lowBinEnd + 1, 1, &midEnergy, vDSP_Length(midCount))
                        }
                        if highCount > 0 {
                            vDSP_maxv(magBuf.baseAddress! + midBinEnd + 1, 1, &highEnergy, vDSP_Length(highCount))
                        }

                        let peak = max(lowEnergy, midEnergy, highEnergy, 1e-6)
                        frequencyBands[i] = FrequencyBand(
                            low: lowEnergy / peak,
                            mid: midEnergy / peak,
                            high: highEnergy / peak
                        )
                    }
                }
            }
        }

        vDSP_destroy_fftsetup(fftSetup)

        return WaveformData(
            samples: downsampledAmplitudes,
            bands: frequencyBands,
            sampleRate: 44100,
            duration: duration
        )
    }

}
