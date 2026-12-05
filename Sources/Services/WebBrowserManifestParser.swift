import Foundation

/// Represents a byte range (`start...end`, inclusive) for HTTP `Range: bytes=start-end`.
struct MediaByteRange: Equatable, Sendable {
    let offset: Int64
    let length: Int64

    var headerValue: String {
        let safeOffset = max(Int64(0), offset)
        let safeLength = max(Int64(1), length)
        let (end, overflow) = safeOffset.addingReportingOverflow(safeLength - 1)
        return "bytes=\(safeOffset)-\(overflow ? Int64.max : end)"
    }
}

struct MediaMapSegment: Equatable, Sendable {
    let url: URL
    let byteRange: MediaByteRange?
    let encryption: HLSEncryptionKey?
    let mediaSequence: Int

    var asSegmentReference: MediaSegmentReference {
        MediaSegmentReference(
            url: url,
            byteRange: byteRange,
            encryption: encryption,
            mediaSequence: mediaSequence
        )
    }
}

struct MediaSegmentReference: Equatable, Sendable {
    let url: URL
    let byteRange: MediaByteRange?
    let encryption: HLSEncryptionKey?
    let mediaSequence: Int
    let mapSegment: MediaMapSegment?

    init(
        url: URL,
        byteRange: MediaByteRange? = nil,
        encryption: HLSEncryptionKey? = nil,
        mediaSequence: Int = 0,
        mapSegment: MediaMapSegment? = nil
    ) {
        self.url = url
        self.byteRange = byteRange
        self.encryption = encryption
        self.mediaSequence = mediaSequence
        self.mapSegment = mapSegment
    }
}

struct HLSEncryptionKey: Equatable, Sendable {
    let keyURL: URL
    let iv: Data?
}

/// Resolved media track plan produced by HLS/DASH manifest parsers.
struct ResolvedStreamPlan: Equatable, Sendable {
    let isAudioOnly: Bool
    let estimatedBandwidthBps: Int?
    let declaredDuration: Double?
    let initSegment: MediaSegmentReference?
    let segments: [MediaSegmentReference]
}

enum HLSParseResult: Equatable, Sendable {
    case master(audioPlaylistURL: URL?, lowestVariantURL: URL?, lowestVariantBandwidth: Int?, isAudioOnly: Bool)
    case media(ResolvedStreamPlan)
    case liveUnsupported
    case drmProtected
    case invalid
}

enum DASHParseResult: Equatable, Sendable {
    case audioTrack(ResolvedStreamPlan)
    case liveUnsupported
    case drmProtected
    case noAudioTrack
    case invalid
}

// MARK: - HLS (.m3u8) Parser

enum HLSManifestParser {
    static func parse(text: String, baseURL: URL) -> HLSParseResult {
        let cleanedText: String
        if text.unicodeScalars.first == "\u{FEFF}" {
            let afterBOM = text.unicodeScalars.index(after: text.unicodeScalars.startIndex)
            cleanedText = String(text[afterBOM...])
        } else {
            cleanedText = text
        }
        let rawLines = cleanedText.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard rawLines.first(where: { !$0.isEmpty })?.hasPrefix("#EXTM3U") == true else {
            return .invalid
        }

        let isMaster = rawLines.contains {
            $0.hasPrefix("#EXT-X-STREAM-INF:") || $0.hasPrefix("#EXT-X-MEDIA:")
        }
        if isMaster {
            return parseMaster(lines: rawLines, baseURL: baseURL)
        }
        return parseMedia(lines: rawLines, baseURL: baseURL)
    }

