import Foundation

/// UPnP AVTransport 回报的传输状态。
///
/// 固件之间的字符串并不统一 —— 大小写、首尾空白都见过, 还有回 "PAUSED"
/// 这种规范里没有的简写。把它归一成枚举, 上层就不用再拿字符串做判断。
public enum RemoteRendererTransportState: Sendable, Equatable {
    case stopped
    case playing
    case paused
    case transitioning
    case noMediaPresent
    /// 设备没回状态, 或者回了个规范外的值。
    case unknown

    public init(reported: String?) {
        let normalized = (reported ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        switch normalized {
        case "PLAYING": self = .playing
        case "STOPPED": self = .stopped
        case "PAUSED_PLAYBACK", "PAUSED_RECORDING", "PAUSED": self = .paused
        case "TRANSITIONING": self = .transitioning
        case "NO_MEDIA_PRESENT", "NO MEDIA PRESENT": self = .noMediaPresent
        default: self = .unknown
        }
    }
}

/// 投放时"下一步该给渲染器发什么命令"的判断。
///
/// 这里不发网络请求, 只根据渲染器回报的状态做决定 —— 换歌、曲末接下一首
/// 这些路径因此可以脱离真实音箱验证。
public enum RemoteRendererTransportPolicy {
    /// 装载新曲目之前是否必须先发 Stop。
    ///
    /// UPnP 规范允许在播放中直接 SetAVTransportURI, 但大量音箱固件做不到:
    /// transport 不在 STOPPED 时, 要么回 705 (Transport is locked), 要么收下
    /// 新 URI 却继续把当前这首放完。两种表现对用户是同一件事 —— app 里已经
    /// 翻到下一首, 音箱还在放上一首。先 Stop 把 transport 打回 STOPPED 再设
    /// URI 是控制点的通用做法。
    ///
    /// 状态不明时按最坏情况处理: 多发一条 Stop 只多一次局域网往返, 漏发一条
    /// 就是切不了歌。
    public static func requiresStopBeforeLoading(_ state: RemoteRendererTransportState) -> Bool {
        switch state {
        case .stopped, .noMediaPresent: false
        case .playing, .paused, .transitioning, .unknown: true
        }
    }

    /// Stop 之后等渲染器把 transport 真正落到 STOPPED 的时间。
    public static let stopSettleMilliseconds = 180

    /// 装载一条 URI 最多试几次。第一次不成立刻再来一遍, 第二遍不再相信设备
    /// 回报的状态, 无条件先 Stop。
    public static let maximumLoadAttempts = 2

    /// 回读 CurrentURI 对不上时, 隔多久再读一次才下结论。少数固件的状态变量
    /// 要慢一拍才更新。
    public static let uriReadbackRetryMilliseconds = 250

    /// 渲染器是不是正在出声。
    ///
    /// TRANSITIONING 是"正在缓冲 / 正在切换", 算在播 —— 否则每次换歌界面都要
    /// 闪一下暂停。回 nil 表示状态不认识, 界面保持原样: 不能凭一个读不懂的
    /// 字符串去翻转播放状态。
    public static func isRenderingAudio(_ state: RemoteRendererTransportState) -> Bool? {
        switch state {
        case .playing, .transitioning: true
        case .stopped, .paused, .noMediaPresent: false
        case .unknown: nil
        }
    }

    /// 曲末容差。1Hz 轮询常常要到最后一两秒才看见停止, 设备自报的 RelTime
    /// 也可能比实际结束早几秒。
    public static let trackEndTolerance: TimeInterval = 6

    /// 渲染器停下来了, 这是不是"这一首播完了"、该接下一首。
    ///
    /// 本机播放有解码器回调告诉我们曲终, 投放模式只有轮询能看见, 所以判断
    /// 必须保守: 先看到过它真的在播, 并且停下的位置贴着曲末, 才算播完。
    /// 用户在音箱面板上按停止、或者流断了停在中间, 都不该被当成切歌。
    public static func shouldAdvanceAfterTrackEnd(
        state: RemoteRendererTransportState,
        hasObservedPlayback: Bool,
        lastKnownTime: TimeInterval,
        knownDuration: TimeInterval
    ) -> Bool {
        guard hasObservedPlayback else { return false }
        switch state {
        case .stopped, .noMediaPresent: break
        case .playing, .paused, .transitioning, .unknown: return false
        }
        guard knownDuration.isFinite, knownDuration > 0,
              lastKnownTime.isFinite, lastKnownTime >= 0 else { return false }
        return lastKnownTime >= knownDuration - trackEndTolerance
    }

