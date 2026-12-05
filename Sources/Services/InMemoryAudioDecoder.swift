import Foundation

/// Decodes compressed audio/video bytes purely in memory using linked libavformat,
/// libavcodec, and libswresample. Never writes temporary files to disk.
enum InMemoryAudioDecoder {
    struct DecodedAudio: Sendable {
        let samples: [Float]
        let duration: Double
    }

    enum DecodeError: Error, Equatable {
        case emptyInput
        case openFailed
        case noAudioStream
        case unsupportedCodec
        case resamplerFailed
        case noSamplesDecoded
        case durationExceeded
        case cancelled
    }

    static let outputSampleRate: Int32 = 44_100
    /// Hard upper bound on decoded duration (~10.5 min) to prevent malformed streams
    /// from allocating unbounded PCM memory.
    static let maxDecodedDurationSeconds: Double = 630.0

    private static let ioBufferSize: Int = 32 * 1024
    /// `AVERROR_EOF = -MKTAG('E', 'O', 'F', ' ')`
    private static let averrorEOF: Int32 = -Int32(0x45 | (0x4F << 8) | (0x46 << 16) | (0x20 << 24))
    private static let avSeekSize: Int32 = 0x10000

    private final class MemoryBufferCursor {
        let data: Data
        var offset: Int = 0
        var maxOffsetReached: Int = 0

        init(data: Data) {
            self.data = data
        }
    }

    /// Decodes a single in-memory media buffer (WebM, MP4/M4A, fMP4, MPEG-TS, MP3,
    /// ADTS AAC, Ogg, WAV, FLAC, etc.) into 44.1 kHz mono Float32 PCM.
    static func decodeMonoPCM(
        from data: Data,
        maxDurationSeconds: Double = maxDecodedDurationSeconds
    ) throws -> DecodedAudio {
        try decodeMonoPCMWithCoverage(from: data, maxDurationSeconds: maxDurationSeconds).decoded
    }