    private static func parseMaster(lines: [String], baseURL: URL) -> HLSParseResult {
        struct AudioRendition {
            let url: URL
            let isDefault: Bool
            let isAutoSelect: Bool
            let isDescriptive: Bool
        }
        struct Variant {
            let url: URL
            let bandwidth: Int
            let hasAudioOnly: Bool
        }

        var audioRenditions: [AudioRendition] = []
        var variants: [Variant] = []
        var pendingStreamInf: [String: String]?

        for line in lines where !line.isEmpty {
            if line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                if attrs["TYPE"]?.uppercased() == "AUDIO",
                   let uri = attrs["URI"], !uri.isEmpty,
                   let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    let characteristics = (attrs["CHARACTERISTICS"] ?? "").lowercased()
                    let name = (attrs["NAME"] ?? "").lowercased()
                    let isDescriptive = characteristics.contains("describes-video")
                        || name.contains("description")
                    audioRenditions.append(AudioRendition(
                        url: resolved,
                        isDefault: attrs["DEFAULT"]?.uppercased() == "YES",
                        isAutoSelect: attrs["AUTOSELECT"]?.uppercased() == "YES",
                        isDescriptive: isDescriptive
                    ))
                }
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingStreamInf = parseAttributeList(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if !line.hasPrefix("#"), let attrs = pendingStreamInf {
                pendingStreamInf = nil
                guard let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL else { continue }
                let bandwidth = Int(attrs["AVERAGE-BANDWIDTH"] ?? attrs["BANDWIDTH"] ?? "") ?? Int.max
                let codecs = (attrs["CODECS"] ?? "").lowercased()
                let hasVideoRes = attrs["RESOLUTION"] != nil
                let isAudioOnly = !hasVideoRes && !codecs.isEmpty && !codecs.contains("avc")
                    && !codecs.contains("hvc") && !codecs.contains("hev")
                    && !codecs.contains("vp0") && !codecs.contains("vp9")
                    && !codecs.contains("av01")
                variants.append(Variant(url: resolved, bandwidth: bandwidth, hasAudioOnly: isAudioOnly))
            }
        }

        let lowestVariant = variants.min(by: { $0.bandwidth < $1.bandwidth })
        let lowestVariantURL = lowestVariant?.url
        let lowestVariantBandwidth = lowestVariant.flatMap { $0.bandwidth == Int.max ? nil : $0.bandwidth }

        // Prefer dedicated non-descriptive audio rendition (only use descriptive audio if no variants exist).
        let sortedAudio = audioRenditions.sorted { lhs, rhs in
            if lhs.isDescriptive != rhs.isDescriptive { return !lhs.isDescriptive }
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            if lhs.isAutoSelect != rhs.isAutoSelect { return lhs.isAutoSelect }
            return false
        }
        if let bestAudio = sortedAudio.first, (!bestAudio.isDescriptive || variants.isEmpty) {
            return .master(
                audioPlaylistURL: bestAudio.url,
                lowestVariantURL: lowestVariantURL,
                lowestVariantBandwidth: lowestVariantBandwidth,
                isAudioOnly: true
            )
        }

        // Next prefer audio-only STREAM-INF variants if declared.
        if let audioVariant = variants.filter(\.hasAudioOnly).min(by: { $0.bandwidth < $1.bandwidth }) {
            return .master(
                audioPlaylistURL: audioVariant.url,
                lowestVariantURL: lowestVariantURL,
                lowestVariantBandwidth: lowestVariantBandwidth,
                isAudioOnly: true
            )
        }

        // Otherwise choose lowest-bandwidth muxed variant.
        guard let lowest = lowestVariant else {
            return .invalid
        }
        return .master(
            audioPlaylistURL: nil,
            lowestVariantURL: lowest.url,
            lowestVariantBandwidth: lowestVariantBandwidth,
            isAudioOnly: false
        )
    }