    /// 渲染器回读的 CurrentURI 是不是我们刚装进去的那一条。
    ///
    /// SetAVTransportURI 回 200 不代表固件真的换了曲目, 所以装完要回读一次。
    /// 回读本身也不可靠: 有的设备不实现 GetMediaInfo, 有的在切换途中回空,
    /// 有的把保留字符重新转义一遍。只有"明确回了另一条 URI"才判定没装上 ——
    /// 拿不准就放过, 误判会让一首本来能播的歌白白重发一遍。
    public static func didLoadRequestedURI(reported: String?, requested: String) -> Bool {
        guard let reported else { return true }
        let loaded = normalizedURI(reported)
        guard !loaded.isEmpty else { return true }
        return loaded == normalizedURI(requested)
    }

    /// 回读的 `TrackURI` 是否说明渲染器已经借 `SetNextAVTransportURI` 无缝切到了预装的下一首。
    ///
    /// 只有同时满足「回报 URI 非空」「与预装 URI 匹配」「且不同于当前曲目 URI」才判定已切歌，
    /// 避免单曲循环（两首 URI 相同）或设备不支持 `TrackURI` 回空时误触发。
    public static func didAdvanceToPreloadedTrack(
        reportedTrackURI: String?,
        currentURI: String?,
        preloadedNextURI: String?
    ) -> Bool {
        guard let reportedTrackURI, let preloadedNextURI else { return false }
        let reported = normalizedURI(reportedTrackURI)
        let preloaded = normalizedURI(preloadedNextURI)
        guard !reported.isEmpty, !preloaded.isEmpty, reported == preloaded else { return false }
        if let currentURI, normalizedURI(currentURI) == preloaded {
            return false
        }
        return true
    }

    /// CUE 整轨镜像投送时，渲染器汇报的物理位置是否已经越过当前分轨的终点。
    public static func shouldAdvanceAtCueBoundary(
        physicalTime: TimeInterval,
        cueEndTime: TimeInterval?,
        hasObservedPlayback: Bool
    ) -> Bool {
        guard hasObservedPlayback,
              let cueEndTime,
              cueEndTime.isFinite, cueEndTime > 0,
              physicalTime.isFinite, physicalTime >= 0 else {
            return false
        }
        return physicalTime >= cueEndTime - 0.5
    }

    /// 投屏期间在 iOS 上是否需要维持后台音频保活。
    ///
    /// 本机 `DLNAMediaServer` 正在供流（本地文件、缓存或 SMB/网盘代理）时，一旦 iOS 退后台
    /// 挂起进程，HTTP 响应会立刻断流；队列里还有后续曲目时，挂起也会让 1Hz 轮询停住无法切歌。
    public static func shouldMaintainCastingKeepAlive(
        isCasting: Bool,
        isPlaying: Bool,
        servesLocalMedia: Bool,
        hasUpcomingTrack: Bool
    ) -> Bool {
        guard isCasting else { return false }
        if servesLocalMedia { return true }
        return isPlaying && hasUpcomingTrack
    }

    private static func normalizedURI(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.removingPercentEncoding ?? value
        while value.hasSuffix("/") { value.removeLast() }
        return value.lowercased()
    }
}

/// UPnP/DLNA 投送侧的音频格式、MIME 协商与原生 DSD 能力判断。
public enum DLNAMediaMIME {
    /// 按扩展名返回投送时优先尝试的候选 MIME 列表（最常见且兼容 Hi-Fi 渲染器的排在前面）。
    public static func candidateMIMETypes(forExtension ext: String) -> [String] {
        switch ext.lowercased() {
        case "dsf":
            return ["audio/x-dsf", "audio/dsf", "audio/x-dsd", "audio/dsd"]
        case "dff":
            return ["audio/x-dff", "audio/dff", "audio/x-dsd", "audio/dsd"]
        case "flac":
            return ["audio/flac", "audio/x-flac"]
        case "wav":
            return ["audio/wav", "audio/x-wav", "audio/wave", "audio/L16"]
        case "aiff", "aif", "aifc":
            return ["audio/aiff", "audio/x-aiff"]
        case "alac", "m4a":
            return ["audio/mp4", "audio/x-m4a", "audio/m4a"]
        case "aac":
            return ["audio/aac", "audio/mp4"]
        case "mp3":
            return ["audio/mpeg", "audio/mp3"]
        case "ogg", "oga":
            return ["audio/ogg", "application/ogg"]
        case "opus":
            return ["audio/opus", "audio/ogg"]
        case "wma":
            return ["audio/x-ms-wma"]
        case "ape":
            return ["audio/ape", "audio/x-ape", "audio/x-monkeys-audio"]
        case "wv":
            return ["audio/x-wavpack", "audio/wavpack"]
        case "caf":
            return ["audio/x-caf"]
        case "ac3":
            return ["audio/ac3"]
        case "eac3":
            return ["audio/eac3"]
        case "dts":
            return ["audio/vnd.dts", "audio/x-dts"]
        case "mpc":
            return ["audio/x-musepack"]
        case "tta":
            return ["audio/x-tta"]
        case "tak":
            return ["audio/x-tak"]
        default:
            return ["application/octet-stream"]
        }
    }

