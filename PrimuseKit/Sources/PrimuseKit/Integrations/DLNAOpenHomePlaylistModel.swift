import Foundation

/// OpenHome (`av.openhome.org`) MediaRenderer 端侧播放队列与服务协议模型。
///
/// 与标准 UPnP AVTransport 控制点必须在手机端持有队列不同，OpenHome 控制点
/// （Linn Kazoo、BubbleUPnP、Lumin、mconnect、foobar2000 等）将整张歌单直接写入
/// 接收端的 `Playlist` 服务。手机锁屏、退后台或断网后，接收端仍可独立无缝播完整个队列。
public struct DLNAOpenHomePlaylistModel: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let id: UInt32
        public var media: DLNARendererMediaItem

        public init(id: UInt32, media: DLNARendererMediaItem) {
            self.id = id
            self.media = media
        }
    }

    public enum InsertError: Error, Sendable, Equatable {
        case playlistFull
        case afterIdNotFound
    }

    public static let defaultTracksMax = 1_000

    public let tracksMax: Int
    public private(set) var entries: [Entry] = []
    public private(set) var currentTrackID: UInt32 = 0
    public private(set) var token: UInt32 = 1
    public var isRepeatEnabled = false
    public var isShuffleEnabled = false
    public var isStandby = false
    public private(set) var trackCount: UInt32 = 0
    public private(set) var detailsCount: UInt32 = 0
    public private(set) var metatextCount: UInt32 = 0
    private var nextAssignedID: UInt32 = 1

    public init(tracksMax: Int = defaultTracksMax) {
        self.tracksMax = max(1, tracksMax)
    }

    public var currentEntry: Entry? {
        guard currentTrackID != 0 else { return nil }
        return entries.first { $0.id == currentTrackID }
    }

    public var currentIndex: Int? {
        guard currentTrackID != 0 else { return nil }
        return entries.firstIndex { $0.id == currentTrackID }
    }

    /// OpenHome `IdArray` 规范：每个 Track ID 为 4 字节大端 `UInt32`，拼接后做 Base64 编码。
    public var idArrayBase64: String {
        var bytes = Data(capacity: entries.count * 4)
        for entry in entries {
            var big = entry.id.bigEndian
            withUnsafeBytes(of: &big) { bytes.append(contentsOf: $0) }
        }
        return bytes.base64EncodedString()
    }

    public static func decodeIdArrayBase64(_ encoded: String) -> [UInt32]? {
        guard let data = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
              data.count.isMultiple(of: 4) else {
            return nil
        }
        var ids: [UInt32] = []
        ids.reserveCapacity(data.count / 4)
        let raw = [UInt8](data)
        for i in stride(from: 0, to: raw.count, by: 4) {
            let id = (UInt32(raw[i]) << 24)
                | (UInt32(raw[i + 1]) << 16)
                | (UInt32(raw[i + 2]) << 8)
                | UInt32(raw[i + 3])
            ids.append(id)
        }
        return ids
    }

    /// 在 `afterID` 之后插入一首曲目（`afterID == 0` 表示插在队列最前面），返回新分配的 `NewId`。
    public mutating func insert(afterID: UInt32, media: DLNARendererMediaItem) throws -> UInt32 {
        guard entries.count < tracksMax else { throw InsertError.playlistFull }
        let insertIndex: Int
        if afterID == 0 {
            insertIndex = 0
        } else {
            guard let idx = entries.firstIndex(where: { $0.id == afterID }) else {
                throw InsertError.afterIdNotFound
            }
            insertIndex = idx + 1
        }
        let assigned = nextAssignedID
        nextAssignedID = nextAssignedID == .max ? 1 : nextAssignedID + 1
        entries.insert(Entry(id: assigned, media: media), at: insertIndex)
        if currentTrackID == 0 {
            currentTrackID = assigned
            bumpTrackCounters()
        }
        bumpToken()
        return assigned
    }

    @discardableResult
    public mutating func delete(id: UInt32) -> Bool {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return false }
        let wasCurrent = (currentTrackID == id)
        entries.remove(at: idx)
        if wasCurrent {
            if entries.isEmpty {
                currentTrackID = 0
            } else if idx < entries.count {
                currentTrackID = entries[idx].id
            } else {
                currentTrackID = entries[entries.count - 1].id
            }
            bumpTrackCounters()
        }
        bumpToken()
        return true
    }

    public mutating func deleteAll() {
        guard !entries.isEmpty || currentTrackID != 0 else { return }
        entries.removeAll()
        currentTrackID = 0
        bumpTrackCounters()
        bumpToken()
    }

    public func entry(id: UInt32) -> Entry? {
        entries.first { $0.id == id }
    }

    public mutating func selectTrack(id: UInt32) -> Entry? {
        guard let found = entries.first(where: { $0.id == id }) else { return nil }
        if currentTrackID != id {
            currentTrackID = id
            bumpTrackCounters()
        }
        return found
    }

    public mutating func selectTrack(index: Int) -> Entry? {
        guard entries.indices.contains(index) else { return nil }
        let found = entries[index]
        if currentTrackID != found.id {
            currentTrackID = found.id
            bumpTrackCounters()
        }
        return found
    }

    public mutating func selectFirstIfNeeded() -> Entry? {
        if let currentEntry { return currentEntry }
        guard let first = entries.first else { return nil }
        currentTrackID = first.id
        bumpTrackCounters()
        return first
    }

    /// 查看紧接在当前曲目之后的下一首（用于提前预缓冲无缝衔接；随机模式不提前锁死顺序）。
    public var peekSequentialNext: Entry? {
        guard !isShuffleEnabled, !entries.isEmpty else { return nil }
        guard let idx = currentIndex else { return entries.first }
        if idx + 1 < entries.count {
            return entries[idx + 1]
        }
        if isRepeatEnabled {
            return entries.first
        }
        return nil
    }

    /// 推进到下一首并返回目标曲目；到达队尾且未开循环时返回 `nil`。
    public mutating func advanceToNext(randomIndex: (Int) -> Int = { Int.random(in: 0..<$0) }) -> Entry? {
        guard !entries.isEmpty else { return nil }
        if isShuffleEnabled, entries.count > 1 {
            let candidates = entries.filter { $0.id != currentTrackID }
            let picked = candidates[max(0, min(candidates.count - 1, randomIndex(candidates.count)))]
            currentTrackID = picked.id
            bumpTrackCounters()
            return picked
        }
        guard let idx = currentIndex else {
            let first = entries[0]
            currentTrackID = first.id
            bumpTrackCounters()
            return first
        }
        if idx + 1 < entries.count {
            let next = entries[idx + 1]
            currentTrackID = next.id
            bumpTrackCounters()
            return next
        }
        if isRepeatEnabled {
            let first = entries[0]
            currentTrackID = first.id
            bumpTrackCounters()
            return first
        }
        return nil
    }

    public mutating func retreatToPrevious() -> Entry? {
        guard !entries.isEmpty else { return nil }
        guard let idx = currentIndex else {
            let first = entries[0]
            currentTrackID = first.id
            bumpTrackCounters()
            return first
        }
        if idx > 0 {
            let prev = entries[idx - 1]
            currentTrackID = prev.id
            bumpTrackCounters()
            return prev
        }
        if isRepeatEnabled, let last = entries.last {
            currentTrackID = last.id
            bumpTrackCounters()
            return last
        }
        return entries[0]
    }

    /// 当底层 Gapless 引擎自动切到了下一首 URI 时，同步推进 `currentTrackID`。
    @discardableResult
    public mutating func syncCurrentTrackIfAdvanced(toURI uri: String) -> Bool {
        if currentEntry?.media.uri == uri { return false }
        if let next = peekSequentialNext, next.media.uri == uri {
            currentTrackID = next.id
            bumpTrackCounters()
            return true
        }
        if let matched = entries.first(where: { $0.media.uri == uri }) {
            currentTrackID = matched.id
            bumpTrackCounters()
            return true
        }
        return false
    }

    public mutating func updateMedia(_ updated: DLNARendererMediaItem, forID id: UInt32) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        guard entries[idx].media != updated else { return }
        entries[idx].media = updated
        if currentTrackID == id {
            detailsCount &+= 1
        }
    }

    private mutating func bumpToken() {
        token = token == .max ? 1 : token + 1
    }

    private mutating func bumpTrackCounters() {
        trackCount &+= 1
        detailsCount &+= 1
        metatextCount &+= 1
    }
}