    private static func parseMedia(lines: [String], baseURL: URL) -> HLSParseResult {
        var hasEndList = false
        var isVOD = false
        var mediaSequence = 0
        var segmentIndex = 0
        var totalDuration: Double = 0
        var activeMapSegment: MediaMapSegment?
        var segments: [MediaSegmentReference] = []
        var currentEncryption: HLSEncryptionKey?
        var pendingByteRangeSpec: (length: Int64, explicitOffset: Int64?)?
        var lastByteRangeURL: URL?
        var lastByteRangeEnd: Int64 = 0
        var sawExtInf = false

        for line in lines where !line.isEmpty {
            if line == "#EXT-X-ENDLIST" {
                hasEndList = true
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                let value = line.dropFirst("#EXT-X-PLAYLIST-TYPE:".count).uppercased()
                if value == "VOD" { isVOD = true }
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let value = String(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count))
                mediaSequence = Int(value) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    currentEncryption = nil
                } else if method == "AES-128" {
                    if let keyFormat = attrs["KEYFORMAT"],
                       keyFormat.lowercased() != "identity" {
                        return .drmProtected
                    }
                    guard let uri = attrs["URI"], !uri.isEmpty,
                          let keyURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL,
                          let scheme = keyURL.scheme?.lowercased(),
                          scheme == "http" || scheme == "https" else {
                        return .drmProtected
                    }
                    let iv: Data?
                    if let rawIV = attrs["IV"] {
                        guard let parsedIV = parseHexIV(rawIV) else {
                            return .invalid
                        }
                        iv = parsedIV
                    } else {
                        iv = nil
                    }
                    currentEncryption = HLSEncryptionKey(keyURL: keyURL, iv: iv)
                } else {
                    // SAMPLE-AES / SAMPLE-AES-CTR / SAMPLE-AES-CENC = DRM
                    return .drmProtected
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                // RFC 8216 §4.3.2.5 requires an explicit IV when a Media Initialization Section is encrypted.
                if let encryption = currentEncryption, encryption.iv == nil {
                    return .invalid
                }
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-MAP:".count)))
                guard let uri = attrs["URI"], !uri.isEmpty,
                      let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL else {
                    return .invalid
                }
                let mapRange: MediaByteRange?
                if let rawRange = attrs["BYTERANGE"] {
                    guard let parsedRange = parseByteRange(rawRange, previousEnd: 0) else {
                        return .invalid
                    }
                    mapRange = parsedRange
                } else {
                    mapRange = nil
                }
                activeMapSegment = MediaMapSegment(
                    url: resolved,
                    byteRange: mapRange,
                    encryption: currentEncryption,
                    mediaSequence: mediaSequence
                )
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let spec = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                guard let parsedSpec = parseByteRangeSpec(spec) else {
                    return .invalid
                }
                pendingByteRangeSpec = parsedSpec
            } else if line.hasPrefix("#EXTINF:") {
                let body = line.dropFirst("#EXTINF:".count)
                let numPart = body.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                if let dur = Double(numPart), dur.isFinite, dur > 0 {
                    totalDuration += dur
                }
                sawExtInf = true
            } else if !line.hasPrefix("#") && sawExtInf {
                sawExtInf = false
                let byteRangeSpec = pendingByteRangeSpec
                pendingByteRangeSpec = nil
                let (seq, seqOverflow) = mediaSequence.addingReportingOverflow(segmentIndex)
                guard !seqOverflow else { return .invalid }
                segmentIndex += 1
                guard let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL else {
                    return .invalid
                }
                let range: MediaByteRange?
                if let spec = byteRangeSpec {
                    let offset: Int64
                    if let explicitOffset = spec.explicitOffset {
                        offset = explicitOffset
                    } else {
                        // RFC 8216 §4.3.2.2: implicit byte-range requires continuity on the exact same resource URI.
                        guard lastByteRangeURL == resolved else {
                            return .invalid
                        }
                        offset = lastByteRangeEnd
                    }
                    let (end, endOverflow) = offset.addingReportingOverflow(spec.length)
                    guard offset >= 0, !endOverflow else {
                        return .invalid
                    }
                    range = MediaByteRange(offset: offset, length: spec.length)
                    lastByteRangeURL = resolved
                    lastByteRangeEnd = end
                } else {
                    range = nil
                    lastByteRangeURL = nil
                }
                segments.append(MediaSegmentReference(
                    url: resolved,
                    byteRange: range,
                    encryption: currentEncryption,
                    mediaSequence: seq,
                    mapSegment: activeMapSegment
                ))
            }
        }

