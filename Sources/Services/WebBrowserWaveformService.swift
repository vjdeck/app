import CommonCrypto
import Darwin
import Foundation

struct WebBrowserInMemoryFetchResponse: Sendable {
    let data: Data
    let statusCode: Int
    let mimeType: String?
    let expectedTotalBytes: Int64
}

/// Fetches an http(s) resource purely into RAM (zero disk cache, preserving the tab's cookies).
typealias WebBrowserInMemoryFetcher = @Sendable (
    _ url: URL,
    _ headers: [String: String],
    _ maxBytes: Int
) async -> WebBrowserInMemoryFetchResponse?

struct WebBrowserObservedManifest: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case hls
        case dash
    }

    let url: URL
    let mimeType: String
    let body: Data
    let headers: [String: String]
    let observedAt: Date

    var kind: Kind? {
        let lowerMime = mimeType.lowercased()
        if lowerMime.contains("mpegurl") { return .hls }
        if lowerMime.contains("dash+xml") { return .dash }

        let lowerPath = url.path.lowercased()
        if lowerPath.hasSuffix(".m3u8") { return .hls }
        if lowerPath.hasSuffix(".mpd") { return .dash }

        if let prefix = (String(data: body.prefix(256), encoding: .utf8)
            ?? String(data: body.prefix(256), encoding: .isoLatin1))?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            if prefix.hasPrefix("#EXTM3U") { return .hls }
            if prefix.contains("<MPD") { return .dash }
        }
        return nil
    }
}

struct WebBrowserWaveformRequest: Sendable {
    let pageURL: URL
    let mediaSrc: String?
    let browserDuration: Double
    let observedManifests: [WebBrowserObservedManifest]
    let fetcher: WebBrowserInMemoryFetcher?
    let activeSourceID: Int

    init(
        pageURL: URL,
        mediaSrc: String?,
        browserDuration: Double,
        observedManifests: [WebBrowserObservedManifest],
        fetcher: WebBrowserInMemoryFetcher?,
        activeSourceID: Int = 0
    ) {
        self.pageURL = pageURL
        self.mediaSrc = mediaSrc
        self.browserDuration = browserDuration
        self.observedManifests = observedManifests
        self.fetcher = fetcher
        self.activeSourceID = activeSourceID
    }
}

struct WebBrowserWaveformAnalysisResult: Sendable {
    enum Source: Equatable, Sendable {
        case cache
        case browserManifestDASH
        case browserManifestHLS
        case browserDirectMedia
        case ytDLPFallback

        var debugLabel: String {
            switch self {
            case .cache: return "Cache"
            case .browserManifestDASH: return "DASH"
            case .browserManifestHLS: return "HLS"
            case .browserDirectMedia: return "Direct"
            case .ytDLPFallback: return "yt-dlp"
            }
        }
    }

    let waveform: WaveformData
    let source: Source
    let elapsedSeconds: Double

    init(waveform: WaveformData, source: Source, elapsedSeconds: Double = 0) {
        self.waveform = waveform
        self.source = source
        self.elapsedSeconds = elapsedSeconds
    }
}

/// Analyzes waveforms for <=10-minute web browser videos purely in RAM (zero disk files).
///
/// Strategy order:
/// 1. Browser-first (CEF observed HLS/DASH manifests + direct `<video src>`), using the tab's
///    in-memory zero-cache fetcher so logged-in / `yt-dlp`-unsupported sites work quickly.
/// 2. Bundled `yt-dlp` + `deno` low-bitrate audio-only stdout pipe fallback for proprietary
///    streaming platforms (e.g. YouTube SABR) or oversized direct MP4s.
final class WebBrowserWaveformService: @unchecked Sendable {
    static let shared = WebBrowserWaveformService()

    static let maxDurationSeconds: Double = 600.0
    static let maxAudioPayloadBytes: Int = 50 * 1024 * 1024
    static let maxDirectMediaPayloadBytes: Int = 128 * 1024 * 1024
    static let maxManifestBytes: Int = 2 * 1024 * 1024
    static let maxConcurrentSegmentFetches: Int = 3
    static let targetSampleCount: Int = 5_000
    static let maxSessionCacheEntries: Int = 32

    typealias YTDLPAudioFetcher = @Sendable (_ pageURL: URL, _ maxBytes: Int) async -> Data?

    private struct CacheKey: Hashable {
        let pageURL: String
        let mediaSrc: String
        let activeSourceID: Int
        let roundedDuration: Int
    }

    private let cacheLock = NSLock()
    private var cache: [CacheKey: WaveformData] = [:]
    private var cacheOrder: [CacheKey] = []

    private let ytDLPFetcher: YTDLPAudioFetcher
    private let targetSampleCount: Int

    init(
        ytDLPFetcher: YTDLPAudioFetcher? = nil,
        targetSampleCount: Int = WebBrowserWaveformService.targetSampleCount
    ) {
        self.ytDLPFetcher = ytDLPFetcher ?? Self.defaultYTDLPFetcher
        self.targetSampleCount = targetSampleCount
    }