// MARK: - OpenHome XML & State Mapping

public enum DLNAOpenHomeProtocol {
    public static let productType = "urn:av-openhome-org:service:Product:1"
    public static let playlistType = "urn:av-openhome-org:service:Playlist:1"
    public static let timeType = "urn:av-openhome-org:service:Time:1"
    public static let infoType = "urn:av-openhome-org:service:Info:1"
    public static let volumeType = "urn:av-openhome-org:service:Volume:1"

    public static let serviceTypes: [String] = [
        productType, playlistType, timeType, infoType, volumeType,
    ]

    /// OpenHome `Playlist:1` 的 `TransportState` 取值为首字母大写：`Playing` / `Paused` / `Stopped` / `Buffering`。
    public static func playlistTransportState(fromUPnPState upnpState: String) -> String {
        switch upnpState {
        case "PLAYING": return "Playing"
        case "PAUSED_PLAYBACK": return "Paused"
        case "TRANSITIONING": return "Buffering"
        default: return "Stopped"
        }
    }

    /// 解析空格分隔的 `<IdList>1 2 3</IdList>` 并生成 `<TrackList>` XML（调用方做 SOAP 外层转义）。
    public static func buildTrackListXML(idListRaw: String, playlist: DLNAOpenHomePlaylistModel) -> String {
        let ids = idListRaw
            .split { $0.isWhitespace }
            .compactMap { UInt32($0) }
        var rows: [String] = ["<TrackList>"]
        for id in ids {
            guard let entry = playlist.entry(id: id) else { continue }
            rows.append(
                "<Entry><Id>\(entry.id)</Id><Uri>\(DLNADIDLLiteBuilder.xmlEscape(entry.media.uri))</Uri>"
                    + "<Metadata>\(DLNADIDLLiteBuilder.xmlEscape(didlMetadata(for: entry.media)))</Metadata></Entry>"
            )
        }
        rows.append("</TrackList>")
        return rows.joined()
    }

