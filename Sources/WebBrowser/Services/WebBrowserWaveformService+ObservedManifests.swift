import Foundation

extension WebBrowserWaveformService {
    // MARK: - Strategy B-1: Observed Manifests

    enum ManifestOutcome {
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

    func tryObservedManifests(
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
                    if let analyzed = await executeStreamPlan(
                        plan,
                        headers: manifest.headers,
                        manifestURL: manifest.url,
                        browserDuration: browserDuration,
                        fetcher: fetcher
                    ) {
                        return .success(WebBrowserWaveformAnalysisResult(
                            analyzed: analyzed,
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
                    // Relative segment/key URIs resolve against the URL that actually served the
                    // playlist, which differs from `candidate.url` after a redirect.
                    let subPlaylistBaseURL: URL

                    if let observedSub = observedByURL[lookupKey] {
                        attemptedObservedMediaURLs.insert(lookupKey)
                        subData = observedSub.body
                        subPlaylistBaseURL = observedSub.url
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
                        guard let subResp = await fetcher(candidate.url, reqHeaders, Self.maxManifestBytes),
                              subResp.statusCode == 200 else {
                            continue
                        }
                        subData = subResp.data
                        subBaseHeaders = manifest.headers
                        subOriginURL = manifest.url
                        subPlaylistBaseURL = subResp.finalURL ?? candidate.url
                    }

                    guard let subText = Self.decodePlaylistText(subData) else { continue }
                    switch HLSManifestParser.parse(text: subText, baseURL: subPlaylistBaseURL) {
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
                        if let analyzed = await executeStreamPlan(
                            resolvedPlan,
                            headers: subBaseHeaders,
                            manifestURL: subOriginURL,
                            browserDuration: browserDuration,
                            fetcher: fetcher
                        ) {
                            return .success(WebBrowserWaveformAnalysisResult(
                                analyzed: analyzed,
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
                if let analyzed = await executeStreamPlan(
                    plan,
                    headers: manifest.headers,
                    manifestURL: manifest.url,
                    browserDuration: browserDuration,
                    fetcher: fetcher
                ) {
                    return .success(WebBrowserWaveformAnalysisResult(
                        analyzed: analyzed,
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

    // MARK: - Strategy B-2: Direct HTTP(S) Media URL

    static func directHTTPMediaURL(from mediaSrc: String?) -> URL? {
        guard let mediaSrc, !mediaSrc.isEmpty,
              let url = URL(string: mediaSrc),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    func tryDirectMedia(
        url: URL,
        referer: URL,
        browserDuration: Double,
        fetcher: WebBrowserInMemoryFetcher
    ) async -> WebBrowserAnalyzedAudio? {
        guard !Task.isCancelled else { return nil }
        let headers = ["Referer": referer.absoluteString]
        guard let response = await fetcher(url, headers, Self.maxDirectMediaPayloadBytes),
              !response.data.isEmpty,
              Self.isCompleteResourceResponse(response),
              !Task.isCancelled else {
            return nil
        }
        return decodeAndBuildWaveform(from: response.data, browserDuration: browserDuration)
    }

    // MARK: - Strategy B-3: Bilibili Play-Info (DASH Stream List in JSON)

    /// Asks for the whole file within the audio cap. Bilibili's CDN rejects a request without `Range`
    /// (HTTP 567/403), and its Akamai mirrors also reject the open-ended `bytes=0-` and very large
    /// bounds (403) while serving this one as a 206 of the complete file.
    static let bilibiliAudioRangeHeader = "bytes=0-\(maxAudioPayloadBytes - 1)"

    /// Bilibili plays through MSE and gets its DASH streams from JSON (`window.__playinfo__` or the
    /// `playurl` API), never an MPD. Each audio track is one complete fMP4 that the CDN serves only to
    /// ranged requests with a Bilibili `Referer`, so the lowest-bitrate track is fetched whole in one
    /// ranged request, trying its mirrors in order. Play-info seen on this page goes first, then the
    /// player's earlier fetches for this video, newest first within each; play-info for another video
    /// is filtered out by its URLs and, failing that, rejected by duration.
    func tryBilibiliPlayInfo(
        _ playInfos: [WebBrowserObservedPlayInfo],
        pageURL: URL,
        browserDuration: Double,
        fetcher: WebBrowserInMemoryFetcher
    ) async -> WebBrowserAnalyzedAudio? {
        guard BilibiliPlayInfoParser.isBilibiliHost(pageURL.host) else { return nil }
        var candidates: [(info: WebBrowserObservedPlayInfo, match: BilibiliPlayInfoParser.Match)] = []
        for info in playInfos {
            guard let match = info.match(for: pageURL) else { continue }
            candidates.append((info, match))
        }
        candidates.sort { lhs, rhs in
            if lhs.match != rhs.match { return lhs.match < rhs.match }
            return lhs.info.observedAt > rhs.info.observedAt
        }
        let headers = [
            "Range": Self.bilibiliAudioRangeHeader,
            "Referer": Self.stripFragment(from: pageURL).absoluteString
        ]
        var attemptedURLs: Set<String> = []

        for (playInfo, _) in candidates {
            guard !Task.isCancelled else { return nil }
            guard let plan = BilibiliPlayInfoParser.parse(data: playInfo.body),
                  Self.isManifestDurationCompatible(declared: plan.declaredDuration, browser: browserDuration) else {
                continue
            }
            if let bps = plan.bandwidthBps,
               Double(bps) * browserDuration / 8.0 > Double(Self.maxAudioPayloadBytes) * 1.15 {
                continue
            }

            for url in plan.candidateURLs {
                guard !Task.isCancelled else { return nil }
                guard attemptedURLs.insert(url.absoluteString).inserted else { continue }
                guard let response = await fetcher(url, headers, Self.maxAudioPayloadBytes),
                      !response.data.isEmpty,
                      Self.isCompleteResourceResponse(response),
                      !Task.isCancelled else {
                    continue
                }
                if let analyzed = decodeAndBuildWaveform(from: response.data, browserDuration: browserDuration) {
                    return analyzed
                }
                // The mirrors serve the same file: one that does not decode to this video rules out the track.
                break
            }
        }
        return nil
    }
}