    static func decodeMonoPCMWithCoverage(
        from data: Data,
        maxDurationSeconds: Double = maxDecodedDurationSeconds
    ) throws -> (decoded: DecodedAudio, maxByteOffset: Int) {
        if Task.isCancelled { throw DecodeError.cancelled }
        guard !data.isEmpty else { throw DecodeError.emptyInput }

        let cursor = MemoryBufferCursor(data: data)

        return try withExtendedLifetime(cursor) {
            let opaque = Unmanaged.passUnretained(cursor).toOpaque()

            guard let ioBuffer = av_malloc(ioBufferSize)?.assumingMemoryBound(to: UInt8.self) else {
                throw DecodeError.openFailed
            }

            let readCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32 = {
                opaquePtr, dstBuf, bufSize in
                guard let opaquePtr, let dstBuf, bufSize > 0 else {
                    return InMemoryAudioDecoder.averrorEOF
                }
                let cursor = Unmanaged<MemoryBufferCursor>.fromOpaque(opaquePtr).takeUnretainedValue()
                let remaining = cursor.data.count - cursor.offset
                if remaining <= 0 {
                    return InMemoryAudioDecoder.averrorEOF
                }
                let toCopy = min(Int(bufSize), remaining)
                let copied: Int = cursor.data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    memcpy(dstBuf, base.advanced(by: cursor.offset), toCopy)
                    return toCopy
                }
                guard copied > 0 else {
                    return InMemoryAudioDecoder.averrorEOF
                }
                cursor.offset += copied
                cursor.maxOffsetReached = max(cursor.maxOffsetReached, cursor.offset)
                return Int32(copied)
            }

            let seekCallback: @convention(c) (UnsafeMutableRawPointer?, Int64, Int32) -> Int64 = {
                opaquePtr, offset, whence in
                guard let opaquePtr else { return -1 }
                let cursor = Unmanaged<MemoryBufferCursor>.fromOpaque(opaquePtr).takeUnretainedValue()
                let size = Int64(cursor.data.count)
                if (whence & InMemoryAudioDecoder.avSeekSize) != 0 {
                    return size
                }
                let origin = whence & ~0x20000 // strip AVSEEK_FORCE
                let target: Int64
                switch origin {
                case SEEK_SET:
                    target = offset
                case SEEK_CUR:
                    target = Int64(cursor.offset) + offset
                case SEEK_END:
                    target = size + offset
                default:
                    return -1
                }
                guard target >= 0 && target <= size else { return -1 }
                cursor.offset = Int(target)
                return target
            }

            var avioCtx = avio_alloc_context(
                ioBuffer,
                Int32(ioBufferSize),
                0,
                opaque,
                readCallback,
                nil,
                seekCallback
            )
            guard avioCtx != nil else {
                av_free(ioBuffer)
                throw DecodeError.openFailed
            }

            var fmtCtx = avformat_alloc_context()
            guard fmtCtx != nil else {
                av_freep(&avioCtx!.pointee.buffer)
                avio_context_free(&avioCtx)
                throw DecodeError.openFailed
            }

            fmtCtx!.pointee.pb = avioCtx
            fmtCtx!.pointee.flags |= AVFMT_FLAG_CUSTOM_IO

            let openRet = avformat_open_input(&fmtCtx, nil, nil, nil)
            guard openRet == 0, let openedFmtCtx = fmtCtx else {
                // avformat_open_input frees fmtCtx on failure, but not our custom AVIOContext.
                if avioCtx != nil {
                    av_freep(&avioCtx!.pointee.buffer)
                    avio_context_free(&avioCtx)
                }
                throw DecodeError.openFailed
            }

            defer {
                var closingFmt: UnsafeMutablePointer<AVFormatContext>? = openedFmtCtx
                avformat_close_input(&closingFmt)
                if avioCtx != nil {
                    av_freep(&avioCtx!.pointee.buffer)
                    avio_context_free(&avioCtx)
                }
            }

            guard avformat_find_stream_info(openedFmtCtx, nil) >= 0 else {
                throw DecodeError.openFailed
            }

            let audioStreamIdx = av_find_best_stream(openedFmtCtx, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
            guard audioStreamIdx >= 0,
                  let stream = openedFmtCtx.pointee.streams[Int(audioStreamIdx)],
                  let codecParams = stream.pointee.codecpar else {
                throw DecodeError.noAudioStream
            }

            // Discard all non-audio streams so demuxing skips video packets cheaply.
            let streamCount = Int(openedFmtCtx.pointee.nb_streams)
            for idx in 0..<streamCount where Int32(idx) != audioStreamIdx {
                openedFmtCtx.pointee.streams[idx]?.pointee.discard = AVDISCARD_ALL
            }

            guard let codec = avcodec_find_decoder(codecParams.pointee.codec_id) else {
                throw DecodeError.unsupportedCodec
            }

            var codecCtx = avcodec_alloc_context3(codec)
            guard let openedCodecCtx = codecCtx else {
                throw DecodeError.unsupportedCodec
            }
            defer { avcodec_free_context(&codecCtx) }

            guard avcodec_parameters_to_context(openedCodecCtx, codecParams) >= 0,
                  avcodec_open2(openedCodecCtx, codec, nil) == 0 else {
                throw DecodeError.unsupportedCodec
            }

            var outLayout = AVChannelLayout()
            av_channel_layout_default(&outLayout, 1)
            defer { av_channel_layout_uninit(&outLayout) }

            var inLayout = AVChannelLayout()
            if openedCodecCtx.pointee.ch_layout.nb_channels > 0 {
                av_channel_layout_copy(&inLayout, &openedCodecCtx.pointee.ch_layout)
            } else {
                av_channel_layout_default(&inLayout, 2)
            }
            defer { av_channel_layout_uninit(&inLayout) }

            let inSampleRate = openedCodecCtx.pointee.sample_rate > 0
                ? openedCodecCtx.pointee.sample_rate
                : outputSampleRate
            let inSampleFmt = openedCodecCtx.pointee.sample_fmt != AV_SAMPLE_FMT_NONE
                ? openedCodecCtx.pointee.sample_fmt
                : AV_SAMPLE_FMT_FLTP

            var swrCtx: OpaquePointer?
            let swrRet = swr_alloc_set_opts2(
                &swrCtx,
                &outLayout,
                AV_SAMPLE_FMT_FLT,
                outputSampleRate,
                &inLayout,
                inSampleFmt,
                inSampleRate,
                0,
                nil
            )
            guard swrRet == 0, let openedSwrCtx = swrCtx, swr_init(openedSwrCtx) == 0 else {
                if swrCtx != nil { swr_free(&swrCtx) }
                throw DecodeError.resamplerFailed
            }
            defer { swr_free(&swrCtx) }

            var packet = av_packet_alloc()
            var frame = av_frame_alloc()
            guard let pkt = packet, let frm = frame else {
                if packet != nil { av_packet_free(&packet) }
                if frame != nil { av_frame_free(&frame) }
                throw DecodeError.openFailed
            }
            defer {
                av_packet_free(&packet)
                av_frame_free(&frame)
            }

            let maxSamples = Int(maxDurationSeconds * Double(outputSampleRate))
            var samples = [Float]()
            if openedFmtCtx.pointee.duration > 0 {
                let estSeconds = min(maxDurationSeconds, Double(openedFmtCtx.pointee.duration) / Double(AV_TIME_BASE))
                if estSeconds > 0 {
                    samples.reserveCapacity(Int(estSeconds * Double(outputSampleRate)))
                }
            }

            var resampleScratch = [Float](repeating: 0, count: 8192)
            var currentInRate = inSampleRate
            var currentInFmt = inSampleFmt
            var currentInChannels = inLayout.nb_channels

            func appendResampled(from decodedFrame: UnsafeMutablePointer<AVFrame>?) throws {
                if let decodedFrame {
                    guard decodedFrame.pointee.extended_data != nil,
                          decodedFrame.pointee.nb_samples > 0 else {
                        return
                    }

                    // Reconfigure resampler if a stream switches format/sample rate mid-stream.
                    let frameRate = decodedFrame.pointee.sample_rate > 0 ? decodedFrame.pointee.sample_rate : currentInRate
                    let frameFmt = AVSampleFormat(rawValue: decodedFrame.pointee.format)
                    let frameChannels = decodedFrame.pointee.ch_layout.nb_channels > 0
                        ? decodedFrame.pointee.ch_layout.nb_channels
                        : currentInChannels

                    if frameRate != currentInRate || frameFmt != currentInFmt || frameChannels != currentInChannels {
                        guard frameFmt != AV_SAMPLE_FMT_NONE else {
                            throw DecodeError.resamplerFailed
                        }

                        // Flush delayed samples from the old resampler before replacing it.
                        try appendResampled(from: nil)

                        var nextInLayout = AVChannelLayout()
                        if decodedFrame.pointee.ch_layout.nb_channels > 0 {
                            av_channel_layout_copy(&nextInLayout, &decodedFrame.pointee.ch_layout)
                        } else {
                            av_channel_layout_default(&nextInLayout, frameChannels)
                        }
                        defer { av_channel_layout_uninit(&nextInLayout) }
                        var nextSwr: OpaquePointer?
                        let ret = swr_alloc_set_opts2(
                            &nextSwr,
                            &outLayout,
                            AV_SAMPLE_FMT_FLT,
                            outputSampleRate,
                            &nextInLayout,
                            frameFmt,
                            frameRate,
                            0,
                            nil
                        )
                        guard ret == 0, let initializedSwr = nextSwr, swr_init(initializedSwr) == 0 else {
                            if nextSwr != nil {
                                swr_free(&nextSwr)
                            }
                            throw DecodeError.resamplerFailed
                        }
                        swr_free(&swrCtx)
                        swrCtx = initializedSwr
                        currentInRate = frameRate
                        currentInFmt = frameFmt
                        currentInChannels = frameChannels
                    }
                }

                guard let activeSwr = swrCtx else { return }
                let inSamples = decodedFrame?.pointee.nb_samples ?? 0
                let delay = swr_get_delay(activeSwr, Int64(currentInRate))
                let outCapacity = Int(av_rescale_rnd(
                    delay + Int64(inSamples),
                    Int64(outputSampleRate),
                    Int64(currentInRate),
                    AV_ROUND_UP
                )) + 256
                if outCapacity > resampleScratch.count {
                    resampleScratch = [Float](repeating: 0, count: outCapacity)
                }

                let converted: Int32 = resampleScratch.withUnsafeMutableBufferPointer { dstBuf in
                    var outPtr: UnsafeMutablePointer<UInt8>? = dstBuf.baseAddress.map {
                        UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self)
                    }
                    if let decodedFrame {
                        return withUnsafePointer(to: decodedFrame.pointee.extended_data) { extPtr in
                            let constIn = UnsafePointer<UnsafePointer<UInt8>?>(OpaquePointer(extPtr.pointee))
                            return swr_convert(activeSwr, &outPtr, Int32(outCapacity), constIn, inSamples)
                        }
                    } else {
                        return swr_convert(activeSwr, &outPtr, Int32(outCapacity), nil, 0)
                    }
                }

                if converted > 0 {
                    let count = Int(converted)
                    if samples.count + count > maxSamples {
                        throw DecodeError.durationExceeded
                    }
                    samples.append(contentsOf: resampleScratch[0..<count])
                }
            }

            func drainDecoderFrames() throws {
                while true {
                    let recvRet = avcodec_receive_frame(openedCodecCtx, frm)
                    if recvRet < 0 { break }
                    defer { av_frame_unref(frm) }
                    try appendResampled(from: frm)
                }
            }

            var packetCounter = 0
            var maxPacketEndOffset: Int = 0
            while true {
                if packetCounter & 0x3F == 0, Task.isCancelled {
                    throw DecodeError.cancelled
                }
                packetCounter += 1

                let readRet = av_read_frame(openedFmtCtx, pkt)
                if readRet < 0 { break }
                defer { av_packet_unref(pkt) }
                guard pkt.pointee.stream_index == audioStreamIdx else { continue }

                if pkt.pointee.pos >= 0 {
                    let packetEnd = Int(pkt.pointee.pos) + max(0, Int(pkt.pointee.size))
                    if packetEnd > maxPacketEndOffset {
                        maxPacketEndOffset = packetEnd
                    }
                }

                if avcodec_send_packet(openedCodecCtx, pkt) >= 0 {
                    try drainDecoderFrames()
                }
            }

            // Flush codec + resampler tail.
            if Task.isCancelled { throw DecodeError.cancelled }
            avcodec_send_packet(openedCodecCtx, nil)
            try drainDecoderFrames()
            try appendResampled(from: nil)

            guard !samples.isEmpty else {
                throw DecodeError.noSamplesDecoded
            }
            let duration = Double(samples.count) / Double(outputSampleRate)
            let coveredOffset = maxPacketEndOffset > 0 ? maxPacketEndOffset : cursor.maxOffsetReached
            return (decoded: DecodedAudio(samples: samples, duration: duration), maxByteOffset: coveredOffset)
        }
    }

    /// Decodes a sequence of media segments (with optional fMP4 initialization segment).
    /// Tries a single concatenated decode first (fast & seamless for fMP4, MPEG-TS, ADTS AAC),
    /// then falls back to decoding segments individually when a container cannot be concatenated.
    static func decodeSegments(
        initSegment: Data? = nil,
        segments: [Data],
        maxDurationSeconds: Double = maxDecodedDurationSeconds
    ) throws -> DecodedAudio {
        if Task.isCancelled { throw DecodeError.cancelled }
        let nonEmpty = segments.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { throw DecodeError.emptyInput }

        let hasInitSegment = !(initSegment?.isEmpty ?? true)
        let totalBytes = (initSegment?.count ?? 0) + nonEmpty.reduce(0) { $0 + $1.count }
        var combined = Data()
        combined.reserveCapacity(totalBytes)
        if let initSegment { combined.append(initSegment) }
        for seg in nonEmpty { combined.append(seg) }

        do {
            let result = try decodeMonoPCMWithCoverage(
                from: combined,
                maxDurationSeconds: maxDurationSeconds
            )
            let lastSegmentStart = combined.count - nonEmpty.last!.count
            let truncatedStandalone = !hasInitSegment
                && nonEmpty.count > 1
                && result.maxByteOffset <= lastSegmentStart
            if !result.decoded.samples.isEmpty && !truncatedStandalone {
                return result.decoded
            }
        } catch let error as DecodeError where error == .cancelled || error == .durationExceeded {
            throw error
        } catch {
            // Fall through to per-segment decode below.
        }

        combined = Data()

        // Fallback: decode each segment individually (for standalone container chunks like WebM/MP4).
        let maxSamples = Int(maxDurationSeconds * Double(outputSampleRate))
        var allSamples = [Float]()
        for seg in nonEmpty {
            if Task.isCancelled { throw DecodeError.cancelled }
            let chunkData: Data
            if let initSegment, !initSegment.isEmpty {
                var buf = Data(capacity: initSegment.count + seg.count)
                buf.append(initSegment)
                buf.append(seg)
                chunkData = buf
            } else {
                chunkData = seg
            }
            let part = try decodeMonoPCM(from: chunkData, maxDurationSeconds: maxDurationSeconds)
            if allSamples.count + part.samples.count > maxSamples {
                throw DecodeError.durationExceeded
            }
            allSamples.append(contentsOf: part.samples)
        }

        guard !allSamples.isEmpty else { throw DecodeError.noSamplesDecoded }
        return DecodedAudio(
            samples: allSamples,
            duration: Double(allSamples.count) / Double(outputSampleRate)
        )
    }
}