    public static func didlMetadata(for media: DLNARendererMediaItem) -> String {
        let trimmed = media.metadata.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="0" parentID="0" restricted="1">
        <dc:title>\(DLNADIDLLiteBuilder.xmlEscape(media.title))</dc:title>
        <upnp:class>object.item.audioItem.musicTrack</upnp:class>
        </item>
        </DIDL-Lite>
        """
    }

    public static func sourceListXML(sourceName: String = "Playlist") -> String {
        let escaped = DLNADIDLLiteBuilder.xmlEscape(sourceName)
        return "<SourceList><Source><Name>\(escaped)</Name><Type>Playlist</Type><Visible>true</Visible><SystemName>Playlist</SystemName></Source></SourceList>"
    }

    public static func propertysetXML(_ properties: [(name: String, value: String)]) -> String {
        let rows = properties.map { prop in
            "  <e:property><\(prop.name)>\(DLNADIDLLiteBuilder.xmlEscape(prop.value))</\(prop.name)></e:property>"
        }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">
        \(rows)
        </e:propertyset>
        """
    }

    // MARK: - OpenHome SCPD Documents

    public static let productSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action><name>Manufacturer</name><argumentList>
          <argument><name>Name</name><direction>out</direction><relatedStateVariable>ManufacturerName</relatedStateVariable></argument>
          <argument><name>Info</name><direction>out</direction><relatedStateVariable>ManufacturerInfo</relatedStateVariable></argument>
          <argument><name>Url</name><direction>out</direction><relatedStateVariable>ManufacturerUrl</relatedStateVariable></argument>
          <argument><name>ImageUri</name><direction>out</direction><relatedStateVariable>ManufacturerImageUri</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Model</name><argumentList>
          <argument><name>Name</name><direction>out</direction><relatedStateVariable>ModelName</relatedStateVariable></argument>
          <argument><name>Info</name><direction>out</direction><relatedStateVariable>ModelInfo</relatedStateVariable></argument>
          <argument><name>Url</name><direction>out</direction><relatedStateVariable>ModelUrl</relatedStateVariable></argument>
          <argument><name>ImageUri</name><direction>out</direction><relatedStateVariable>ModelImageUri</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Product</name><argumentList>
          <argument><name>Room</name><direction>out</direction><relatedStateVariable>ProductRoom</relatedStateVariable></argument>
          <argument><name>Name</name><direction>out</direction><relatedStateVariable>ProductName</relatedStateVariable></argument>
          <argument><name>Info</name><direction>out</direction><relatedStateVariable>ProductInfo</relatedStateVariable></argument>
          <argument><name>Url</name><direction>out</direction><relatedStateVariable>ProductUrl</relatedStateVariable></argument>
          <argument><name>ImageUri</name><direction>out</direction><relatedStateVariable>ProductImageUri</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Standby</name><argumentList>
          <argument><name>Value</name><direction>out</direction><relatedStateVariable>Standby</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>SetStandby</name><argumentList>
          <argument><name>Value</name><direction>in</direction><relatedStateVariable>Standby</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>SourceCount</name><argumentList>
          <argument><name>Value</name><direction>out</direction><relatedStateVariable>SourceCount</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>SourceXml</name><argumentList>
          <argument><name>Value</name><direction>out</direction><relatedStateVariable>SourceXml</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>SourceIndex</name><argumentList>
          <argument><name>Value</name><direction>out</direction><relatedStateVariable>SourceIndex</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>SetSourceIndex</name><argumentList>
          <argument><name>Value</name><direction>in</direction><relatedStateVariable>SourceIndex</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Source</name><argumentList>
          <argument><name>Index</name><direction>in</direction><relatedStateVariable>SourceIndex</relatedStateVariable></argument>
          <argument><name>SystemName</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
          <argument><name>Type</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
          <argument><name>Name</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
          <argument><name>Visible</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_Bool</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Attributes</name><argumentList>
          <argument><name>Value</name><direction>out</direction><relatedStateVariable>Attributes</relatedStateVariable></argument>
        </argumentList></action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="yes"><name>ManufacturerName</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ManufacturerInfo</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ManufacturerUrl</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ManufacturerImageUri</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ModelName</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ModelInfo</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ModelUrl</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ModelImageUri</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ProductRoom</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ProductName</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ProductInfo</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ProductUrl</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ProductImageUri</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Standby</name><dataType>boolean</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>SourceCount</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>SourceXml</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>SourceIndex</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Attributes</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_String</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_Bool</name><dataType>boolean</dataType></stateVariable>
      </serviceStateTable>
    </scpd>
    """

    public static let playlistSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action><name>Play</name></action>
        <action><name>Pause</name></action>
        <action><name>Stop</name></action>
        <action><name>Next</name></action>
        <action><name>Previous</name></action>
        <action><name>SetRepeat</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>Repeat</relatedStateVariable></argument></argumentList></action>
        <action><name>Repeat</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>Repeat</relatedStateVariable></argument></argumentList></action>
        <action><name>SetShuffle</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>Shuffle</relatedStateVariable></argument></argumentList></action>
        <action><name>Shuffle</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>Shuffle</relatedStateVariable></argument></argumentList></action>
        <action><name>SeekSecondAbsolute</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_UInt</relatedStateVariable></argument></argumentList></action>
        <action><name>SeekSecondRelative</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Int</relatedStateVariable></argument></argumentList></action>
        <action><name>SeekId</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>Id</relatedStateVariable></argument></argumentList></action>
        <action><name>SeekIndex</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_UInt</relatedStateVariable></argument></argumentList></action>
        <action><name>TransportState</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>TransportState</relatedStateVariable></argument></argumentList></action>
        <action><name>Id</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>Id</relatedStateVariable></argument></argumentList></action>
        <action><name>Read</name><argumentList>
          <argument><name>Id</name><direction>in</direction><relatedStateVariable>Id</relatedStateVariable></argument>
          <argument><name>Uri</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
          <argument><name>Metadata</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>ReadList</name><argumentList>
          <argument><name>IdList</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
          <argument><name>TrackList</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Insert</name><argumentList>
          <argument><name>AfterId</name><direction>in</direction><relatedStateVariable>Id</relatedStateVariable></argument>
          <argument><name>Uri</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
          <argument><name>Metadata</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_String</relatedStateVariable></argument>
          <argument><name>NewId</name><direction>out</direction><relatedStateVariable>Id</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>DeleteId</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>Id</relatedStateVariable></argument></argumentList></action>
        <action><name>DeleteAll</name></action>
        <action><name>TracksMax</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>TracksMax</relatedStateVariable></argument></argumentList></action>
        <action><name>IdArray</name><argumentList>
          <argument><name>Token</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_UInt</relatedStateVariable></argument>
          <argument><name>Array</name><direction>out</direction><relatedStateVariable>IdArray</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>IdArrayChanged</name><argumentList>
          <argument><name>Token</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_UInt</relatedStateVariable></argument>
          <argument><name>Value</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_Bool</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>ProtocolInfo</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>ProtocolInfo</relatedStateVariable></argument></argumentList></action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="yes"><name>TransportState</name><dataType>string</dataType><allowedValueList><allowedValue>Playing</allowedValue><allowedValue>Paused</allowedValue><allowedValue>Stopped</allowedValue><allowedValue>Buffering</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="yes"><name>Repeat</name><dataType>boolean</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Shuffle</name><dataType>boolean</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Id</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>IdArray</name><dataType>bin.base64</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>TracksMax</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>ProtocolInfo</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_UInt</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_Int</name><dataType>i4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_String</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_Bool</name><dataType>boolean</dataType></stateVariable>
      </serviceStateTable>
    </scpd>
    """