    static func isEligible(duration: Double, isLive: Bool, isAdPlaying: Bool, isVideo: Bool) -> Bool {
        isVideo && !isLive && !isAdPlaying && duration.isFinite && duration > 0 && duration <= maxDurationSeconds
    }

    static func isDurationCompatible(decoded: Double, browser: Double) -> Bool {
        guard decoded.isFinite, browser.isFinite, decoded > 0, browser > 0 else { return false }
        let tolerance = max(2.5, browser * 0.06)
        return abs(decoded - browser) <= tolerance
    }

    static func cacheKey(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0
    ) -> String {
        let normalizedPage = stripFragment(from: pageURL).absoluteString
        let isHTTPMedia = directHTTPMediaURL(from: mediaSrc) != nil
        let normalizedSrc = isHTTPMedia ? stripFragment(from: mediaSrc ?? "") : ""
        let scopedSourceID = isHTTPMedia ? 0 : activeSourceID
        let roundedDuration = safeRoundedDuration(duration)
        if scopedSourceID != 0 {
            return "\(normalizedPage)|\(normalizedSrc)|src:\(scopedSourceID)|\(roundedDuration)"
        }
        return "\(normalizedPage)|\(normalizedSrc)|\(roundedDuration)"
    }

    func cachedWaveform(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0
    ) -> WaveformData? {
        guard duration.isFinite, duration > 0 else { return nil }
        let key = makeCacheKey(
            pageURL: pageURL,
            mediaSrc: mediaSrc,
            duration: duration,
            activeSourceID: activeSourceID
        )
        return lookupCache(key)
    }