    /// 投放时按哪种扩展名向渲染器报格式。网址末尾不一定是音频格式：Navidrome 一类的原文件流是
    /// `/rest/stream.view?...`，照网址报就成了不认识的文件，音箱连上也不出声。认不出来就看歌曲自己的
    /// 路径，再不行按扫描时记下的格式。服务端转码的流以网址里写明的 `format` 为准。
    public static func resourceExtension(
        for url: URL?,
        isTranscoded: Bool = false,
        sourcePath: String,
        fileFormat: AudioFormat
    ) -> String {
        var candidates: [String] = []
        if let url {
            if isTranscoded,
               let format = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                   .queryItems?.first(where: { $0.name == "format" })?.value {
                candidates.append(format)
            }
            candidates.append(url.pathExtension)
        }
        candidates.append((sourcePath as NSString).pathExtension)
        return candidates.first {
            candidateMIMETypes(forExtension: $0) != ["application/octet-stream"]
        } ?? fileFormat.rawValue
    }

    /// 无设备能力信息时的默认 MIME。
    public static func defaultMIMEType(forExtension ext: String) -> String {
        candidateMIMETypes(forExtension: ext).first ?? "application/octet-stream"
    }

    public static func isDSDExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return lower == "dsf" || lower == "dff"
    }