    public static let timeSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action><name>Time</name><argumentList>
          <argument><name>TrackCount</name><direction>out</direction><relatedStateVariable>TrackCount</relatedStateVariable></argument>
          <argument><name>Duration</name><direction>out</direction><relatedStateVariable>Duration</relatedStateVariable></argument>
          <argument><name>Seconds</name><direction>out</direction><relatedStateVariable>Seconds</relatedStateVariable></argument>
        </argumentList></action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="yes"><name>TrackCount</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Duration</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Seconds</name><dataType>ui4</dataType></stateVariable>
      </serviceStateTable>
    </scpd>
    """

    public static let infoSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action><name>Counters</name><argumentList>
          <argument><name>TrackCount</name><direction>out</direction><relatedStateVariable>TrackCount</relatedStateVariable></argument>
          <argument><name>DetailsCount</name><direction>out</direction><relatedStateVariable>DetailsCount</relatedStateVariable></argument>
          <argument><name>MetatextCount</name><direction>out</direction><relatedStateVariable>MetatextCount</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Track</name><argumentList>
          <argument><name>Uri</name><direction>out</direction><relatedStateVariable>Uri</relatedStateVariable></argument>
          <argument><name>Metadata</name><direction>out</direction><relatedStateVariable>Metadata</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Details</name><argumentList>
          <argument><name>Duration</name><direction>out</direction><relatedStateVariable>Duration</relatedStateVariable></argument>
          <argument><name>BitRate</name><direction>out</direction><relatedStateVariable>BitRate</relatedStateVariable></argument>
          <argument><name>BitDepth</name><direction>out</direction><relatedStateVariable>BitDepth</relatedStateVariable></argument>
          <argument><name>SampleRate</name><direction>out</direction><relatedStateVariable>SampleRate</relatedStateVariable></argument>
          <argument><name>Lossless</name><direction>out</direction><relatedStateVariable>Lossless</relatedStateVariable></argument>
          <argument><name>CodecName</name><direction>out</direction><relatedStateVariable>CodecName</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>Metatext</name><argumentList>
          <argument><name>Value</name><direction>out</direction><relatedStateVariable>Metatext</relatedStateVariable></argument>
        </argumentList></action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="yes"><name>TrackCount</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>DetailsCount</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>MetatextCount</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Uri</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Metadata</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Duration</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>BitRate</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>BitDepth</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>SampleRate</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Lossless</name><dataType>boolean</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>CodecName</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Metatext</name><dataType>string</dataType></stateVariable>
      </serviceStateTable>
    </scpd>
    """

