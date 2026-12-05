import CommonCrypto
import XCTest

final class WebBrowserWaveformTests: XCTestCase {

    // MARK: - Synthetic In-Memory WAV Fixture Helper

    /// Builds a valid RIFF WAVE PCM16 buffer purely in RAM (zero disk writes).
    private static func makeWAVData(
        durationSeconds: Double,
        sampleRate: Int = 44_100,
        channels: Int = 1,
        frequencyHz: Double = 440.0
    ) -> Data {
        let frameCount = Int(durationSeconds * Double(sampleRate))
        let bytesPerSample = 2
        let blockAlign = channels * bytesPerSample
        let dataByteCount = frameCount * blockAlign
        let riffChunkSize = 36 + dataByteCount

        var data = Data(capacity: 44 + dataByteCount)
        func appendASCII(_ str: String) { data.append(contentsOf: str.utf8) }
        func appendUInt32LE(_ val: UInt32) {
            var le = val.littleEndian
            data.append(Data(bytes: &le, count: 4))
        }
        func appendUInt16LE(_ val: UInt16) {
            var le = val.littleEndian
            data.append(Data(bytes: &le, count: 2))
        }

        appendASCII("RIFF")
        appendUInt32LE(UInt32(riffChunkSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32LE(16)
        appendUInt16LE(1) // PCM
        appendUInt16LE(UInt16(channels))
        appendUInt32LE(UInt32(sampleRate))
        appendUInt32LE(UInt32(sampleRate * blockAlign))
        appendUInt16LE(UInt16(blockAlign))
        appendUInt16LE(16)
        appendASCII("data")
        appendUInt32LE(UInt32(dataByteCount))

        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            // Mix low (120Hz), mid (1000Hz), high (6000Hz) for 3-band FFT testing.
            let sample = 0.4 * sin(2.0 * .pi * frequencyHz * t)
                + 0.25 * sin(2.0 * .pi * 120.0 * t)
                + 0.15 * sin(2.0 * .pi * 6000.0 * t)
            let pcm = Int16(max(-32767.0, min(32767.0, sample * 32767.0)))
            var le = pcm.littleEndian
            for _ in 0..<channels {
                data.append(Data(bytes: &le, count: 2))
            }
        }
        return data
    }

    private static func encryptAES128CBC(data: Data, key: Data, iv: Data) -> Data {
        var outBytes = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLength: size_t = 0
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                iv.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress,
                        key.count,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress,
                        data.count,
                        &outBytes,
                        outBytes.count,
                        &outLength
                    )
                }
            }
        }
        precondition(status == kCCSuccess)
        return Data(outBytes.prefix(outLength))
    }

    // MARK: - InMemoryAudioDecoder Tests

    func testInMemoryDecoderDecodesStereoResampledToMono44100() throws {
        let wav = Self.makeWAVData(durationSeconds: 1.5, sampleRate: 22_050, channels: 2)
        let decoded = try InMemoryAudioDecoder.decodeMonoPCM(from: wav)
        XCTAssertEqual(decoded.duration, 1.5, accuracy: 0.05)
        XCTAssertGreaterThan(decoded.samples.count, 60_000)
        XCTAssertTrue(decoded.samples.contains(where: { abs($0) > 0.1 }))
    }

    func testInMemoryDecoderRejectsEmptyAndCorruptInput() {
        XCTAssertThrowsError(try InMemoryAudioDecoder.decodeMonoPCM(from: Data()))
        XCTAssertThrowsError(try InMemoryAudioDecoder.decodeMonoPCM(from: Data("not audio".utf8)))
    }

    func testInMemoryDecoderEnforcesMaxDurationLimit() {
        let wav = Self.makeWAVData(durationSeconds: 2.0, sampleRate: 44_100, channels: 1)
        XCTAssertThrowsError(
            try InMemoryAudioDecoder.decodeMonoPCM(from: wav, maxDurationSeconds: 0.5)
        ) { error in
            XCTAssertEqual(error as? InMemoryAudioDecoder.DecodeError, .durationExceeded)
        }
    }

    func testInMemoryDecoderDecodesStandaloneSegmentsFallback() throws {
        let part1 = Self.makeWAVData(durationSeconds: 0.8)
        let part2 = Self.makeWAVData(durationSeconds: 0.7)
        let decoded = try InMemoryAudioDecoder.decodeSegments(segments: [part1, part2])
        XCTAssertEqual(decoded.duration, 1.5, accuracy: 0.05)
        XCTAssertGreaterThan(decoded.samples.count, 60_000)
    }

    // MARK: - HLSManifestParser Tests

    func testHLSMasterPrefersDefaultNonDescriptiveAudioRendition() {
        let base = URL(string: "https://cdn.example.com/vod/master.m3u8")!
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio Description",CHARACTERISTICS="public.accessibility.describes-video",URI="audio_desc.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,URI="audio_en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,AUDIO="aud"
        video_720.m3u8
        """
        let parsed = HLSManifestParser.parse(text: text, baseURL: base)
        XCTAssertEqual(
            parsed,
            .master(
                audioPlaylistURL: URL(string: "https://cdn.example.com/vod/audio_en.m3u8")!,
                lowestVariantURL: URL(string: "https://cdn.example.com/vod/video_720.m3u8")!,
                lowestVariantBandwidth: 2_500_000,
                isAudioOnly: true
            )
        )
    }

    func testHLSBOMShortIVEncryptedInitAndDescriptiveFallback() {
        let base = URL(string: "https://cdn.example.com/vod/master.m3u8")!
        // Master with only descriptive audio falls back to lowest muxed variant instead of audio description.
        let descriptiveOnlyMaster = "\u{FEFF}#EXTM3U\n" + """
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio Description",CHARACTERISTICS="public.accessibility.describes-video",URI="desc.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=320000,RESOLUTION=426x240,AUDIO="aud"
        240p.m3u8
        """
        XCTAssertEqual(
            HLSManifestParser.parse(text: descriptiveOnlyMaster, baseURL: base),
            .master(
                audioPlaylistURL: nil,
                lowestVariantURL: URL(string: "https://cdn.example.com/vod/240p.m3u8")!,
                lowestVariantBandwidth: 320_000,
                isAudioOnly: false
            )
        )

        // Media playlist with UTF-8 BOM, short hex IV=0x1, and encrypted #EXT-X-MAP init section.
        let media = "\u{FEFF}#EXTM3U\n" + """
        #EXT-X-MEDIA-SEQUENCE:5
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x1
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:2.0,
        seg.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let plan) = HLSManifestParser.parse(text: media, baseURL: base) else {
            return XCTFail("Expected valid media plan with BOM and short hex IV")
        }
        var expectedIV = Data(repeating: 0, count: 16)
        expectedIV[15] = 1
        XCTAssertEqual(plan.initSegment?.encryption?.iv, expectedIV)
        XCTAssertEqual(plan.segments.first?.encryption?.iv, expectedIV)

        // Non-identity KEYFORMAT on AES-128 is flagged as DRM.
        let nonIdentityKey = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,KEYFORMAT="com.apple.streamingkeydelivery",URI="https://cdn.example.com/k"
        #EXTINF:2.0,
        seg.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: nonIdentityKey, baseURL: base), .drmProtected)
    }

    func testHLSMasterFallsBackToLowestBandwidthVariantWhenNoSeparateAudio() {
        let base = URL(string: "https://cdn.example.com/vod/master.m3u8")!
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720
        720p.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=250000,RESOLUTION=426x240
        240p.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480
        480p.m3u8
        """
        let parsed = HLSManifestParser.parse(text: text, baseURL: base)
        XCTAssertEqual(
            parsed,
            .master(
                audioPlaylistURL: nil,
                lowestVariantURL: URL(string: "https://cdn.example.com/vod/240p.m3u8")!,
                lowestVariantBandwidth: 250_000,
                isAudioOnly: false
            )
        )
    }

    func testHLSMediaParsesMapByteRangeAES128AndRejectsLiveOrDRM() {
        let base = URL(string: "https://cdn.example.com/vod/audio.m3u8")!
        let vod = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="512@0"
        #EXTINF:4.5,
        #EXT-X-BYTERANGE:1000@512
        seg.m4s
        #EXTINF:3.5,
        #EXT-X-BYTERANGE:1200
        seg.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let plan) = HLSManifestParser.parse(text: vod, baseURL: base) else {
            return XCTFail("Expected VOD media plan")
        }
        XCTAssertEqual(plan.declaredDuration ?? 0, 8.0, accuracy: 0.01)
        XCTAssertEqual(plan.initSegment?.url.absoluteString, "https://cdn.example.com/vod/init.mp4")
        XCTAssertEqual(plan.initSegment?.byteRange, MediaByteRange(offset: 0, length: 512))
        XCTAssertEqual(plan.segments.count, 2)
        XCTAssertEqual(plan.segments[0].byteRange, MediaByteRange(offset: 512, length: 1000))
        XCTAssertEqual(plan.segments[1].byteRange, MediaByteRange(offset: 1512, length: 1200))
        XCTAssertEqual(plan.segments[0].mediaSequence, 10)
        XCTAssertEqual(plan.segments[1].mediaSequence, 11)
        XCTAssertEqual(plan.segments[0].encryption?.keyURL.absoluteString, "https://cdn.example.com/vod/key.bin")

        // Live playlist (no EXT-X-ENDLIST, not VOD)
        let live = """
        #EXTM3U
        #EXTINF:4.0,
        seg1.ts
        """
        XCTAssertEqual(HLSManifestParser.parse(text: live, baseURL: base), .liveUnsupported)

        // DRM playlist (SAMPLE-AES)
        let drm = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://fairplay"
        #EXTINF:4.0,
        seg1.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: drm, baseURL: base), .drmProtected)
    }

    // MARK: - DASHManifestParser Tests

    func testDASHISO8601DurationParsing() {
        XCTAssertEqual(DASHManifestParser.parseISO8601Duration("PT3M45.5S") ?? 0, 225.5, accuracy: 0.001)
        XCTAssertEqual(DASHManifestParser.parseISO8601Duration("PT1H2M3S") ?? 0, 3723.0, accuracy: 0.001)
        XCTAssertNil(DASHManifestParser.parseISO8601Duration("invalid"))
    }

    func testDASHSelectsLowestBandwidthAudioSegmentTemplate() {
        let base = URL(string: "https://cdn.example.com/dash/manifest.mpd")!
        let mpd = """
        <?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT12S">
          <Period>
            <AdaptationSet mimeType="video/mp4">
              <Representation id="v1" bandwidth="4000000">
                <BaseURL>video.mp4</BaseURL>
              </Representation>
            </AdaptationSet>
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="$RepresentationID$/init.m4s" media="$RepresentationID$/seg-$Number%03d$.m4s" />
              <Representation id="a128" bandwidth="128000" />
              <Representation id="a48" bandwidth="48000" />
            </AdaptationSet>
          </Period>
        </MPD>
        """
        guard case .audioTrack(let plan) = DASHManifestParser.parse(data: Data(mpd.utf8), baseURL: base) else {
            return XCTFail("Expected DASH audio plan")
        }
        XCTAssertTrue(plan.isAudioOnly)
        XCTAssertEqual(plan.estimatedBandwidthBps, 48_000)
        XCTAssertEqual(plan.declaredDuration ?? 0, 12.0, accuracy: 0.01)
        XCTAssertEqual(plan.initSegment?.url.absoluteString, "https://cdn.example.com/dash/a48/init.m4s")
        XCTAssertEqual(plan.segments.map(\.url.absoluteString), [
            "https://cdn.example.com/dash/a48/seg-001.m4s",
            "https://cdn.example.com/dash/a48/seg-002.m4s",
            "https://cdn.example.com/dash/a48/seg-003.m4s"
        ])
    }

    func testDASHDetectsDRMAndDynamicLive() {
        let base = URL(string: "https://cdn.example.com/dash/manifest.mpd")!
        let drmMPD = """
        <MPD type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
              <Representation id="a1" bandwidth="64000"><BaseURL>audio.m4a</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        XCTAssertEqual(DASHManifestParser.parse(data: Data(drmMPD.utf8), baseURL: base), .drmProtected)

        let liveMPD = """
        <MPD type="dynamic">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <Representation id="a1" bandwidth="64000"><BaseURL>live.m4a</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        XCTAssertEqual(DASHManifestParser.parse(data: Data(liveMPD.utf8), baseURL: base), .liveUnsupported)
    }

    func testDASHSegmentTimelineOpenEndedRepeatMinusOneAndTemplateOverrides() {
        let base = URL(string: "https://cdn.example.com/dash/manifest.mpd")!
        let mpd = """
        <MPD type="static" mediaPresentationDuration="PT12S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="48000" startNumber="5" />
              <Representation id="a1" bandwidth="64000">
                <SegmentTemplate timescale="1" startNumber="1" media="$$seg$$-$Number%03d$.m4s">
                  <SegmentTimeline>
                    <S t="0" d="4" r="-1" />
                  </SegmentTimeline>
                </SegmentTemplate>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        guard case .audioTrack(let plan) = DASHManifestParser.parse(data: Data(mpd.utf8), baseURL: base) else {
            return XCTFail("Expected DASH audio plan for r=-1 SegmentTimeline")
        }
        XCTAssertEqual(plan.segments.map(\.url.absoluteString), [
            "https://cdn.example.com/dash/$seg$-001.m4s",
            "https://cdn.example.com/dash/$seg$-002.m4s",
            "https://cdn.example.com/dash/$seg$-003.m4s"
        ])
    }

    // MARK: - WebBrowserWaveformService Strategy Tests

    func testEligibilityRejectsOverTenMinutesLiveAndAds() {
        XCTAssertTrue(WebBrowserWaveformService.isEligible(duration: 600, isLive: false, isAdPlaying: false, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 600.1, isLive: false, isAdPlaying: false, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 120, isLive: true, isAdPlaying: false, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 15, isLive: false, isAdPlaying: true, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 120, isLive: false, isAdPlaying: false, isVideo: false))
    }

    func testServicePrefersObservedDASHOverYTDLPAndCachesInMemoryOnly() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let mpdURL = URL(string: "https://stream.example.com/video/manifest.mpd")!
        let audioURL = URL(string: "https://stream.example.com/video/audio48.wav")!
        let mpdXML = """
        <MPD type="static" mediaPresentationDuration="PT2S">
          <Period>
            <AdaptationSet mimeType="audio/wav">
              <Representation id="a48" bandwidth="48000">
                <BaseURL>audio48.wav</BaseURL>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var fetchCount = 0
            var ytDLPCount = 0
        }
        let counter = Counter()

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                counter.lock.withLock { counter.ytDLPCount += 1 }
                return wav
            },
            targetSampleCount: 200
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            counter.lock.withLock { counter.fetchCount += 1 }
            guard url == audioURL else { return nil }
            return WebBrowserInMemoryFetchResponse(
                data: wav,
                statusCode: 200,
                mimeType: "audio/wav",
                expectedTotalBytes: Int64(wav.count)
            )
        }

        let manifest = WebBrowserObservedManifest(
            url: mpdURL,
            mimeType: "application/dash+xml",
            body: Data(mpdXML.utf8),
            headers: ["Referer": "https://stream.example.com/watch"],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://stream.example.com/watch")!,
            mediaSrc: "blob:https://stream.example.com/abc",
            browserDuration: 2.0,
            observedManifests: [manifest],
            fetcher: fetcher
        )

        let first = await service.analyze(request)
        XCTAssertEqual(first?.source, .browserManifestDASH)
        XCTAssertEqual(first?.waveform.samples.count, 200)
        XCTAssertEqual(counter.lock.withLock { counter.ytDLPCount }, 0)
        XCTAssertEqual(counter.lock.withLock { counter.fetchCount }, 1)

        // Second call hits in-memory session cache without fetching again.
        let second = await service.analyze(request)
        XCTAssertEqual(second?.source, .cache)
        XCTAssertEqual(second?.waveform, first?.waveform)
        XCTAssertEqual(counter.lock.withLock { counter.fetchCount }, 1)
    }

    func testServiceDecryptsAES128HLSInMemoryWithoutYTDLP() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let key = Data(repeating: 0x5A, count: 16)
        let iv = WebBrowserWaveformService.mediaSequenceIV(7)
        let encrypted = Self.encryptAES128CBC(data: wav, key: key, iv: iv)

        let m3u8URL = URL(string: "https://hls.example.com/audio.m3u8")!
        let keyURL = URL(string: "https://hls.example.com/key.bin")!
        let segURL = URL(string: "https://hls.example.com/seg7.wav")!
        let m3u8 = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXTINF:1.5,
        seg7.wav
        #EXT-X-ENDLIST
        """

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp should not run when HLS succeeds")
                return nil
            },
            targetSampleCount: 150
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            if url == keyURL {
                return WebBrowserInMemoryFetchResponse(data: key, statusCode: 200, mimeType: nil, expectedTotalBytes: 16)
            }
            if url == segURL {
                return WebBrowserInMemoryFetchResponse(
                    data: encrypted,
                    statusCode: 200,
                    mimeType: "audio/wav",
                    expectedTotalBytes: Int64(encrypted.count)
                )
            }
            return nil
        }

        let manifest = WebBrowserObservedManifest(
            url: m3u8URL,
            mimeType: "application/vnd.apple.mpegurl",
            body: Data(m3u8.utf8),
            headers: [:],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://hls.example.com/player")!,
            mediaSrc: "blob:https://hls.example.com/xyz",
            browserDuration: 1.5,
            observedManifests: [manifest],
            fetcher: fetcher
        )

        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserManifestHLS)
        XCTAssertEqual(result?.waveform.samples.count, 150)
    }

    func testServiceUsesDirectHTTPMediaBeforeYTDLP() async {
        let wav = Self.makeWAVData(durationSeconds: 1.8)
        let directURL = URL(string: "https://files.example.com/clip.wav")!

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp should not run when direct media succeeds")
                return nil
            },
            targetSampleCount: 180
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            guard url == directURL else { return nil }
            return WebBrowserInMemoryFetchResponse(
                data: wav,
                statusCode: 200,
                mimeType: "audio/wav",
                expectedTotalBytes: Int64(wav.count)
            )
        }

        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://files.example.com/page")!,
            mediaSrc: directURL.absoluteString,
            browserDuration: 1.8,
            observedManifests: [],
            fetcher: fetcher
        )

        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserDirectMedia)
        XCTAssertEqual(result?.waveform.samples.count, 180)
    }

    func testServiceFallsBackToYTDLPForBlobProprietaryStreamAndChecksDuration() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in wav },
            targetSampleCount: 200
        )

        let matching = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!,
            mediaSrc: "blob:https://www.youtube.com/1234",
            browserDuration: 2.0,
            observedManifests: [],
            fetcher: nil
        )
        let ok = await service.analyze(matching)
        XCTAssertEqual(ok?.source, .ytDLPFallback)
        XCTAssertEqual(ok?.waveform.samples.count, 200)

        // Duration mismatch (e.g., wrong track returned for SPA/feed page) is discarded.
        let mismatched = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://www.youtube.com/watch?v=othervideo1")!,
            mediaSrc: "blob:https://www.youtube.com/5678",
            browserDuration: 45.0,
            observedManifests: [],
            fetcher: nil
        )
        let rejected = await service.analyze(mismatched)
        XCTAssertNil(rejected)
    }

    func testDRMManifestSkipsYTDLPFallback() async {
        let mpdURL = URL(string: "https://drm.example.com/manifest.mpd")!
        let drmMPD = """
        <MPD type="static" mediaPresentationDuration="PT30S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
              <Representation id="a1" bandwidth="64000"><BaseURL>audio.m4a</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp fallback should be skipped for confirmed DRM")
                return nil
            }
        )
        let manifest = WebBrowserObservedManifest(
            url: mpdURL,
            mimeType: "application/dash+xml",
            body: Data(drmMPD.utf8),
            headers: [:],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://drm.example.com/watch")!,
            mediaSrc: "blob:https://drm.example.com/1",
            browserDuration: 30.0,
            observedManifests: [manifest],
            fetcher: { _, _, _ in nil }
        )
        let result = await service.analyze(request)
        XCTAssertNil(result)
    }

    func testYTDLPCommandEnforcesZeroDiskAndAudioOnlyBounds() {
        let tools = WebVideoToolPaths(
            ytDLP: URL(fileURLWithPath: "/app/Contents/Helpers/yt-dlp"),
            deno: URL(fileURLWithPath: "/app/Contents/Helpers/deno"),
            ffmpeg: URL(fileURLWithPath: "/app/Contents/Resources/ffmpeg")
        )
        let args = WebBrowserWaveformService.makeYTDLPArguments(
            pageURL: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!,
            tools: tools,
            maxBytes: 25 * 1024 * 1024
        )
        XCTAssertTrue(args.contains("--no-cache-dir"))
        XCTAssertTrue(args.contains("--no-part"))
        XCTAssertTrue(args.contains("--socket-timeout"))
        XCTAssertTrue(args.contains("-"))
        XCTAssertTrue(args.contains("25M"))
        XCTAssertTrue(args.contains(where: { $0.contains("duration<=?600") }))
        XCTAssertTrue(args.contains(where: { $0.contains("vcodec=none") }))
    }

    func testServiceStripsCrossOriginAuthHeadersAndSlicesByteRange200OK() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let prefixPad = Data(repeating: 0x00, count: 64)
        let suffixPad = Data(repeating: 0x00, count: 32)
        let fullBody = prefixPad + wav + suffixPad

        let m3u8URL = URL(string: "https://app.example.com/vod/audio.m3u8")!
        let cdnSegURL = URL(string: "https://cdn-other.example.net/media/blob.wav")!
        let m3u8 = """
        #EXTM3U
        #EXTINF:1.5,
        #EXT-X-BYTERANGE:\(wav.count)@\(prefixPad.count)
        \(cdnSegURL.absoluteString)
        #EXT-X-ENDLIST
        """

        final class HeaderRecorder: @unchecked Sendable {
            let lock = NSLock()
            var captured: [String: String] = [:]
        }
        let recorder = HeaderRecorder()

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp should not run")
                return nil
            },
            targetSampleCount: 150
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, headers, _ in
            guard url == cdnSegURL else { return nil }
            recorder.lock.withLock { recorder.captured = headers }
            // Simulate a server ignoring Range and returning 200 OK with full file.
            return WebBrowserInMemoryFetchResponse(
                data: fullBody,
                statusCode: 200,
                mimeType: "audio/wav",
                expectedTotalBytes: Int64(fullBody.count)
            )
        }

        let manifest = WebBrowserObservedManifest(
            url: m3u8URL,
            mimeType: "application/vnd.apple.mpegurl",
            body: Data(m3u8.utf8),
            headers: [
                "Authorization": "Bearer secret-token",
                "Origin": "https://app.example.com",
                "Referer": "https://app.example.com/watch"
            ],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://app.example.com/watch")!,
            mediaSrc: "blob:https://app.example.com/1",
            browserDuration: 1.5,
            observedManifests: [manifest],
            fetcher: fetcher
        )

        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserManifestHLS)
        XCTAssertEqual(result?.waveform.samples.count, 150)

        let sentHeaders = recorder.lock.withLock { recorder.captured }
        XCTAssertNil(sentHeaders["Authorization"])
        XCTAssertNil(sentHeaders["Origin"])
        XCTAssertEqual(sentHeaders["Referer"], "https://app.example.com/watch")
    }

    func testServicePrefersHLSMasterOverMediaPlaylistAndReusesObservedSubPlaylist() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let masterURL = URL(string: "https://hls.example.com/master.m3u8")!
        let audioListURL = URL(string: "https://hls.example.com/audio.m3u8")!
        let videoListURL = URL(string: "https://hls.example.com/video_1080p.m3u8")!
        let audioSegURL = URL(string: "https://hls.example.com/audio.wav")!

        let masterText = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Main",DEFAULT=YES,URI="audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,AUDIO="a"
        video_1080p.m3u8
        """
        let audioText = """
        #EXTM3U
        #EXTINF:1.5,
        audio.wav
        #EXT-X-ENDLIST
        """
        let videoText = """
        #EXTM3U
        #EXTINF:1.5,
        video_only.bin
        #EXT-X-ENDLIST
        """

        final class FetchLog: @unchecked Sendable {
            let lock = NSLock()
            var urls: [URL] = []
        }
        let log = FetchLog()

        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 150)
        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            log.lock.withLock { log.urls.append(url) }
            if url == audioSegURL {
                return WebBrowserInMemoryFetchResponse(data: wav, statusCode: 200, mimeType: "audio/wav", expectedTotalBytes: Int64(wav.count))
            }
            return nil
        }

        let now = Date()
        let manifests = [
            WebBrowserObservedManifest(url: masterURL, mimeType: "application/vnd.apple.mpegurl", body: Data(masterText.utf8), headers: [:], observedAt: now.addingTimeInterval(-2)),
            WebBrowserObservedManifest(url: audioListURL, mimeType: "application/vnd.apple.mpegurl", body: Data(audioText.utf8), headers: [:], observedAt: now.addingTimeInterval(-1)),
            // Newer video media playlist must NOT be tried ahead of master.
            WebBrowserObservedManifest(url: videoListURL, mimeType: "application/vnd.apple.mpegurl", body: Data(videoText.utf8), headers: [:], observedAt: now)
        ]

        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://hls.example.com/watch")!,
            mediaSrc: "blob:https://hls.example.com/1",
            browserDuration: 1.5,
            observedManifests: manifests,
            fetcher: fetcher
        )
        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserManifestHLS)
        // Reused observed audio.m3u8 without fetching video_only.bin or re-fetching audio.m3u8.
        XCTAssertEqual(log.lock.withLock { log.urls }, [audioSegURL])
    }

    func testDirectMediaAllowsUpTo128MiBCap() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let directURL = URL(string: "https://v.animethemes.moe/AoNoHakoS2-OP1v2.webm")!
        final class CapBox: @unchecked Sendable {
            let lock = NSLock()
            var requestedMaxBytes = 0
        }
        let capBox = CapBox()

        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 150)
        let fetcher: WebBrowserInMemoryFetcher = { url, _, maxBytes in
            guard url == directURL else { return nil }
            capBox.lock.withLock { capBox.requestedMaxBytes = maxBytes }
            return WebBrowserInMemoryFetchResponse(data: wav, statusCode: 200, mimeType: "audio/wav", expectedTotalBytes: Int64(wav.count))
        }
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://animethemes.moe/anime/ao_no_hako_season_2/OP1v2")!,
            mediaSrc: directURL.absoluteString,
            browserDuration: 1.5,
            observedManifests: [],
            fetcher: fetcher
        )
        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserDirectMedia)
        XCTAssertEqual(capBox.lock.withLock { capBox.requestedMaxBytes }, 128 * 1024 * 1024)
        XCTAssertEqual(WebBrowserWaveformService.maxAudioPayloadBytes, 50 * 1024 * 1024)
    }

    @MainActor
    func testFragmentJumpAndMinorDurationJitterPreserveLoadedWaveform() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[98] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 98)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange("https://example.com/watch?v=1", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 0.5, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://example.com/1"
        ], for: tab.id)

        let deadline = Date().addingTimeInterval(3.0)
        while deck.browserWaveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let revAfterLoad = tab.waveformRevision
        XCTAssertGreaterThan(revAfterLoad, 0)

        // Fragment jump (#t=1) and minor duration jitter (2.0 -> 2.1) must keep waveform intact.
        browser.handleAddressChange("https://example.com/watch?v=1#t=1", for: tab.id)
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 1.0, "duration": 2.1, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://example.com/1"
        ], for: tab.id)
        try? await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(tab.waveformRevision, revAfterLoad)
        XCTAssertNotNil(deck.browserWaveformData)
    }

    // MARK: - Tab + DeckLink + PlayerViewModel Integration

    @MainActor
    func testRoutedTabPopulatesDeckWaveformAndUpdatesMetalRenderPosition() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in wav },
            targetSampleCount: 200
        )
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[99] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 99)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))

        // Report a 2-second video playing at 1.0s.
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": false, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 1.0, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://www.youtube.com/test"
        ], for: tab.id)

        // Wait for background analysis + deck link refresh.
        let deadline = Date().addingTimeInterval(3.0)
        while deck.browserWaveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(deck.browserWaveformData?.samples.count, 200)
        XCTAssertFalse(deck.isBrowserWaveformLoading)
        XCTAssertEqual(deck.renderSnapshot().normalizedPosition, 0.5, accuracy: 0.05)

        // Ad playback hides waveform; navigation clears it.
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 2.0, "duration": 15.0, "isLive": false,
            "isAdPlaying": true, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://www.youtube.com/ad"
        ], for: tab.id)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(deck.browserWaveformData)
    }
}