    func clearSessionCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheOrder.removeAll()
        cacheLock.unlock()
    }

    func analyze(_ request: WebBrowserWaveformRequest) async -> WebBrowserWaveformAnalysisResult? {
        guard !Task.isCancelled,
              request.browserDuration.isFinite,
              request.browserDuration > 0,
              request.browserDuration <= Self.maxDurationSeconds else {
            return nil
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let key = makeCacheKey(
            pageURL: request.pageURL,
            mediaSrc: request.mediaSrc,
            duration: request.browserDuration,
            activeSourceID: request.activeSourceID
        )
        if let cached = lookupCache(key) {
            return WebBrowserWaveformAnalysisResult(
                waveform: cached,
                source: .cache,
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
            )
        }

        var sawDRMManifest = false

        // Strategy B-1: Observed standard HLS / DASH manifests from CEF.
        if let fetcher = request.fetcher, !request.observedManifests.isEmpty {
            let outcome = await tryObservedManifests(
                request.observedManifests,
                browserDuration: request.browserDuration,
                fetcher: fetcher
            )
            switch outcome {
            case .success(let result):
                storeCache(result.waveform, for: key)
                return WebBrowserWaveformAnalysisResult(
                    waveform: result.waveform,
                    source: result.source,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
            case .drmProtected:
                sawDRMManifest = true
            case .unavailable:
                break
            }
        }
        guard !Task.isCancelled else { return nil }

        // Strategy B-2: Direct HTTP(S) <video src="https://..."> within payload cap.
        // Still try direct media even if an observed manifest reported DRM (e.g., unrelated ad/preview).
        if let fetcher = request.fetcher,
           let directURL = Self.directHTTPMediaURL(from: request.mediaSrc) {
            if let waveform = await tryDirectMedia(
                url: directURL,
                referer: request.pageURL,
                browserDuration: request.browserDuration,
                fetcher: fetcher
            ) {
                storeCache(waveform, for: key)
                return WebBrowserWaveformAnalysisResult(
                    waveform: waveform,
                    source: .browserDirectMedia,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
            }
        }
        guard !Task.isCancelled else { return nil }

        // Confirmed DRM on a duration-compatible manifest: skip yt-dlp fallback.
        if sawDRMManifest {
            return nil
        }

        // Strategy A: Bundled yt-dlp + deno low-bitrate audio-only stdout pipe fallback.
        if let scheme = request.pageURL.scheme?.lowercased(),
           scheme == "https" || scheme == "http",
           let audioData = await ytDLPFetcher(request.pageURL, Self.maxAudioPayloadBytes),
           !Task.isCancelled {
            if let waveform = decodeAndBuildWaveform(
                from: audioData,
                browserDuration: request.browserDuration
            ) {
                storeCache(waveform, for: key)
                return WebBrowserWaveformAnalysisResult(
                    waveform: waveform,
                    source: .ytDLPFallback,
                    elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
                )
            }
        }

        return nil
    }

    // MARK: - Strategy B-1: Observed Manifests

    private enum ManifestOutcome {
        case success(WebBrowserWaveformAnalysisResult)
        case drmProtected
        case unavailable
    }

    private static func effectivePort(for url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// Keeps `Authorization` and `Origin` headers only when `targetURL` shares the exact same
    /// origin `(scheme, host, port)` as `manifestURL`, preventing cross-origin credential leakage
    /// and CDN 403 rejections.
    static func filteredReplayHeaders(
        _ headers: [String: String],
        manifestURL: URL,
        targetURL: URL
    ) -> [String: String] {
        let sameOrigin: Bool = {
            guard let mScheme = manifestURL.scheme?.lowercased(),
                  let tScheme = targetURL.scheme?.lowercased(),
                  let mHost = manifestURL.host?.lowercased(),
                  let tHost = targetURL.host?.lowercased() else {
                return false
            }
            return mScheme == tScheme &&
                mHost == tHost &&
                effectivePort(for: manifestURL) == effectivePort(for: targetURL)
        }()
        if sameOrigin { return headers }
        return headers.filter { key, _ in
            let lower = key.lowercased()
            return lower != "authorization" && lower != "origin"
        }
    }

    private static func decodePlaylistText(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func isManifestDurationCompatible(declared: Double?, browser: Double) -> Bool {
        guard let declared else { return true }
        guard declared.isFinite, declared > 0 else { return false }
        let tolerance = max(4.0, browser * 0.12)
        return abs(declared - browser) <= tolerance
    }

    private static func extractHLSDeclaredDuration(from text: String) -> Double? {
        var total: Double = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXTINF:") {
                let body = line.dropFirst("#EXTINF:".count)
                let numPart = body.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                if let dur = Double(numPart), dur.isFinite, dur > 0 {
                    total += dur
                }
            }
        }
        return total > 0 ? total : nil
    }

    private final class DASHDurationExtractor: NSObject, XMLParserDelegate {
        private(set) var presentationDuration: Double?
        private(set) var periodDuration: Double?
        private var sawFirstPeriod = false

        var declaredDuration: Double? {
            presentationDuration ?? periodDuration
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            if name == "MPD", let raw = attributeDict["mediaPresentationDuration"] {
                presentationDuration = DASHManifestParser.parseISO8601Duration(raw)
                if presentationDuration != nil {
                    parser.abortParsing()
                }
            } else if name == "Period", !sawFirstPeriod {
                sawFirstPeriod = true
                if let raw = attributeDict["duration"] {
                    periodDuration = DASHManifestParser.parseISO8601Duration(raw)
                }
                parser.abortParsing()
            }
        }
    }

    private static func extractDASHDeclaredDuration(from data: Data) -> Double? {
        let extractor = DASHDurationExtractor()
        let parser = XMLParser(data: data)
        parser.delegate = extractor
        _ = parser.parse()
        return extractor.declaredDuration
    }

    private func tryObservedManifests(
        _ manifests: [WebBrowserObservedManifest],
        browserDuration: Double,
        fetcher: @escaping WebBrowserInMemoryFetcher
    ) async -> ManifestOutcome {
        // Index observed manifests by fragment-free URL (newest wins) to reuse sub-playlists
        // without redundant network fetches.
        var observedByURL: [String: WebBrowserObservedManifest] = [:]
        for manifest in manifests {
            let key = Self.stripFragment(from: manifest.url).absoluteString
            if let existing = observedByURL[key] {
                if manifest.observedAt > existing.observedAt {
                    observedByURL[key] = manifest
                }
            } else {
                observedByURL[key] = manifest
            }
        }

        enum ClassifiedManifest {
            case dash(WebBrowserObservedManifest)
            case hlsMaster(
                manifest: WebBrowserObservedManifest,
                audioPlaylistURL: URL?,
                lowestVariantURL: URL?,
                lowestBandwidth: Int?,
                isAudioOnly: Bool
            )
            case hlsMedia(manifest: WebBrowserObservedManifest, plan: ResolvedStreamPlan)
            case hlsDRM(manifest: WebBrowserObservedManifest, declaredDuration: Double?)

            // Tier 0: DASH, Tier 1: HLS Master, Tier 2: HLS Media / DRM
            var tier: Int {
                switch self {
                case .dash: return 0
                case .hlsMaster: return 1
                case .hlsMedia, .hlsDRM: return 2
                }
            }

            var observedAt: Date {
                switch self {
                case .dash(let m),
                     .hlsMaster(let m, _, _, _, _),
                     .hlsMedia(let m, _),
                     .hlsDRM(let m, _):
                    return m.observedAt
                }
            }
        }

        var classified: [ClassifiedManifest] = []
        classified.reserveCapacity(manifests.count)

        for manifest in manifests {
            guard let kind = manifest.kind else { continue }
            switch kind {
            case .dash:
                classified.append(.dash(manifest))
            case .hls:
                guard let text = Self.decodePlaylistText(manifest.body) else { continue }
                switch HLSManifestParser.parse(text: text, baseURL: manifest.url) {
                case .master(let audioPlaylistURL, let lowestVariantURL, let lowestBandwidth, let isAudioOnly):
                    classified.append(.hlsMaster(
                        manifest: manifest,
                        audioPlaylistURL: audioPlaylistURL,
                        lowestVariantURL: lowestVariantURL,
                        lowestBandwidth: lowestBandwidth,
                        isAudioOnly: isAudioOnly
                    ))
                case .media(let plan):
                    classified.append(.hlsMedia(manifest: manifest, plan: plan))
                case .drmProtected:
                    let declared = Self.extractHLSDeclaredDuration(from: text)
                    classified.append(.hlsDRM(manifest: manifest, declaredDuration: declared))
                case .liveUnsupported, .invalid:
                    break
                }
            }
        }

        // Prefer DASH first, then HLS Master, then standalone HLS Media; newest first within each tier.
        classified.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            return lhs.observedAt > rhs.observedAt
        }

        var sawDRM = false
        var attemptedObservedMediaURLs: Set<String> = []

        for entry in classified {
            if Task.isCancelled { return .unavailable }

            switch entry {
            case .dash(let manifest):
                switch DASHManifestParser.parse(data: manifest.body, baseURL: manifest.url) {
                case .drmProtected:
                    let declared = Self.extractDASHDeclaredDuration(from: manifest.body)
                    if Self.isManifestDurationCompatible(declared: declared, browser: browserDuration) {
                        sawDRM = true
                    }
                case .audioTrack(let plan):
                    if let waveform = await executeStreamPlan(
                        plan,
                        headers: manifest.headers,
                        manifestURL: manifest.url,
                        browserDuration: browserDuration,
                        fetcher: fetcher
                    ) {
                        return .success(WebBrowserWaveformAnalysisResult(
                            waveform: waveform,
                            source: .browserManifestDASH
                        ))
                    }
                case .liveUnsupported, .noAudioTrack, .invalid:
                    break
                }

            case .hlsMaster(let manifest, let audioPlaylistURL, let lowestVariantURL, let lowestBandwidth, let isAudioOnly):
                struct SubPlaylistCandidate {
                    let url: URL
                    let isAudioOnly: Bool
                    let bandwidthBps: Int?
                }
                var candidates: [SubPlaylistCandidate] = []
                if let audioURL = audioPlaylistURL {
                    let audioBandwidth = (lowestVariantURL == audioURL) ? lowestBandwidth : nil
                    candidates.append(SubPlaylistCandidate(
                        url: audioURL,
                        isAudioOnly: true,
                        bandwidthBps: audioBandwidth
                    ))
                }
                if let variantURL = lowestVariantURL, variantURL != audioPlaylistURL {
                    candidates.append(SubPlaylistCandidate(
                        url: variantURL,
                        isAudioOnly: isAudioOnly && audioPlaylistURL == nil,
                        bandwidthBps: lowestBandwidth
                    ))
                }

                for candidate in candidates {
                    if Task.isCancelled { return .unavailable }
                    if !candidate.isAudioOnly, let bps = candidate.bandwidthBps, bps > 0,
                       Double(bps) * browserDuration / 8.0 > Double(Self.maxAudioPayloadBytes) * 1.15 {
                        continue
                    }

                    let lookupKey = Self.stripFragment(from: candidate.url).absoluteString
                    let subData: Data
                    let subBaseHeaders: [String: String]
                    let subOriginURL: URL

                    if let observedSub = observedByURL[lookupKey] {
                        attemptedObservedMediaURLs.insert(lookupKey)
                        subData = observedSub.body
                        if !observedSub.headers.isEmpty {
                            subBaseHeaders = observedSub.headers
                            subOriginURL = observedSub.url
                        } else {
                            subBaseHeaders = manifest.headers
                            subOriginURL = manifest.url
                        }
                    } else {
                        let reqHeaders = Self.filteredReplayHeaders(
                            manifest.headers,
                            manifestURL: manifest.url,
                            targetURL: candidate.url
                        )
                        guard let subResp = await fetcher(candidate.url, reqHeaders, Self.maxManifestBytes) else {
                            continue
                        }
                        subData = subResp.data
                        subBaseHeaders = manifest.headers
                        subOriginURL = manifest.url
                    }

                    guard let subText = Self.decodePlaylistText(subData) else { continue }
                    switch HLSManifestParser.parse(text: subText, baseURL: candidate.url) {
                    case .drmProtected:
                        let declared = Self.extractHLSDeclaredDuration(from: subText)
                        if Self.isManifestDurationCompatible(declared: declared, browser: browserDuration) {
                            sawDRM = true
                        }
                    case .media(let mediaPlan):
                        let resolvedPlan = ResolvedStreamPlan(
                            isAudioOnly: candidate.isAudioOnly,
                            estimatedBandwidthBps: candidate.bandwidthBps,
                            declaredDuration: mediaPlan.declaredDuration,
                            initSegment: mediaPlan.initSegment,
                            segments: mediaPlan.segments
                        )
                        if let waveform = await executeStreamPlan(
                            resolvedPlan,
                            headers: subBaseHeaders,
                            manifestURL: subOriginURL,
                            browserDuration: browserDuration,
                            fetcher: fetcher
                        ) {
                            return .success(WebBrowserWaveformAnalysisResult(
                                waveform: waveform,
                                source: .browserManifestHLS
                            ))
                        }
                    case .master, .liveUnsupported, .invalid:
                        break
                    }
                }

            case .hlsMedia(let manifest, let plan):
                let mediaKey = Self.stripFragment(from: manifest.url).absoluteString
                if attemptedObservedMediaURLs.contains(mediaKey) {
                    continue
                }
                if let waveform = await executeStreamPlan(
                    plan,
                    headers: manifest.headers,
                    manifestURL: manifest.url,
                    browserDuration: browserDuration,
                    fetcher: fetcher
                ) {
                    return .success(WebBrowserWaveformAnalysisResult(
                        waveform: waveform,
                        source: .browserManifestHLS
                    ))
                }

            case .hlsDRM(_, let declaredDuration):
                if Self.isManifestDurationCompatible(declared: declaredDuration, browser: browserDuration) {
                    sawDRM = true
                }
            }
        }

        return sawDRM ? .drmProtected : .unavailable
    }

    private func executeStreamPlan(
        _ plan: ResolvedStreamPlan,
        headers: [String: String],
        manifestURL: URL,
        browserDuration: Double,
        fetcher: @escaping WebBrowserInMemoryFetcher
    ) async -> WaveformData? {
        guard !Task.isCancelled, !plan.segments.isEmpty else { return nil }

        if let declared = plan.declaredDuration {
            guard declared <= Self.maxDurationSeconds + 15.0 else { return nil }
            let tolerance = max(4.0, browserDuration * 0.12)
            guard abs(declared - browserDuration) <= tolerance else { return nil }
        }
        if let bps = plan.estimatedBandwidthBps, bps > 0 {
            let estimatedBytes = Double(bps) * browserDuration / 8.0
            guard estimatedBytes <= Double(Self.maxAudioPayloadBytes) * 1.15 else { return nil }
        }

        let budget = ByteBudget(limit: Self.maxAudioPayloadBytes)

        // Pre-fetch unique AES-128 keys for both init segment and media segments first.
        var keyCache: [URL: Data] = [:]
        var refsNeedingKeys: [MediaSegmentReference] = []
        if let initRef = plan.initSegment {
            refsNeedingKeys.append(initRef)
        }
        refsNeedingKeys.append(contentsOf: plan.segments)

        for ref in refsNeedingKeys {
            if let enc = ref.encryption, keyCache[enc.keyURL] == nil {
                guard !Task.isCancelled else { return nil }
                let keyHeaders = Self.filteredReplayHeaders(
                    headers,
                    manifestURL: manifestURL,
                    targetURL: enc.keyURL
                )
                guard let keyResp = await fetcher(enc.keyURL, keyHeaders, 1024),
                      keyResp.data.count == kCCKeySizeAES128 else {
                    return nil
                }
                keyCache[enc.keyURL] = keyResp.data
            }
        }

        // Fetch optional initialization segment (e.g. fMP4 init.mp4), decrypting if encrypted.
        var initData: Data?
        if let initRef = plan.initSegment {
            guard let rawInit = await fetchSegment(
                initRef,
                baseHeaders: headers,
                manifestURL: manifestURL,
                budget: budget,
                fetcher: fetcher
            ) else {
                return nil
            }
            if let enc = initRef.encryption, let key = keyCache[enc.keyURL] {
                guard let decrypted = Self.decryptAES128CBC(
                    data: rawInit,
                    key: key,
                    iv: enc.iv ?? Self.mediaSequenceIV(initRef.mediaSequence)
                ) else {
                    return nil
                }
                initData = decrypted
            } else {
                initData = rawInit
            }
        }

        // Fetch media segments with bounded concurrency and shared RAM budget.
        let segmentCount = plan.segments.count
        var segmentDatas = Array<Data?>(repeating: nil, count: segmentCount)
        let keySnapshot = keyCache

        let fetchSucceeded = await withTaskGroup(of: (Int, Data?).self, returning: Bool.self) { group in
            var nextIndex = 0
            let initialBatch = min(Self.maxConcurrentSegmentFetches, segmentCount)
            for _ in 0..<initialBatch {
                let idx = nextIndex
                nextIndex += 1
                let ref = plan.segments[idx]
                group.addTask {
                    guard let raw = await self.fetchSegment(
                        ref,
                        baseHeaders: headers,
                        manifestURL: manifestURL,
                        budget: budget,
                        fetcher: fetcher
                    ) else {
                        return (idx, nil)
                    }
                    if let enc = ref.encryption, let key = keySnapshot[enc.keyURL] {
                        guard let decrypted = Self.decryptAES128CBC(
                            data: raw,
                            key: key,
                            iv: enc.iv ?? Self.mediaSequenceIV(ref.mediaSequence)
                        ) else {
                            return (idx, nil)
                        }
                        return (idx, decrypted)
                    }
                    return (idx, raw)
                }
            }

            while let (idx, data) = await group.next() {
                guard let data, !Task.isCancelled else {
                    group.cancelAll()
                    return false
                }
                segmentDatas[idx] = data

                if nextIndex < segmentCount {
                    let nextIdx = nextIndex
                    nextIndex += 1
                    let ref = plan.segments[nextIdx]
                    group.addTask {
                        guard let raw = await self.fetchSegment(
                            ref,
                            baseHeaders: headers,
                            manifestURL: manifestURL,
                            budget: budget,
                            fetcher: fetcher
                        ) else {
                            return (nextIdx, nil)
                        }
                        if let enc = ref.encryption, let key = keySnapshot[enc.keyURL] {
                            guard let decrypted = Self.decryptAES128CBC(
                                data: raw,
                                key: key,
                                iv: enc.iv ?? Self.mediaSequenceIV(ref.mediaSequence)
                            ) else {
                                return (nextIdx, nil)
                            }
                            return (nextIdx, decrypted)
                        }
                        return (nextIdx, raw)
                    }
                }
            }
            return true
        }

        guard fetchSucceeded, !Task.isCancelled else { return nil }
        let orderedSegments = segmentDatas.compactMap { $0 }
        guard orderedSegments.count == segmentCount else { return nil }

        guard let decoded = try? InMemoryAudioDecoder.decodeSegments(
            initSegment: initData,
            segments: orderedSegments
        ) else {
            return nil
        }

        guard Self.isDurationCompatible(decoded: decoded.duration, browser: browserDuration) else {
            return nil
        }
        return WaveformExtractor().generateWaveform(
            from: decoded.samples,
            duration: decoded.duration,
            targetSampleCount: targetSampleCount
        )
    }

    private func fetchSegment(
        _ ref: MediaSegmentReference,
        baseHeaders: [String: String],
        manifestURL: URL,
        budget: ByteBudget,
        fetcher: WebBrowserInMemoryFetcher
    ) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let remaining = budget.remainingBytes()
        guard remaining > 0 else { return nil }

        var reqHeaders = Self.filteredReplayHeaders(
            baseHeaders,
            manifestURL: manifestURL,
            targetURL: ref.url
        )
        if let byteRange = ref.byteRange {
            if byteRange.offset < 0 || byteRange.length <= 0 || byteRange.length > Int64(remaining) {
                return nil
            }
            reqHeaders["Range"] = byteRange.headerValue
        }

        guard let response = await fetcher(ref.url, reqHeaders, remaining),
              !response.data.isEmpty else {
            return nil
        }

        let payload: Data
        if let byteRange = ref.byteRange {
            if response.statusCode == 206 {
                payload = response.data
            } else if response.statusCode == 200 {
                let (end64, overflow) = byteRange.offset.addingReportingOverflow(byteRange.length)
                guard !overflow,
                      byteRange.offset >= 0,
                      end64 <= Int64(response.data.count),
                      let start = Int(exactly: byteRange.offset),
                      let end = Int(exactly: end64) else {
                    return nil
                }
                let startIndex = response.data.index(response.data.startIndex, offsetBy: start)
                let endIndex = response.data.index(response.data.startIndex, offsetBy: end)
                payload = Data(response.data[startIndex..<endIndex])
            } else {
                return nil
            }
        } else {
            guard response.statusCode == 200 || response.statusCode == 206 else {
                return nil
            }
            payload = response.data
        }

        guard !payload.isEmpty, budget.consume(payload.count) else {
            return nil
        }
        return payload
    }

    // MARK: - Strategy B-2: Direct HTTP(S) Media URL

    private static func directHTTPMediaURL(from mediaSrc: String?) -> URL? {
        guard let mediaSrc, !mediaSrc.isEmpty,
              let url = URL(string: mediaSrc),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    private func tryDirectMedia(
        url: URL,
        referer: URL,
        browserDuration: Double,
        fetcher: WebBrowserInMemoryFetcher
    ) async -> WaveformData? {
        guard !Task.isCancelled else { return nil }
        let headers = ["Referer": referer.absoluteString]
        guard let response = await fetcher(url, headers, Self.maxDirectMediaPayloadBytes),
              !response.data.isEmpty,
              !Task.isCancelled else {
            return nil
        }
        return decodeAndBuildWaveform(from: response.data, browserDuration: browserDuration)
    }

    // MARK: - Decoding & Waveform Extraction

    private func decodeAndBuildWaveform(from data: Data, browserDuration: Double) -> WaveformData? {
        guard !Task.isCancelled,
              let decoded = try? InMemoryAudioDecoder.decodeMonoPCM(from: data),
              !Task.isCancelled,
              Self.isDurationCompatible(decoded: decoded.duration, browser: browserDuration) else {
            return nil
        }
        return WaveformExtractor().generateWaveform(
            from: decoded.samples,
            duration: decoded.duration,
            targetSampleCount: targetSampleCount
        )
    }

    // MARK: - Strategy A: Bundled yt-dlp Audio-Only Stdout Pipe

    static func makeYTDLPArguments(pageURL: URL, tools: WebVideoToolPaths, maxBytes: Int) -> [String] {
        let maxMB = max(1, maxBytes / (1024 * 1024))
        // Prefer lowest-bitrate fullband Opus first (tiny ~3-4 MB for 10 min, clean 3-band FFT),
        // then any audio-only stream without video, with a bounded fallback for generic extractors
        // that only expose muxed or unknown-codec streams (still capped by --max-filesize & RAM).
        let audioFormat = [
            "worstaudio[vcodec=none][acodec^=opus]",
            "worstaudio[vcodec=none][acodec!=none]",
            "bestaudio[vcodec=none][abr<=96]",
            "bestaudio[vcodec=none]",
            "worst[acodec!=none][filesize<=\(maxMB)M]",
            "best[vcodec=unknown][acodec=unknown]"
        ].joined(separator: "/")

        return [
            "--no-playlist",
            "--playlist-items", "1",
            "--ignore-config",
            "--no-plugin-dirs",
            "--no-color",
            "--no-cache-dir",
            "--no-part",
            "--quiet",
            "--no-warnings",
            "--socket-timeout", "15",
            "--break-match-filters", "!is_live & live_status!=?is_upcoming & duration<=?600",
            "--max-filesize", "\(maxMB)M",
            "--js-runtimes", "deno:\(tools.deno.path)",
            "--format", audioFormat,
            "--output", "-",
            pageURL.absoluteString
        ]
    }

    private static func defaultYTDLPFetcher(pageURL: URL, maxBytes: Int) async -> Data? {
        guard !Task.isCancelled,
              let tools = try? WebVideoToolLocator.bundledTools() else {
            return nil
        }
        let args = makeYTDLPArguments(pageURL: pageURL, tools: tools, maxBytes: maxBytes)
        return await runProcessStdoutInMemory(
            executableURL: tools.ytDLP,
            arguments: args,
            maxBytes: maxBytes
        )
    }

    /// Runs a subprocess and captures stdout purely into RAM up to `maxBytes`.
    /// Immediately terminates the subprocess on overflow, wall-clock timeout, or task cancellation.
    static func runProcessStdoutInMemory(
        executableURL: URL,
        arguments: [String],
        maxBytes: Int,
        timeoutSeconds: Double = 45.0
    ) async -> Data? {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            var overflowed = false
            var cancelled = false
            var timedOut = false
            var hasStarted = false
            var hasExited = false
            var shouldTerminate = false
            var terminateSent = false
            var pid: pid_t = 0
            var timeoutWorkItem: DispatchWorkItem?
            var killWorkItem: DispatchWorkItem?
        }
        let box = Box()

        // Must be called with `box.lock` held.
        func scheduleTerminateLocked() {
            box.shouldTerminate = true
            guard box.hasStarted, !box.hasExited, !box.terminateSent else { return }
            box.terminateSent = true
            let targetPID = box.pid
            process.terminate()
            let killItem = DispatchWorkItem {
                box.lock.lock()
                let shouldForceKill = box.hasStarted && !box.hasExited && targetPID > 0 && process.isRunning
                box.killWorkItem = nil
                if shouldForceKill {
                    kill(targetPID, SIGKILL)
                }
                box.lock.unlock()
            }
            box.killWorkItem = killItem
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5, execute: killItem)
        }

        return await withTaskCancellationHandler {
            if Task.isCancelled { return nil }
            return await withCheckedContinuation { continuation in
                let drainGroup = DispatchGroup()

                process.terminationHandler = { proc in
                    box.lock.lock()
                    box.hasExited = true
                    box.timeoutWorkItem?.cancel()
                    box.timeoutWorkItem = nil
                    box.killWorkItem?.cancel()
                    box.killWorkItem = nil
                    box.lock.unlock()

                    drainGroup.notify(queue: .global(qos: .utility)) {
                        try? stdoutPipe.fileHandleForReading.close()
                        try? stderrPipe.fileHandleForReading.close()
                        box.lock.lock()
                        let ok = proc.terminationStatus == 0
                            && !box.overflowed
                            && !box.cancelled
                            && !box.timedOut
                            && !box.data.isEmpty
                        let result: Data? = ok ? box.data : nil
                        box.data.removeAll(keepingCapacity: false)
                        box.lock.unlock()
                        continuation.resume(returning: result)
                    }
                }

                var started = false
                box.lock.lock()
                if Task.isCancelled {
                    box.cancelled = true
                    box.shouldTerminate = true
                }
                if !box.cancelled && !box.shouldTerminate {
                    drainGroup.enter()
                    drainGroup.enter()
                    do {
                        try process.run()
                        box.hasStarted = true
                        box.pid = process.processIdentifier
                        started = true
                        if timeoutSeconds.isFinite && timeoutSeconds > 0 {
                            let timeoutItem = DispatchWorkItem {
                                box.lock.lock()
                                box.timedOut = true
                                scheduleTerminateLocked()
                                box.lock.unlock()
                            }
                            box.timeoutWorkItem = timeoutItem
                            DispatchQueue.global(qos: .utility).asyncAfter(
                                deadline: .now() + timeoutSeconds,
                                execute: timeoutItem
                            )
                        }
                    } catch {
                        drainGroup.leave()
                        drainGroup.leave()
                        started = false
                    }
                }
                box.lock.unlock()

                if !started {
                    process.terminationHandler = nil
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    continuation.resume(returning: nil)
                    return
                }

                // Close parent's write ends so EOF arrives promptly if child exits early.
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                DispatchQueue.global(qos: .utility).async {
                    defer { drainGroup.leave() }
                    let reader = stdoutPipe.fileHandleForReading
                    while let chunk = (try? reader.read(upToCount: 64 * 1024)), !chunk.isEmpty {
                        box.lock.lock()
                        if box.cancelled || box.overflowed || box.timedOut {
                            scheduleTerminateLocked()
                        } else if box.data.count + chunk.count > maxBytes {
                            box.overflowed = true
                            box.data.removeAll(keepingCapacity: false)
                            scheduleTerminateLocked()
                        } else {
                            box.data.append(chunk)
                        }
                        box.lock.unlock()
                    }
                }

                DispatchQueue.global(qos: .utility).async {
                    defer { drainGroup.leave() }
                    let reader = stderrPipe.fileHandleForReading
                    while let chunk = (try? reader.read(upToCount: 16 * 1024)), !chunk.isEmpty {}
                }

                if Task.isCancelled {
                    box.lock.lock()
                    box.cancelled = true
                    scheduleTerminateLocked()
                    box.lock.unlock()
                }
            }
        } onCancel: {
            box.lock.lock()
            box.cancelled = true
            scheduleTerminateLocked()
            box.lock.unlock()
        }
    }

    // MARK: - AES-128-CBC (Standard HLS VOD Encryption, Non-DRM)

    static func mediaSequenceIV(_ sequence: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        var seq = UInt64(max(0, sequence)).bigEndian
        withUnsafeBytes(of: &seq) { src in
            for i in 0..<8 {
                bytes[8 + i] = src[i]
            }
        }
        return Data(bytes)
    }

    static func decryptAES128CBC(data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128, !data.isEmpty else {
            return nil
        }
        var outBytes = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLength: size_t = 0
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                iv.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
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
        guard status == kCCSuccess else { return nil }
        return Data(outBytes.prefix(outLength))
    }

    // MARK: - In-Memory Session Cache (Zero Disk Persistence)

    private static func stripFragment(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url
        }
        components.fragment = nil
        return components.url ?? url
    }

    private static func stripFragment(from urlString: String) -> String {
        if let url = URL(string: urlString) {
            return stripFragment(from: url).absoluteString
        }
        if let hashIndex = urlString.firstIndex(of: "#") {
            return String(urlString[..<hashIndex])
        }
        return urlString
    }

    private static func safeRoundedDuration(_ duration: Double) -> Int {
        guard duration.isFinite else { return -1 }
        let clamped = max(Double(Int.min / 2), min(Double(Int.max / 2), duration.rounded()))
        return Int(clamped)
    }

    private func makeCacheKey(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        activeSourceID: Int = 0
    ) -> CacheKey {
        let normalizedPage = Self.stripFragment(from: pageURL).absoluteString
        let isHTTPMedia = Self.directHTTPMediaURL(from: mediaSrc) != nil
        let normalizedSrc = isHTTPMedia ? Self.stripFragment(from: mediaSrc ?? "") : ""
        let scopedSourceID = isHTTPMedia ? 0 : activeSourceID
        return CacheKey(
            pageURL: normalizedPage,
            mediaSrc: normalizedSrc,
            activeSourceID: scopedSourceID,
            roundedDuration: Self.safeRoundedDuration(duration)
        )
    }

    private func lookupCache(_ key: CacheKey) -> WaveformData? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let value = cache[key] else { return nil }
        if let idx = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: idx)
            cacheOrder.append(key)
        }
        return value
    }

    private func storeCache(_ waveform: WaveformData, for key: CacheKey) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cache[key] = waveform
        if let idx = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: idx)
        }
        cacheOrder.append(key)
        while cacheOrder.count > Self.maxSessionCacheEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    private final class ByteBudget: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var used: Int = 0

        init(limit: Int) {
            self.limit = limit
        }

        func remainingBytes() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return max(0, limit - used)
        }

        func consume(_ count: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard used + count <= limit else { return false }
            used += count
            return true
        }
    }
}