    /// 结合渲染器 `ConnectionManager:GetProtocolInfo` 回报的 `Sink` 列表协商 MIME。
    /// 不同 Hi-Fi 音箱对 DSD 的 MIME 写法不统一（`audio/x-dsf` / `audio/dsf` / `audio/x-dsd`），
    /// 命中设备自己声明的条目能显著提高原生 DSD64–DSD512 一次起播成功率。
    public static func negotiatedMIMEType(
        forExtension ext: String,
        sinkProtocolInfo: [String]
    ) -> String {
        let candidates = candidateMIMETypes(forExtension: ext)
        guard !sinkProtocolInfo.isEmpty else {
            return candidates.first ?? "application/octet-stream"
        }
        let advertised = DLNAProtocolInfoParser.extractHTTPMIMETypes(from: sinkProtocolInfo)
        let byLowercase = Dictionary(
            advertised.map { ($0.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for candidate in candidates {
            if let matched = byLowercase[candidate.lowercased()] {
                return matched
            }
        }
        return candidates.first ?? "application/octet-stream"
    }

    /// 渲染器是否通过 `SinkProtocolInfo` 显式声明了原生 DSD 能力。
    public static func supportsNativeDSD(sinkProtocolInfo: [String]) -> Bool {
        supportsDSF(sinkProtocolInfo: sinkProtocolInfo)
            || supportsDFF(sinkProtocolInfo: sinkProtocolInfo)
    }

    public static func supportsDSF(sinkProtocolInfo: [String]) -> Bool {
        let advertised = Set(DLNAProtocolInfoParser.extractHTTPMIMETypes(from: sinkProtocolInfo).map { $0.lowercased() })
        return !advertised.isDisjoint(with: ["audio/x-dsf", "audio/dsf", "audio/x-dsd", "audio/dsd"])
    }

    public static func supportsDFF(sinkProtocolInfo: [String]) -> Bool {
        let advertised = Set(DLNAProtocolInfoParser.extractHTTPMIMETypes(from: sinkProtocolInfo).map { $0.lowercased() })
        return !advertised.isDisjoint(with: ["audio/x-dff", "audio/dff", "audio/x-dsd", "audio/dsd"])
    }

    /// 构造 `<res protocolInfo="...">` 属性值。
    /// DSD 在 DLNA 1.5 中没有正式的 `DLNA.ORG_PN` 档案名，省略 PN 而保留字节 Seek 与流式标志
    /// 是主流发烧级服务器（MinimServer / Asset UPnP）的通用做法。
    public static func protocolInfo(
        mimeType: String,
        supportsByteSeek: Bool = true
    ) -> String {
        let normalized = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized != "*" else {
            return "http-get:*:*:*"
        }
        let op = supportsByteSeek ? "01" : "00"
        return "http-get:*:\(normalized):DLNA.ORG_OP=\(op);DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    }

    /// 猜测缓存封面数据的图片 MIME（供 `upnp:albumArtURI` 使用）。
    public static func imageMIMEType(for data: Data) -> (mime: String, ext: String) {
        if data.count >= 8,
           data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 {
            return ("image/png", "png")
        }
        if data.count >= 12,
           data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
           data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 {
            return ("image/webp", "webp")
        }
        return ("image/jpeg", "jpg")
    }
}

/// 解析 `ConnectionManager:GetProtocolInfo` 返回的 `<Sink>` 列表。
public enum DLNAProtocolInfoParser {
    public static func parseSinkProtocolInfo(fromSOAPResponse xml: String) -> [String] {
        guard let sink = DLNADIDLLiteBuilder.extractTag("Sink", from: xml), !sink.isEmpty else {
            return []
        }
        return parseCSV(sink)
    }

    public static func parseCSV(_ csv: String) -> [String] {
        csv.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 提取 `http-get:<network>:<mime>:<additional>` 第三段的 MIME。
    public static func extractHTTPMIMETypes(from entries: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for entry in entries {
            let parts = entry.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let proto = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard proto == "http-get" || proto == "*" else { continue }
            let mime = parts[2]
                .split(separator: ";", maxSplits: 1)
                .first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            guard !mime.isEmpty, mime != "*" else { continue }
            let key = mime.lowercased()
            if seen.insert(key).inserted {
                result.append(mime)
            }
        }
        return result
    }
}

/// 推给远端渲染器的曲目元数据与资源属性，用于构造完整 DIDL-Lite。
public struct DLNACastTrackMetadata: Sendable, Equatable {
    public var uri: String
    public var title: String
    public var artist: String?
    public var album: String?
    public var artworkURI: String?
    public var mimeType: String
    public var protocolInfo: String
    public var fileSize: Int64?
    public var duration: TimeInterval?
    public var sampleRate: Int?
    public var bitDepth: Int?
    /// UPnP `res@bitrate` 单位是 **bytes/sec**（非 bits/sec）。
    public var byteRate: Int64?
    public var channels: Int?
    public var isDSD: Bool

    public init(
        uri: String,
        title: String,
        artist: String? = nil,
        album: String? = nil,
        artworkURI: String? = nil,
        mimeType: String,
        protocolInfo: String? = nil,
        fileSize: Int64? = nil,
        duration: TimeInterval? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        byteRate: Int64? = nil,
        channels: Int? = nil,
        isDSD: Bool = false
    ) {
        self.uri = uri
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkURI = artworkURI
        self.mimeType = mimeType
        self.protocolInfo = protocolInfo ?? DLNAMediaMIME.protocolInfo(mimeType: mimeType)
        self.fileSize = fileSize
        self.duration = duration
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.byteRate = byteRate
        self.channels = channels
        self.isDSD = isDSD
    }

    /// 从 `Song` 推导 UPnP DIDL-Lite 元数据。
    /// DSD 的采样率以 1-bit 速率表示（DSD64=2.8224MHz … DSD512=22.5792MHz/24.576MHz），
    /// 位深为 1 bit；若歌曲未记 `bitRate`，按 `sampleRate * channels / 8` 推算字节率。
    public static func from(
        song: Song,
        uri: String,
        fileExtension: String,
        sinkProtocolInfo: [String],
        actualFileSize: Int64? = nil,
        artworkURI: String? = nil,
        supportsByteSeek: Bool = true
    ) -> DLNACastTrackMetadata {
        let ext = fileExtension.isEmpty ? song.fileFormat.rawValue : fileExtension
        let isDSD = DLNAMediaMIME.isDSDExtension(ext) || song.audioQuality == .dsd
        let mime = DLNAMediaMIME.negotiatedMIMEType(
            forExtension: ext,
            sinkProtocolInfo: sinkProtocolInfo
        )
        let protoInfo = DLNAMediaMIME.protocolInfo(
            mimeType: mime,
            supportsByteSeek: supportsByteSeek
        )
        let size = (actualFileSize ?? song.fileSize) > 0 ? (actualFileSize ?? song.fileSize) : nil
        let validDuration = song.duration.isFinite && song.duration > 0 ? song.duration : nil
        let sampleRate = song.sampleRate.flatMap { $0 > 0 ? $0 : nil }
        let bitDepth: Int? = isDSD ? 1 : song.qualityBitDepth
        let channels = 2
        let byteRate: Int64? = {
            if let kbps = song.bitRate, kbps > 0 {
                return Int64(kbps) * 125
            }
            if isDSD, let sampleRate {
                return Int64(sampleRate) * Int64(channels) / 8
            }
            if let size, let validDuration, validDuration >= 1 {
                return Int64((Double(size) / validDuration).rounded())
            }
            return nil
        }()
        let artist = song.artistName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DLNACastTrackMetadata(
            uri: uri,
            title: song.title.isEmpty ? "Track" : song.title,
            artist: (artist?.isEmpty == false) ? artist : nil,
            album: (album?.isEmpty == false) ? album : nil,
            artworkURI: artworkURI,
            mimeType: mime,
            protocolInfo: protoInfo,
            fileSize: size,
            duration: validDuration,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            byteRate: byteRate,
            channels: channels,
            isDSD: isDSD
        )
    }
}

/// DIDL-Lite 构造与 UPnP SOAP/XML 公共解析工具。
public enum DLNADIDLLiteBuilder {
    public static func build(_ meta: DLNACastTrackMetadata) -> String {
        var tags: [String] = [
            "<dc:title>\(xmlEscape(meta.title))</dc:title>",
        ]
        if let artist = meta.artist, !artist.isEmpty {
            let escaped = xmlEscape(artist)
            tags.append("<upnp:artist>\(escaped)</upnp:artist>")
            tags.append("<dc:creator>\(escaped)</dc:creator>")
        }
        if let album = meta.album, !album.isEmpty {
            tags.append("<upnp:album>\(xmlEscape(album))</upnp:album>")
        }
        if let artworkURI = meta.artworkURI, !artworkURI.isEmpty {
            tags.append("<upnp:albumArtURI>\(xmlEscape(artworkURI))</upnp:albumArtURI>")
        }
        tags.append("<upnp:class>object.item.audioItem.musicTrack</upnp:class>")

        var attrs: [String] = ["protocolInfo=\"\(xmlEscape(meta.protocolInfo))\""]
        if let size = meta.fileSize, size > 0 {
            attrs.append("size=\"\(size)\"")
        }
        if let duration = meta.duration, duration.isFinite, duration > 0 {
            attrs.append("duration=\"\(formatDuration(duration))\"")
        }
        if let sampleRate = meta.sampleRate, sampleRate > 0 {
            attrs.append("sampleFrequency=\"\(sampleRate)\"")
        }
        if let bitDepth = meta.bitDepth, bitDepth > 0 {
            attrs.append("bitsPerSample=\"\(bitDepth)\"")
        }
        if let channels = meta.channels, channels > 0 {
            attrs.append("nrAudioChannels=\"\(channels)\"")
        }
        if let byteRate = meta.byteRate, byteRate > 0 {
            attrs.append("bitrate=\"\(byteRate)\"")
        }
        tags.append("<res \(attrs.joined(separator: " "))>\(xmlEscape(meta.uri))</res>")

        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="0" parentID="0" restricted="1">
        \(tags.joined(separator: "\n"))
        </item>
        </DIDL-Lite>
        """
    }

    public static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    public static func xmlUnescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// 从 SOAP/XML 中提取指定标签内容（兼容带属性、带命名空间前缀或外层 CDATA 的标签，如 `<u:Sink>` / `<dc:title>`）。
    public static func extractTag(_ tag: String, from xml: String) -> String? {
        if let value = extractTagDirectly(tag, from: xml) {
            return value
        }
        let decoded = xmlUnescape(xml)
        guard decoded != xml else { return nil }
        return extractTagDirectly(tag, from: decoded)
    }

    /// 区分「标签不存在（nil）」「空标签或自闭合标签（""）」与「非空内容」。
    public static func extractTagPreservingSelfClosingEmpty(_ tag: String, from xml: String) -> String? {
        if let value = extractTagDirectly(tag, from: xml, allowSelfClosingEmpty: true) {
            return value
        }
        let decoded = xmlUnescape(xml)
        guard decoded != xml else { return nil }
        return extractTagDirectly(tag, from: decoded, allowSelfClosingEmpty: true)
    }

    private static func extractTagDirectly(
        _ tag: String,
        from xml: String,
        allowSelfClosingEmpty: Bool = false
    ) -> String? {
        switch openTagMatch(tag, in: xml) {
        case .none:
            return nil
        case .selfClosing:
            return allowSelfClosingEmpty ? "" : nil
        case .paired(let open):
            guard let close = closeTagRange(tag, in: xml, from: open.upperBound) else { return nil }
            let raw = String(xml[open.upperBound..<close.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let cdata = unwrapOuterCDATA(raw) {
                return cdata.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return xmlUnescape(raw)
        }
    }

    private static func unwrapOuterCDATA(_ raw: String) -> String? {
        guard raw.hasPrefix("<![CDATA["), raw.hasSuffix("]]>") else { return nil }
        let start = raw.index(raw.startIndex, offsetBy: 9)
        let end = raw.index(raw.endIndex, offsetBy: -3)
        guard start <= end else { return nil }
        let inner = String(raw[start..<end])
        guard !inner.contains("]]>") else { return nil }
        return inner
    }

    private enum OpenTagMatch {
        case none
        case selfClosing
        case paired(Range<String.Index>)
    }

    private static func openTagMatch(_ tag: String, in xml: String) -> OpenTagMatch {
        var cursor = xml.startIndex
        while let lt = xml[cursor...].firstIndex(of: "<") {
            let afterLT = xml.index(after: lt)
            guard afterLT < xml.endIndex else { return .none }
            guard let gt = xml[afterLT...].firstIndex(of: ">") else { return .none }
            let token = xml[afterLT..<gt]
            if !token.hasPrefix("/"), !token.hasPrefix("?"), !token.hasPrefix("!") {
                let rawName = token.prefix { !$0.isWhitespace && $0 != "/" }
                let localName = rawName.split(separator: ":").last.map(String.init) ?? String(rawName)
                if String(rawName) == tag || localName == tag {
                    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasSuffix("/") { return .selfClosing }
                    return .paired(lt..<xml.index(after: gt))
                }
            }
            cursor = xml.index(after: gt)
        }
        return .none
    }

    private static func closeTagRange(
        _ tag: String,
        in xml: String,
        from start: String.Index
    ) -> Range<String.Index>? {
        var cursor = start
        while let lt = xml[cursor...].firstIndex(of: "<") {
            let afterLT = xml.index(after: lt)
            guard afterLT < xml.endIndex else { return nil }
            guard let gt = xml[afterLT...].firstIndex(of: ">") else { return nil }
            let token = xml[afterLT..<gt]
            if token.hasPrefix("/") {
                let rawName = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                let localName = rawName.split(separator: ":").last.map(String.init) ?? rawName
                if rawName == tag || localName == tag {
                    return lt..<xml.index(after: gt)
                }
            }
            cursor = xml.index(after: gt)
        }
        return nil
    }

    /// 控制端发来的跳转秒数。网页控制端拿不到总时长时会算出 NaN、无穷大一类的值，这些和大得离谱的都不认。
    public static func seekTime(_ seconds: Double) -> TimeInterval? {
        seconds.isFinite && abs(seconds) < 100_000_000 ? seconds : nil
    }

    public static func formatSeekTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00:00" }
        let total = seconds.finiteInt()
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00:00.000" }
        let totalMillis = (seconds * 1000).rounded().finiteInt()
        let millis = totalMillis % 1000
        let totalSeconds = totalMillis / 1000
        return String(
            format: "%d:%02d:%02d.%03d",
            totalSeconds / 3600,
            (totalSeconds % 3600) / 60,
            totalSeconds % 60,
            millis
        )
    }

    public static func parseTime(_ value: String) -> TimeInterval {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.uppercased() != "NOT_IMPLEMENTED" else { return 0 }
        let parts = trimmed.split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty else { return 0 }
        if parts.count == 3 { return seekTime(parts[0] * 3600 + parts[1] * 60 + parts[2]) ?? 0 }
        if parts.count == 2 { return seekTime(parts[0] * 60 + parts[1]) ?? 0 }
        return seekTime(parts[0]) ?? 0
    }

    public static func httpHeaderValue(_ name: String, in rawHeaders: String) -> String? {
        let wanted = name.lowercased()
        return rawHeaders.split(separator: "\r\n").first { line in
            line.split(separator: ":", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces).lowercased() == wanted
        }.flatMap { line in
            line.split(separator: ":", maxSplits: 1).last.map(String.init)?
                .trimmingCharacters(in: .whitespaces)
        }
    }
}

/// 64 位字节区间解析（兼容超过 2 GB / 4 GB 的 DSD512 音频文件）。
public struct DLNAByteRange: Sendable, Equatable {
    public let start: Int64
    public let end: Int64

    public var length: Int64 { end - start + 1 }

    public init(start: Int64, end: Int64) {
        self.start = start
        self.end = end
    }

    /// 解析 `Range: bytes=a-b` / `bytes=a-` / `bytes=-N`。
    public static func parse(_ value: String, totalSize: Int64) -> DLNAByteRange? {
        guard totalSize > 0 else { return nil }
        let prefix = "bytes="
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.hasPrefix(prefix), !normalized.contains(",") else { return nil }
        let after = normalized.dropFirst(prefix.count)
        let parts = after.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startStr = parts[0].trimmingCharacters(in: .whitespaces)
        let endStr = parts[1].trimmingCharacters(in: .whitespaces)
        if startStr.isEmpty {
            guard let suffix = Int64(endStr), suffix > 0 else { return nil }
            let start = suffix >= totalSize ? 0 : totalSize - suffix
            return DLNAByteRange(start: start, end: totalSize - 1)
        }
        guard let start = Int64(startStr), start >= 0, start < totalSize else { return nil }
        if endStr.isEmpty {
            return DLNAByteRange(start: start, end: totalSize - 1)
        }
        guard let end = Int64(endStr), end >= start else { return nil }
        return DLNAByteRange(start: start, end: min(end, totalSize - 1))
    }
}

/// 决定如何把远端歌曲交付给局域网 DLNA 渲染器，优先保证源码直通与低延迟起播。
public enum DLNACastDeliveryRoute: Sendable, Equatable {
    /// 渲染器直接 HTTP GET 源站（零手机/Mac 中转，最适合局域网 NAS DSD512）。
    case directHTTP(URL)
    /// 由本机 `DLNAMediaServer` 通过连接器的 `fetchRange` 实时 Range 代理（免整首落盘）。
    case proxyRangeStream
    /// 退回通用 `resolvedURL`（本机文件、已缓存文件、SACD ISO 拆轨、无 Range 源或外部链接）。
    case fallbackResolvedURL
    /// 源站要求自定义请求头而渲染器发不出来,又没有手机转发的路:这一首不能投,
    /// 也不能把一个注定失败的 URL 交给渲染器。
    case unavailableWithoutProxy
}

public enum DLNACastDeliveryPolicy {
    /// 判断远端 URL 是否允许直接交给局域网 DLNA 渲染器拉流。
    /// 仅当 URL 为局域网明文 HTTP、未触发服务端转码且不依赖自定义 TLS/认证头时才直连；
    /// 否则走本机 Range 代理，避免音箱因 HTTPS 证书、鉴权头或 SMB/网盘协议失败，也避免
    /// 为 2 GB DSD512 整首落盘。
    public static func route(
        directHTTPURL: URL?,
        isTranscoded: Bool,
        usesAlternateTLSIdentity: Bool,
        supportsRangeStreaming: Bool,
        fileSize: Int64,
        isDiscImageTrack: Bool,
        isStreamDescriptor: Bool,
        requiresCustomHeaders: Bool = false
    ) -> DLNACastDeliveryRoute {
        // 渲染器自己拉流时带不了用户配置的请求头:一律经手机转发,没有转发的路就不投。
        if requiresCustomHeaders {
            let canProxy = supportsRangeStreaming && fileSize > 0 && !isDiscImageTrack && !isStreamDescriptor
            return canProxy ? .proxyRangeStream : .unavailableWithoutProxy
        }
        if isDiscImageTrack || isStreamDescriptor {
            return .fallbackResolvedURL
        }
        if let directHTTPURL,
           !isTranscoded,
           !usesAlternateTLSIdentity,
           isDirectLANHTTP(directHTTPURL) {
            return .directHTTP(directHTTPURL)
        }
        if supportsRangeStreaming, fileSize > 0 {
            return .proxyRangeStream
        }
        return .fallbackResolvedURL
    }

    public static func isDirectLANHTTP(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" {
            return false
        }
        if host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home") {
            return true
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        if octets[0] == 10 { return true }
        if octets[0] == 172, (16...31).contains(octets[1]) { return true }
        if octets[0] == 192, octets[1] == 168 { return true }
        if octets[0] == 169, octets[1] == 254 { return true }
        return false
    }
}

/// 单次投屏会话里的辅助状态（存放在 `AudioPlayerService` 的单一存储属性中）。
public struct DLNACastingSessionState: Sendable {
    public struct PreloadedTrack: Sendable {
        public let song: Song
        public let uri: String
        public let mediaToken: String?
        public let artworkToken: String?
        public let usesLocalServer: Bool

        public init(
            song: Song,
            uri: String,
            mediaToken: String?,
            artworkToken: String?,
            usesLocalServer: Bool
        ) {
            self.song = song
            self.uri = uri
            self.mediaToken = mediaToken
            self.artworkToken = artworkToken
            self.usesLocalServer = usesLocalServer
        }
    }

    public var activeURI: String?
    public var activeTrackMetadata: DLNACastTrackMetadata?
    public var activeSeekStartSeconds: TimeInterval = 0
    public var activeMediaToken: String?
    public var activeArtworkToken: String?
    public var activeUsesLocalServer = false
    public var cueStartOffset: TimeInterval = 0
    public var cueEndTime: TimeInterval?
    public var preloadedNext: PreloadedTrack?
    public var nextURISupportedByRenderer = true
    public var rendererHasPlayedInSession = false
    public var standbyWakeDeadlineUptime: TimeInterval?
    public var standbyWakeLastAttemptUptime: TimeInterval = 0
    public var standbyWakeAttemptCount: Int = 0
    public var standbyWakeLastError: String?
    public var standbyWakeRetryInFlight = false
    public var standbyWakeTiming = RemoteRendererStandbyWakeTiming.production

    public init() {}

    public var pinnedMediaTokens: Set<String> {
        var tokens: Set<String> = []
        if let activeMediaToken { tokens.insert(activeMediaToken) }
        if let activeArtworkToken { tokens.insert(activeArtworkToken) }
        if let nextMedia = preloadedNext?.mediaToken { tokens.insert(nextMedia) }
        if let nextArtwork = preloadedNext?.artworkToken { tokens.insert(nextArtwork) }
        return tokens
    }

    public var servesLocalMedia: Bool {
        activeUsesLocalServer || (preloadedNext?.usesLocalServer == true)
    }

    public mutating func clearPreloadedNext() {
        preloadedNext = nil
    }

    public mutating func armStandbyWakeIfNeeded(nowUptime: TimeInterval) {
        guard !rendererHasPlayedInSession else { return }
        if standbyWakeDeadlineUptime == nil {
            standbyWakeDeadlineUptime = nowUptime + standbyWakeTiming.wakeWindowSeconds
            standbyWakeAttemptCount = 0
            standbyWakeLastError = nil
        }
        standbyWakeLastAttemptUptime = nowUptime
        standbyWakeAttemptCount += 1
    }

    public mutating func recordStandbyWakeFailure(nowUptime: TimeInterval, message: String) {
        standbyWakeLastAttemptUptime = nowUptime
        standbyWakeLastError = message
    }

    public mutating func markRendererAwake() {
        rendererHasPlayedInSession = true
        clearStandbyWake()
    }

    public mutating func clearStandbyWake() {
        standbyWakeDeadlineUptime = nil
        standbyWakeLastAttemptUptime = 0
        standbyWakeAttemptCount = 0
        standbyWakeLastError = nil
        standbyWakeRetryInFlight = false
    }

    public mutating func reset() {
        activeURI = nil
        activeTrackMetadata = nil
        activeSeekStartSeconds = 0
        activeMediaToken = nil
        activeArtworkToken = nil
        activeUsesLocalServer = false
        cueStartOffset = 0
        cueEndTime = nil
        preloadedNext = nil
        nextURISupportedByRenderer = true
        rendererHasPlayedInSession = false
        clearStandbyWake()
    }
}