        guard !segments.isEmpty else { return .invalid }
        if !hasEndList && !isVOD {
            return .liveUnsupported
        }
        let sharedInitSegment: MediaSegmentReference?
        if let firstMap = segments.first?.mapSegment,
           segments.allSatisfy({ $0.mapSegment == firstMap }) {
            sharedInitSegment = firstMap.asSegmentReference
        } else {
            sharedInitSegment = nil
        }
        return .media(ResolvedStreamPlan(
            isAudioOnly: false,
            estimatedBandwidthBps: nil,
            declaredDuration: totalDuration.isFinite && totalDuration > 0 ? totalDuration : nil,
            initSegment: sharedInitSegment,
            segments: segments
        ))
    }

    static func parseAttributeList(_ input: String) -> [String: String] {
        var result: [String: String] = [:]
        var idx = input.startIndex
        while idx < input.endIndex {
            while idx < input.endIndex && (input[idx] == "," || input[idx] == " ") {
                idx = input.index(after: idx)
            }
            guard idx < input.endIndex else { break }
            let keyStart = idx
            while idx < input.endIndex && input[idx] != "=" {
                idx = input.index(after: idx)
            }
            guard idx < input.endIndex else { break }
            let key = String(input[keyStart..<idx]).trimmingCharacters(in: .whitespaces)
            idx = input.index(after: idx) // skip '='
            guard idx < input.endIndex else { break }
            let value: String
            if input[idx] == "\"" {
                idx = input.index(after: idx)
                let valStart = idx
                while idx < input.endIndex && input[idx] != "\"" {
                    idx = input.index(after: idx)
                }
                value = String(input[valStart..<idx])
                if idx < input.endIndex { idx = input.index(after: idx) }
            } else {
                let valStart = idx
                while idx < input.endIndex && input[idx] != "," {
                    idx = input.index(after: idx)
                }
                value = String(input[valStart..<idx]).trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    private static func parseByteRangeSpec(_ spec: String) -> (length: Int64, explicitOffset: Int64?)? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first,
              let length = Int64(first),
              length > 0 else {
            return nil
        }
        if parts.count == 2 {
            guard let parsedOffset = Int64(parts[1]),
                  parsedOffset >= 0,
                  !parsedOffset.addingReportingOverflow(length).overflow else {
                return nil
            }
            return (length: length, explicitOffset: parsedOffset)
        }
        return (length: length, explicitOffset: nil)
    }

    private static func parseByteRange(_ spec: String, previousEnd: Int64) -> MediaByteRange? {
        guard let parsed = parseByteRangeSpec(spec) else { return nil }
        let offset = parsed.explicitOffset ?? previousEnd
        guard offset >= 0,
              !offset.addingReportingOverflow(parsed.length).overflow else {
            return nil
        }
        return MediaByteRange(offset: offset, length: parsed.length)
    }

    private static func parseHexIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.lowercased().hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
        guard !hex.isEmpty, hex.count <= 32,
              hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        if hex.count < 32 {
            hex = String(repeating: "0", count: 32 - hex.count) + hex
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(16)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return Data(bytes)
    }
}

// MARK: - DASH (.mpd) Parser

enum DASHManifestParser {
    static func parse(data: Data, baseURL: URL) -> DASHParseResult {
        let delegate = MPDXMLDelegate(baseURL: baseURL)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return .invalid }
        return delegate.buildResult()
    }

    static func parseISO8601Duration(_ raw: String) -> Double? {
        let str = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard str.hasPrefix("P") else { return nil }
        var total: Double = 0
        var inTime = false
        var numberBuffer = ""
        var matchedAny = false

        for ch in str.dropFirst() {
            if ch == "T" {
                inTime = true
                continue
            }
            if ch.isNumber || ch == "." {
                numberBuffer.append(ch)
                continue
            }
            guard let value = Double(numberBuffer), value.isFinite else { return nil }
            numberBuffer = ""
            matchedAny = true
            switch (inTime, ch) {
            case (false, "D"): total += value * 86_400
            case (true, "H"): total += value * 3_600
            case (true, "M"): total += value * 60
            case (true, "S"): total += value
            default: return nil
            }
        }
        return matchedAny && total.isFinite && total > 0 ? total : nil
    }

    private final class MPDXMLDelegate: NSObject, XMLParserDelegate {
        struct SegmentTimelineEntry {
            let t: Int64?
            let d: Int64
            let r: Int
        }

        struct SegmentTemplateInfo {
            var media: String?
            var initialization: String?
            var timescale: Int64?
            var duration: Int64?
            var startNumber: Int?
            var timeline: [SegmentTimelineEntry] = []
        }

        struct SegmentListInfo {
            var initializationURL: String?
            var initializationRange: String?
            var mediaURLs: [(url: String, range: String?)] = []
        }

        struct RepresentationInfo {
            var id: String = ""
            var bandwidth: Int = Int.max
            var mimeType: String?
            var codecs: String?
            var baseURLs: [String] = []
            var segmentTemplate: SegmentTemplateInfo?
            var segmentList: SegmentListInfo?
            var hasDRM: Bool = false
        }

        struct AdaptationSetInfo {
            var mimeType: String?
            var contentType: String?
            var baseURLs: [String] = []
            var segmentTemplate: SegmentTemplateInfo?
            var segmentList: SegmentListInfo?
            var representations: [RepresentationInfo] = []
            var hasDRM: Bool = false
        }

        private let baseURL: URL
        private var isValidMPD = false
        private var isDynamic = false
        private var presentationDuration: Double?
        private var mpdBaseURLs: [String] = []
        private var periodBaseURLs: [String] = []
        private var periodDuration: Double?
        private var periodCount = 0
        private var adaptationSets: [AdaptationSetInfo] = []

        private var elementStack: [String] = []
        private var textBuffer = ""
        private var currentAdaptation: AdaptationSetInfo?
        private var currentRep: RepresentationInfo?
        private var currentTemplate: SegmentTemplateInfo?
        private var currentSegmentList: SegmentListInfo?
        private var inAdaptation = false
        private var inRepresentation = false
        private var inPeriod = false

        init(baseURL: URL) {
            self.baseURL = baseURL
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            elementStack.append(name)
            textBuffer = ""

            switch name {
            case "MPD":
                isValidMPD = true
                if attributeDict["type"]?.lowercased() == "dynamic" {
                    isDynamic = true
                }
                if let dur = attributeDict["mediaPresentationDuration"] {
                    presentationDuration = DASHManifestParser.parseISO8601Duration(dur)
                }
            case "Period":
                periodCount += 1
                if periodCount == 1 {
                    inPeriod = true
                    if let dur = attributeDict["duration"] {
                        periodDuration = DASHManifestParser.parseISO8601Duration(dur)
                    }
                }
            case "AdaptationSet" where inPeriod && periodCount == 1:
                inAdaptation = true
                currentAdaptation = AdaptationSetInfo(
                    mimeType: attributeDict["mimeType"],
                    contentType: attributeDict["contentType"]
                )
            case "Representation" where inAdaptation:
                inRepresentation = true
                currentRep = RepresentationInfo(
                    id: attributeDict["id"] ?? "",
                    bandwidth: Int(attributeDict["bandwidth"] ?? "") ?? Int.max,
                    mimeType: attributeDict["mimeType"],
                    codecs: attributeDict["codecs"]
                )
            case "ContentProtection":
                let scheme = (attributeDict["schemeIdUri"] ?? "").lowercased()
                // Ignore empty/clear markers; mark real DRM systems.
                if !scheme.isEmpty && !scheme.contains("clearkey") {
                    if inRepresentation {
                        currentRep?.hasDRM = true
                    } else if inAdaptation {
                        currentAdaptation?.hasDRM = true
                    }
                }
            case "SegmentTemplate" where inAdaptation:
                currentTemplate = SegmentTemplateInfo(
                    media: attributeDict["media"],
                    initialization: attributeDict["initialization"],
                    timescale: attributeDict["timescale"].flatMap(Int64.init),
                    duration: attributeDict["duration"].flatMap(Int64.init),
                    startNumber: attributeDict["startNumber"].flatMap(Int.init)
                )
            case "S" where currentTemplate != nil:
                if let d = attributeDict["d"].flatMap(Int64.init), d > 0 {
                    let t = attributeDict["t"].flatMap(Int64.init)
                    let r = Int(attributeDict["r"] ?? "") ?? 0
                    currentTemplate?.timeline.append(SegmentTimelineEntry(t: t, d: d, r: r))
                }
            case "SegmentList" where inAdaptation:
                currentSegmentList = SegmentListInfo()
            case "Initialization" where currentSegmentList != nil:
                currentSegmentList?.initializationURL = attributeDict["sourceURL"]
                currentSegmentList?.initializationRange = attributeDict["range"]
            case "SegmentURL" where currentSegmentList != nil:
                if let media = attributeDict["media"] {
                    currentSegmentList?.mediaURLs.append((url: media, range: attributeDict["mediaRange"]))
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if elementStack.last == "BaseURL" {
                textBuffer.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            switch name {
            case "BaseURL":
                let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if inRepresentation {
                        currentRep?.baseURLs.append(trimmed)
                    } else if inAdaptation {
                        currentAdaptation?.baseURLs.append(trimmed)
                    } else if inPeriod {
                        periodBaseURLs.append(trimmed)
                    } else {
                        mpdBaseURLs.append(trimmed)
                    }
                }
            case "SegmentTemplate":
                if let tmpl = currentTemplate {
                    if inRepresentation {
                        currentRep?.segmentTemplate = tmpl
                    } else if inAdaptation {
                        currentAdaptation?.segmentTemplate = tmpl
                    }
                    currentTemplate = nil
                }
            case "SegmentList":
                if let list = currentSegmentList {
                    if inRepresentation {
                        currentRep?.segmentList = list
                    } else if inAdaptation {
                        currentAdaptation?.segmentList = list
                    }
                    currentSegmentList = nil
                }
            case "Representation" where inRepresentation:
                if let rep = currentRep {
                    currentAdaptation?.representations.append(rep)
                }
                currentRep = nil
                inRepresentation = false
            case "AdaptationSet" where inAdaptation:
                if let adaptation = currentAdaptation {
                    adaptationSets.append(adaptation)
                }
                currentAdaptation = nil
                inAdaptation = false
            case "Period" where inPeriod:
                inPeriod = false
            default:
                break
            }
            if !elementStack.isEmpty { elementStack.removeLast() }
            textBuffer = ""
        }

        func buildResult() -> DASHParseResult {
            guard isValidMPD else { return .invalid }
            if isDynamic { return .liveUnsupported }
            if periodCount > 1 { return .invalid }

            let totalDuration = presentationDuration ?? periodDuration

            var sawAudioSet = false
            var sawDRMOnAudio = false
            var candidates: [(AdaptationSetInfo, RepresentationInfo)] = []

            for set in adaptationSets {
                for rep in set.representations {
                    let mime = (rep.mimeType ?? set.mimeType ?? "").lowercased()
                    let contentType = (set.contentType ?? "").lowercased()
                    let isAudio = mime.hasPrefix("audio/") || contentType == "audio"
                    guard isAudio else { continue }
                    sawAudioSet = true
                    if set.hasDRM || rep.hasDRM {
                        sawDRMOnAudio = true
                        continue
                    }
                    candidates.append((set, rep))
                }
            }

            if candidates.isEmpty {
                if sawDRMOnAudio { return .drmProtected }
                return sawAudioSet ? .invalid : .noAudioTrack
            }

            // Pick lowest-bandwidth audio representation.
            candidates.sort { $0.1.bandwidth < $1.1.bandwidth }

            for (set, rep) in candidates {
                let resolvedBase = resolveChainedBaseURL(
                    root: baseURL,
                    mpd: mpdBaseURLs.first,
                    period: periodBaseURLs.first,
                    adaptation: set.baseURLs.first,
                    representation: rep.baseURLs.first
                )

                if let plan = buildPlan(
                    set: set,
                    rep: rep,
                    resolvedBase: resolvedBase,
                    totalDuration: totalDuration
                ) {
                    return .audioTrack(plan)
                }
            }

            return .invalid
        }

        private func buildPlan(
            set: AdaptationSetInfo,
            rep: RepresentationInfo,
            resolvedBase: URL,
            totalDuration: Double?
        ) -> ResolvedStreamPlan? {
            let bandwidth = rep.bandwidth == Int.max ? nil : rep.bandwidth

            // 1. SegmentTemplate
            if let tmpl = mergedTemplate(adaptation: set.segmentTemplate, rep: rep.segmentTemplate),
               let mediaTemplate = tmpl.media {
                let timescale = tmpl.timescale ?? 1
                let startNumber = tmpl.startNumber ?? 1

                let initRef: MediaSegmentReference? = tmpl.initialization.flatMap { initTmpl in
                    let expanded = expandTemplate(initTmpl, repID: rep.id, bandwidth: rep.bandwidth, number: nil, time: nil)
                    guard let url = URL(string: expanded, relativeTo: resolvedBase)?.absoluteURL else { return nil }
                    return MediaSegmentReference(url: url)
                }

                var segments: [MediaSegmentReference] = []
                var computedDuration: Double?

                if !tmpl.timeline.isEmpty {
                    var currentTime: Int64 = 0
                    var segNumber = startNumber
                    var totalTicks: Int64 = 0
                    for (entryIndex, entry) in tmpl.timeline.enumerated() {
                        if let t = entry.t {
                            guard t >= 0 else { return nil }
                            currentTime = t
                        }
                        let repeats: Int
                        if entry.r < 0 {
                            if entryIndex + 1 < tmpl.timeline.count {
                                guard let nextT = tmpl.timeline[entryIndex + 1].t,
                                      nextT > currentTime else {
                                    return nil
                                }
                                let (delta, deltaOverflow) = nextT.subtractingReportingOverflow(currentTime)
                                guard !deltaOverflow, delta > 0 else { return nil }
                                let segCount = (delta - 1) / entry.d + 1
                                guard segCount >= 1, segCount <= 2_000 else { return nil }
                                repeats = Int(segCount - 1)
                            } else {
                                guard let totalDuration, totalDuration.isFinite, totalDuration > 0, timescale > 0 else {
                                    return nil
                                }
                                let endTicksDouble = totalDuration * Double(timescale)
                                guard endTicksDouble.isFinite,
                                      endTicksDouble > 0,
                                      endTicksDouble <= Double(Int64.max / 2) else {
                                    return nil
                                }
                                let endTicks = Int64(endTicksDouble.rounded())
                                let (remainingTicks, remOverflow) = endTicks.subtractingReportingOverflow(currentTime)
                                guard !remOverflow else { return nil }
                                let count64: Int64
                                if remainingTicks <= 0 {
                                    count64 = 1
                                } else {
                                    count64 = (remainingTicks - 1) / entry.d + 1
                                }
                                guard count64 >= 1, count64 <= 2_000 else { return nil }
                                repeats = Int(count64 - 1)
                            }
                        } else {
                            repeats = entry.r
                            guard repeats < 2_000 else { return nil }
                        }

                        for _ in 0...repeats {
                            let expanded = expandTemplate(
                                mediaTemplate,
                                repID: rep.id,
                                bandwidth: rep.bandwidth,
                                number: segNumber,
                                time: currentTime
                            )
                            if let url = URL(string: expanded, relativeTo: resolvedBase)?.absoluteURL {
                                segments.append(MediaSegmentReference(url: url, mediaSequence: segNumber))
                            }
                            if segments.count > 2_000 { return nil }
                            let (nextTime, timeOverflow) = currentTime.addingReportingOverflow(entry.d)
                            let (nextTotalTicks, ticksOverflow) = totalTicks.addingReportingOverflow(entry.d)
                            let (nextSegNumber, numOverflow) = segNumber.addingReportingOverflow(1)
                            guard !timeOverflow, !ticksOverflow, !numOverflow else { return nil }
                            currentTime = nextTime
                            totalTicks = nextTotalTicks
                            segNumber = nextSegNumber
                        }
                    }
                    if timescale > 0 && totalTicks > 0 {
                        computedDuration = Double(totalTicks) / Double(timescale)
                    }
                } else if let segDur = tmpl.duration, segDur > 0, timescale > 0, let totalDuration, totalDuration.isFinite, totalDuration > 0 {
                    let segSeconds = Double(segDur) / Double(timescale)
                    guard segSeconds.isFinite, segSeconds > 0 else { return nil }
                    let rawCount = totalDuration / segSeconds
                    guard rawCount.isFinite, rawCount > 0, rawCount <= 2_000.0 else { return nil }
                    let count = Int(ceil(rawCount))
                    guard count > 0, count <= 2_000 else { return nil }
                    for i in 0..<count {
                        let (num, numOverflow) = startNumber.addingReportingOverflow(i)
                        let (time, timeOverflow) = Int64(i).multipliedReportingOverflow(by: segDur)
                        guard !numOverflow, !timeOverflow else { return nil }
                        let expanded = expandTemplate(
                            mediaTemplate,
                            repID: rep.id,
                            bandwidth: rep.bandwidth,
                            number: num,
                            time: time
                        )
                        if let url = URL(string: expanded, relativeTo: resolvedBase)?.absoluteURL {
                            segments.append(MediaSegmentReference(url: url, mediaSequence: num))
                        }
                    }
                    computedDuration = totalDuration
                }

                if !segments.isEmpty {
                    return ResolvedStreamPlan(
                        isAudioOnly: true,
                        estimatedBandwidthBps: bandwidth,
                        declaredDuration: totalDuration ?? computedDuration,
                        initSegment: initRef,
                        segments: segments
                    )
                }
            }

            // 2. SegmentList
            if let list = rep.segmentList ?? set.segmentList, !list.mediaURLs.isEmpty {
                let initRange: MediaByteRange?
                if let rawInitRange = list.initializationRange {
                    guard let parsed = parseDASHRange(rawInitRange) else { return nil }
                    initRange = parsed
                } else {
                    initRange = nil
                }
                let initRef: MediaSegmentReference?
                if let raw = list.initializationURL {
                    if let url = URL(string: raw, relativeTo: resolvedBase)?.absoluteURL {
                        initRef = MediaSegmentReference(url: url, byteRange: initRange)
                    } else {
                        initRef = nil
                    }
                } else if let initRange {
                    initRef = MediaSegmentReference(url: resolvedBase, byteRange: initRange)
                } else {
                    initRef = nil
                }
                var segments: [MediaSegmentReference] = []
                segments.reserveCapacity(list.mediaURLs.count)
                for (idx, item) in list.mediaURLs.enumerated() {
                    guard let url = URL(string: item.url, relativeTo: resolvedBase)?.absoluteURL else { continue }
                    let segRange: MediaByteRange?
                    if let rawRange = item.range {
                        guard let parsed = parseDASHRange(rawRange) else { return nil }
                        segRange = parsed
                    } else {
                        segRange = nil
                    }
                    segments.append(MediaSegmentReference(url: url, byteRange: segRange, mediaSequence: idx))
                }
                if !segments.isEmpty {
                    return ResolvedStreamPlan(
                        isAudioOnly: true,
                        estimatedBandwidthBps: bandwidth,
                        declaredDuration: totalDuration,
                        initSegment: initRef,
                        segments: segments
                    )
                }
            }

            // 3. Single-file BaseURL (SegmentBase / progressive audio)
            if set.segmentTemplate == nil && rep.segmentTemplate == nil
                && set.segmentList == nil && rep.segmentList == nil,
               !rep.baseURLs.isEmpty || !set.baseURLs.isEmpty {
                return ResolvedStreamPlan(
                    isAudioOnly: true,
                    estimatedBandwidthBps: bandwidth,
                    declaredDuration: totalDuration,
                    initSegment: nil,
                    segments: [MediaSegmentReference(url: resolvedBase)]
                )
            }

            return nil
        }

        private func mergedTemplate(
            adaptation: SegmentTemplateInfo?,
            rep: SegmentTemplateInfo?
        ) -> SegmentTemplateInfo? {
            guard adaptation != nil || rep != nil else { return nil }
            var merged = adaptation ?? SegmentTemplateInfo()
            if let rep {
                if let media = rep.media { merged.media = media }
                if let initialization = rep.initialization { merged.initialization = initialization }
                if let timescale = rep.timescale { merged.timescale = timescale }
                if let duration = rep.duration { merged.duration = duration }
                if let startNumber = rep.startNumber { merged.startNumber = startNumber }
                if !rep.timeline.isEmpty { merged.timeline = rep.timeline }
            }
            return merged
        }

        private func resolveChainedBaseURL(
            root: URL,
            mpd: String?,
            period: String?,
            adaptation: String?,
            representation: String?
        ) -> URL {
            var current = root
            for component in [mpd, period, adaptation, representation].compactMap({ $0 }) {
                if let next = URL(string: component, relativeTo: current)?.absoluteURL {
                    current = next
                }
            }
            return current
        }

        private func expandTemplate(
            _ template: String,
            repID: String,
            bandwidth: Int,
            number: Int?,
            time: Int64?
        ) -> String {
            var out = ""
            out.reserveCapacity(template.count)
            var idx = template.startIndex
            while idx < template.endIndex {
                let ch = template[idx]
                guard ch == "$" else {
                    out.append(ch)
                    idx = template.index(after: idx)
                    continue
                }

                let nextIdx = template.index(after: idx)
                guard nextIdx < template.endIndex else {
                    out.append("$")
                    break
                }

                if template[nextIdx] == "$" {
                    out.append("$")
                    idx = template.index(after: nextIdx)
                    continue
                }

                if let closeIdx = template[nextIdx...].firstIndex(of: "$") {
                    let token = String(template[nextIdx..<closeIdx])
                    let replacement: String?
                    if token == "RepresentationID" {
                        replacement = repID
                    } else if bandwidth != Int.max,
                              let formatted = formatNumericPlaceholder(token: token, name: "Bandwidth", value: Int64(bandwidth)) {
                        replacement = formatted
                    } else if let number,
                              let formatted = formatNumericPlaceholder(token: token, name: "Number", value: Int64(number)) {
                        replacement = formatted
                    } else if let time,
                              let formatted = formatNumericPlaceholder(token: token, name: "Time", value: time) {
                        replacement = formatted
                    } else {
                        replacement = nil
                    }

                    if let replacement {
                        out.append(replacement)
                        idx = template.index(after: closeIdx)
                        continue
                    }
                }

                out.append("$")
                idx = nextIdx
            }
            return out
        }

        private func formatNumericPlaceholder(token: String, name: String, value: Int64) -> String? {
            if token == name {
                return String(value)
            }
            let prefix = "\(name)%0"
            guard token.hasPrefix(prefix), token.hasSuffix("d") else { return nil }
            let widthStart = token.index(token.startIndex, offsetBy: prefix.count)
            let widthEnd = token.index(before: token.endIndex)
            guard widthStart < widthEnd else { return nil }
            let widthStr = token[widthStart..<widthEnd]
            guard widthStr.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let width = Int(widthStr) else {
                return nil
            }
            let clampedWidth = min(max(width, 1), 32)
            return String(format: "%0*lld", CInt(clampedWidth), value)
        }

        private func parseDASHRange(_ raw: String?) -> MediaByteRange? {
            guard let raw else { return nil }
            let parts = raw.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let start = Int64(parts[0]),
                  let end = Int64(parts[1]),
                  start >= 0, end >= start else { return nil }
            let (diff, subOverflow) = end.subtractingReportingOverflow(start)
            guard !subOverflow else { return nil }
            let (length, addOverflow) = diff.addingReportingOverflow(1)
            guard !addOverflow, length > 0 else { return nil }
            return MediaByteRange(offset: start, length: length)
        }
    }
}