    public static let volumeSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action><name>Characteristics</name><argumentList>
          <argument><name>VolumeMax</name><direction>out</direction><relatedStateVariable>VolumeMax</relatedStateVariable></argument>
          <argument><name>VolumeUnity</name><direction>out</direction><relatedStateVariable>VolumeUnity</relatedStateVariable></argument>
          <argument><name>VolumeSteps</name><direction>out</direction><relatedStateVariable>VolumeSteps</relatedStateVariable></argument>
          <argument><name>VolumeMilliDbPerStep</name><direction>out</direction><relatedStateVariable>VolumeMilliDbPerStep</relatedStateVariable></argument>
          <argument><name>BalanceMax</name><direction>out</direction><relatedStateVariable>BalanceMax</relatedStateVariable></argument>
          <argument><name>FadeMax</name><direction>out</direction><relatedStateVariable>FadeMax</relatedStateVariable></argument>
        </argumentList></action>
        <action><name>SetVolume</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>Volume</relatedStateVariable></argument></argumentList></action>
        <action><name>VolumeInc</name></action>
        <action><name>VolumeDec</name></action>
        <action><name>Volume</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>Volume</relatedStateVariable></argument></argumentList></action>
        <action><name>SetMute</name><argumentList><argument><name>Value</name><direction>in</direction><relatedStateVariable>Mute</relatedStateVariable></argument></argumentList></action>
        <action><name>Mute</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>Mute</relatedStateVariable></argument></argumentList></action>
        <action><name>VolumeLimit</name><argumentList><argument><name>Value</name><direction>out</direction><relatedStateVariable>VolumeLimit</relatedStateVariable></argument></argumentList></action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="yes"><name>Volume</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Mute</name><dataType>boolean</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Balance</name><dataType>i4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>Fade</name><dataType>i4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>VolumeLimit</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>VolumeMax</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>VolumeUnity</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>VolumeSteps</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>VolumeMilliDbPerStep</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>BalanceMax</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>FadeMax</name><dataType>ui4</dataType></stateVariable>
      </serviceStateTable>
    </scpd>
    """
}
