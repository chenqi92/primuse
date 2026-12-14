import CryptoKit
import Foundation

/// Keeps discovery URLs tied to a listener that has actually become ready.
public struct DLNARendererAdvertisement: Sendable {
    public private(set) var requestedPort: UInt16?
    public private(set) var listeningPort: UInt16?

    public init(preferredPort: UInt16 = 49152) {
        requestedPort = preferredPort
    }

    public mutating func listenerReady(port: UInt16) {
        listeningPort = port == 0 ? nil : port
    }

    public mutating func listenerUnavailable(addressInUse: Bool = false) {
        listeningPort = nil
        if addressInUse { requestedPort = nil }
    }

    public func location(host: String) -> String? {
        guard let listeningPort, !host.isEmpty else { return nil }
        return "http://\(host):\(listeningPort)/device.xml"
    }

    public static func deviceTypes(uuid: String) -> [String] {
        [
            "upnp:rootdevice",
            "uuid:\(uuid)",
            "urn:schemas-upnp-org:device:MediaRenderer:1",
            "urn:schemas-upnp-org:service:AVTransport:1",
            "urn:schemas-upnp-org:service:RenderingControl:1",
            "urn:schemas-upnp-org:service:ConnectionManager:1",
        ] + DLNAOpenHomeProtocol.serviceTypes
    }

    public static func responseTypes(searchTarget: String, uuid: String) -> [String] {
        let target = searchTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let types = deviceTypes(uuid: uuid)
        if target.caseInsensitiveCompare("ssdp:all") == .orderedSame { return types }
        return types.filter { $0.caseInsensitiveCompare(target) == .orderedSame }
    }

    public static func normalizedName(_ value: String, fallback: String) -> String {
        let name = value.components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((name.isEmpty ? fallback : name).prefix(63))
    }

    public static func deviceDescriptionXML(friendlyName: String, deviceUUID: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0">
          <specVersion><major>1</major><minor>0</minor></specVersion>
          <device>
            <dlna:X_DLNADOC xmlns:dlna="urn:schemas-dlna-org:device-1-0">DMR-1.50</dlna:X_DLNADOC>
            <dlna:X_DLNACAP xmlns:dlna="urn:schemas-dlna-org:device-1-0"></dlna:X_DLNACAP>
            <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
            <friendlyName>\(DLNADIDLLiteBuilder.xmlEscape(friendlyName))</friendlyName>
            <manufacturer>Welape</manufacturer>
            <manufacturerURL>https://welape.com</manufacturerURL>
            <modelDescription>Primuse Media Renderer</modelDescription>
            <modelName>Primuse</modelName>
            <modelNumber>1.0</modelNumber>
            <modelURL>https://welape.com/primuse</modelURL>
            <serialNumber>\(deviceUUID.prefix(12))</serialNumber>
            <UDN>uuid:\(deviceUUID)</UDN>
            <UPC>000000000000</UPC>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
                <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
                <SCPDURL>/AVTransport.xml</SCPDURL>
                <controlURL>/control/AVTransport</controlURL>
                <eventSubURL>/event/AVTransport</eventSubURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
                <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
                <SCPDURL>/RenderingControl.xml</SCPDURL>
                <controlURL>/control/RenderingControl</controlURL>
                <eventSubURL>/event/RenderingControl</eventSubURL>
              </service>
              <service>
                <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
                <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>
                <SCPDURL>/ConnectionManager.xml</SCPDURL>
                <controlURL>/control/ConnectionManager</controlURL>
                <eventSubURL>/event/ConnectionManager</eventSubURL>
              </service>
              <service>
                <serviceType>urn:av-openhome-org:service:Product:1</serviceType>
                <serviceId>urn:av-openhome-org:serviceId:Product</serviceId>
                <SCPDURL>/OpenHome/Product.xml</SCPDURL>
                <controlURL>/control/OpenHome/Product</controlURL>
                <eventSubURL>/event/OpenHome/Product</eventSubURL>
              </service>
              <service>
                <serviceType>urn:av-openhome-org:service:Playlist:1</serviceType>
                <serviceId>urn:av-openhome-org:serviceId:Playlist</serviceId>
                <SCPDURL>/OpenHome/Playlist.xml</SCPDURL>
                <controlURL>/control/OpenHome/Playlist</controlURL>
                <eventSubURL>/event/OpenHome/Playlist</eventSubURL>
              </service>
              <service>
                <serviceType>urn:av-openhome-org:service:Time:1</serviceType>
                <serviceId>urn:av-openhome-org:serviceId:Time</serviceId>
                <SCPDURL>/OpenHome/Time.xml</SCPDURL>
                <controlURL>/control/OpenHome/Time</controlURL>
                <eventSubURL>/event/OpenHome/Time</eventSubURL>
              </service>
              <service>
                <serviceType>urn:av-openhome-org:service:Info:1</serviceType>
                <serviceId>urn:av-openhome-org:serviceId:Info</serviceId>
                <SCPDURL>/OpenHome/Info.xml</SCPDURL>
                <controlURL>/control/OpenHome/Info</controlURL>
                <eventSubURL>/event/OpenHome/Info</eventSubURL>
              </service>
              <service>
                <serviceType>urn:av-openhome-org:service:Volume:1</serviceType>
                <serviceId>urn:av-openhome-org:serviceId:Volume</serviceId>
                <SCPDURL>/OpenHome/Volume.xml</SCPDURL>
                <controlURL>/control/OpenHome/Volume</controlURL>
                <eventSubURL>/event/OpenHome/Volume</eventSubURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
    }

    public static let avTransportSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action>
          <name>SetAVTransportURI</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>CurrentURI</name><direction>in</direction><relatedStateVariable>AVTransportURI</relatedStateVariable></argument>
            <argument><name>CurrentURIMetaData</name><direction>in</direction><relatedStateVariable>AVTransportURIMetaData</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>SetNextAVTransportURI</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>NextURI</name><direction>in</direction><relatedStateVariable>NextAVTransportURI</relatedStateVariable></argument>
            <argument><name>NextURIMetaData</name><direction>in</direction><relatedStateVariable>NextAVTransportURIMetaData</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>Play</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Speed</name><direction>in</direction><relatedStateVariable>TransportPlaySpeed</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>Pause</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>Stop</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>Next</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>Previous</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>Seek</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Unit</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_SeekMode</relatedStateVariable></argument>
            <argument><name>Target</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_SeekTarget</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetMediaInfo</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>NrTracks</name><direction>out</direction><relatedStateVariable>NumberOfTracks</relatedStateVariable></argument>
            <argument><name>MediaDuration</name><direction>out</direction><relatedStateVariable>CurrentMediaDuration</relatedStateVariable></argument>
            <argument><name>CurrentURI</name><direction>out</direction><relatedStateVariable>AVTransportURI</relatedStateVariable></argument>
            <argument><name>CurrentURIMetaData</name><direction>out</direction><relatedStateVariable>AVTransportURIMetaData</relatedStateVariable></argument>
            <argument><name>NextURI</name><direction>out</direction><relatedStateVariable>AVTransportURI</relatedStateVariable></argument>
            <argument><name>NextURIMetaData</name><direction>out</direction><relatedStateVariable>AVTransportURIMetaData</relatedStateVariable></argument>
            <argument><name>PlayMedium</name><direction>out</direction><relatedStateVariable>PlaybackStorageMedium</relatedStateVariable></argument>
            <argument><name>RecordMedium</name><direction>out</direction><relatedStateVariable>RecordStorageMedium</relatedStateVariable></argument>
            <argument><name>WriteStatus</name><direction>out</direction><relatedStateVariable>RecordMediumWriteStatus</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetTransportSettings</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>PlayMode</name><direction>out</direction><relatedStateVariable>CurrentPlayMode</relatedStateVariable></argument>
            <argument><name>RecQualityMode</name><direction>out</direction><relatedStateVariable>CurrentRecordQualityMode</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetDeviceCapabilities</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>PlayMedia</name><direction>out</direction><relatedStateVariable>PossiblePlaybackStorageMedia</relatedStateVariable></argument>
            <argument><name>RecMedia</name><direction>out</direction><relatedStateVariable>PossibleRecordStorageMedia</relatedStateVariable></argument>
            <argument><name>RecQualityModes</name><direction>out</direction><relatedStateVariable>PossibleRecordQualityModes</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetTransportInfo</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>CurrentTransportState</name><direction>out</direction><relatedStateVariable>TransportState</relatedStateVariable></argument>
            <argument><name>CurrentTransportStatus</name><direction>out</direction><relatedStateVariable>TransportStatus</relatedStateVariable></argument>
            <argument><name>CurrentSpeed</name><direction>out</direction><relatedStateVariable>TransportPlaySpeed</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetPositionInfo</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Track</name><direction>out</direction><relatedStateVariable>CurrentTrack</relatedStateVariable></argument>
            <argument><name>TrackDuration</name><direction>out</direction><relatedStateVariable>CurrentTrackDuration</relatedStateVariable></argument>
            <argument><name>TrackMetaData</name><direction>out</direction><relatedStateVariable>CurrentTrackMetaData</relatedStateVariable></argument>
            <argument><name>TrackURI</name><direction>out</direction><relatedStateVariable>CurrentTrackURI</relatedStateVariable></argument>
            <argument><name>RelTime</name><direction>out</direction><relatedStateVariable>RelativeTimePosition</relatedStateVariable></argument>
            <argument><name>AbsTime</name><direction>out</direction><relatedStateVariable>AbsoluteTimePosition</relatedStateVariable></argument>
            <argument><name>RelCount</name><direction>out</direction><relatedStateVariable>RelativeCounterPosition</relatedStateVariable></argument>
            <argument><name>AbsCount</name><direction>out</direction><relatedStateVariable>AbsoluteCounterPosition</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetCurrentTransportActions</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Actions</name><direction>out</direction><relatedStateVariable>CurrentTransportActions</relatedStateVariable></argument>
          </argumentList>
        </action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_InstanceID</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>AVTransportURI</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>AVTransportURIMetaData</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>NextAVTransportURI</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>NextAVTransportURIMetaData</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>TransportPlaySpeed</name><dataType>string</dataType><allowedValueList><allowedValue>1</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_SeekMode</name><dataType>string</dataType><allowedValueList><allowedValue>REL_TIME</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_SeekTarget</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>TransportState</name><dataType>string</dataType><allowedValueList><allowedValue>STOPPED</allowedValue><allowedValue>TRANSITIONING</allowedValue><allowedValue>PLAYING</allowedValue><allowedValue>PAUSED_PLAYBACK</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="yes"><name>TransportStatus</name><dataType>string</dataType><allowedValueList><allowedValue>OK</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentTransportActions</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentPlayMode</name><dataType>string</dataType><allowedValueList><allowedValue>NORMAL</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentRecordQualityMode</name><dataType>string</dataType><allowedValueList><allowedValue>NOT_IMPLEMENTED</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>PossiblePlaybackStorageMedia</name><dataType>string</dataType><allowedValueList><allowedValue>NETWORK</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>PossibleRecordStorageMedia</name><dataType>string</dataType><allowedValueList><allowedValue>NOT_IMPLEMENTED</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>PossibleRecordQualityModes</name><dataType>string</dataType><allowedValueList><allowedValue>NOT_IMPLEMENTED</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>NumberOfTracks</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>PlaybackStorageMedium</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>RecordStorageMedium</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>RecordMediumWriteStatus</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentTrack</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentMediaDuration</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentTrackDuration</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentTrackURI</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>CurrentTrackMetaData</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>RelativeTimePosition</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>AbsoluteTimePosition</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>RelativeCounterPosition</name><dataType>i4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>AbsoluteCounterPosition</name><dataType>i4</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>LastChange</name><dataType>string</dataType></stateVariable>
      </serviceStateTable>
    </scpd>
    """

    public static let renderingControlSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action>
          <name>GetVolume</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
            <argument><name>CurrentVolume</name><direction>out</direction><relatedStateVariable>Volume</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>SetVolume</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
            <argument><name>DesiredVolume</name><direction>in</direction><relatedStateVariable>Volume</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetMute</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
            <argument><name>CurrentMute</name><direction>out</direction><relatedStateVariable>Mute</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>SetMute</name>
          <argumentList>
            <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
            <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
            <argument><name>DesiredMute</name><direction>in</direction><relatedStateVariable>Mute</relatedStateVariable></argument>
          </argumentList>
        </action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="yes"><name>Volume</name><dataType>ui2</dataType><allowedValueRange><minimum>0</minimum><maximum>100</maximum><step>1</step></allowedValueRange></stateVariable>
        <stateVariable sendEvents="yes"><name>Mute</name><dataType>boolean</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_InstanceID</name><dataType>ui4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_Channel</name><dataType>string</dataType><allowedValueList><allowedValue>Master</allowedValue></allowedValueList></stateVariable>
      </serviceStateTable>
    </scpd>
    """

    public static let connectionManagerSCPD = """
    <?xml version="1.0" encoding="UTF-8"?>
    <scpd xmlns="urn:schemas-upnp-org:service-1-0">
      <specVersion><major>1</major><minor>0</minor></specVersion>
      <actionList>
        <action>
          <name>GetProtocolInfo</name>
          <argumentList>
            <argument><name>Source</name><direction>out</direction><relatedStateVariable>SourceProtocolInfo</relatedStateVariable></argument>
            <argument><name>Sink</name><direction>out</direction><relatedStateVariable>SinkProtocolInfo</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetCurrentConnectionIDs</name>
          <argumentList>
            <argument><name>ConnectionIDs</name><direction>out</direction><relatedStateVariable>CurrentConnectionIDs</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>GetCurrentConnectionInfo</name>
          <argumentList>
            <argument><name>ConnectionID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable></argument>
            <argument><name>RcsID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_RcsID</relatedStateVariable></argument>
            <argument><name>AVTransportID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_AVTransportID</relatedStateVariable></argument>
            <argument><name>ProtocolInfo</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ProtocolInfo</relatedStateVariable></argument>
            <argument><name>PeerConnectionManager</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ConnectionManager</relatedStateVariable></argument>
            <argument><name>PeerConnectionID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable></argument>
            <argument><name>Direction</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_Direction</relatedStateVariable></argument>
            <argument><name>Status</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ConnectionStatus</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>PrepareForConnection</name>
          <argumentList>
            <argument><name>RemoteProtocolInfo</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_ProtocolInfo</relatedStateVariable></argument>
            <argument><name>PeerConnectionManager</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_ConnectionManager</relatedStateVariable></argument>
            <argument><name>PeerConnectionID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable></argument>
            <argument><name>Direction</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Direction</relatedStateVariable></argument>
            <argument><name>ConnectionID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable></argument>
            <argument><name>AVTransportID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_AVTransportID</relatedStateVariable></argument>
            <argument><name>RcsID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_RcsID</relatedStateVariable></argument>
          </argumentList>
        </action>
        <action>
          <name>ConnectionComplete</name>
          <argumentList>
            <argument><name>ConnectionID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable></argument>
          </argumentList>
        </action>
      </actionList>
      <serviceStateTable>
        <stateVariable sendEvents="yes"><name>SourceProtocolInfo</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>SinkProtocolInfo</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="yes"><name>CurrentConnectionIDs</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionStatus</name><dataType>string</dataType><allowedValueList><allowedValue>OK</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionManager</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_Direction</name><dataType>string</dataType><allowedValueList><allowedValue>Input</allowedValue></allowedValueList></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_ProtocolInfo</name><dataType>string</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionID</name><dataType>i4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_AVTransportID</name><dataType>i4</dataType></stateVariable>
        <stateVariable sendEvents="no"><name>A_ARG_TYPE_RcsID</name><dataType>i4</dataType></stateVariable>
      </serviceStateTable>
    </scpd>
    """
}


// MARK: - DLNA Renderer Transport & Metadata Policy

/// 解析自控制点 `SetAVTransportURI` / `SetNextAVTransportURI` / OpenHome `Insert` 的单曲描述。
public struct DLNARendererMediaItem: Sendable, Equatable {
    public var uri: String
    public var url: URL
    public var metadata: String
    public var title: String
    public var artist: String?
    public var album: String?
    public var artworkURI: String?
    public var duration: TimeInterval?
    public var fileFormat: AudioFormat
    public var audioCodec: AudioFormat?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var bitRateKbps: Int?

    public init(
        uri: String,
        url: URL,
        metadata: String,
        title: String,
        artist: String? = nil,
        album: String? = nil,
        artworkURI: String? = nil,
        duration: TimeInterval? = nil,
        fileFormat: AudioFormat = .mp3,
        audioCodec: AudioFormat? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        bitRateKbps: Int? = nil
    ) {
        self.uri = uri
        self.url = url
        self.metadata = metadata
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkURI = artworkURI
        self.duration = duration
        self.fileFormat = fileFormat
        self.audioCodec = audioCodec
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.bitRateKbps = bitRateKbps
    }

    public func merging(probed: DLNAProbedAudioInfo?) -> DLNARendererMediaItem {
        guard let probed else { return self }
        var copy = self
        if let probedFormat = probed.format, url.pathExtension.isEmpty || copy.fileFormat == .mp3 {
            copy.fileFormat = probedFormat
        }
        if let codec = probed.audioCodec {
            copy.audioCodec = codec
        }
        if let sr = probed.sampleRate, sr > 0 {
            copy.sampleRate = sr
        }
        if let bits = probed.bitDepth, bits > 0 {
            copy.bitDepth = bits
        }
        if let kbps = probed.bitRateKbps, kbps > 0 {
            copy.bitRateKbps = kbps
        }
        if let dur = probed.duration, dur.isFinite, dur > 0 {
            copy.duration = dur
        }
        return copy
    }
}

/// 控制点装载或清空 URI 请求的解析结果。
public enum DLNARendererURIRequest: Sendable, Equatable {
    /// UPnP AVTransport:1 允许传入空字符串以清空当前或预装 URI。
    case clear
    case load(DLNARendererMediaItem)
    case invalid(reason: String)
}

/// Primuse 作为 UPnP/DLNA MediaRenderer（DMR）时的传输状态机与元数据解析策略。
public enum DLNARendererTransportPolicy {
    /// DLNA 接收曲目自然播完时的收尾策略：隔离本机列表循环、随机续播与单首停止点，
    /// 保证无预装下一首时向 UPnP 控制点汇报 `STOPPED` 以触发远端自动切下一首。
    public enum DLNATrackEndAction: Equatable, Sendable {
        case advanceToPreparedUpcoming
        case replayCurrent
        case stopAndReportToController
    }

    public static let handoffKeepAliveGraceSeconds: TimeInterval = 15

    public static func trackEndAction(
        hasPrebufferedUpcomingDLNATrack: Bool,
        repeatMode: RepeatMode
    ) -> DLNATrackEndAction {
        if hasPrebufferedUpcomingDLNATrack {
            return .advanceToPreparedUpcoming
        }
        if repeatMode == .one {
            return .replayCurrent
        }
        return .stopAndReportToController
    }

    public static func shouldMaintainReceiverKeepAlive(
        isRunning: Bool,
        keepAliveInBackground: Bool,
        isInTrackEndHandoffGrace: Bool,
        isPlaying: Bool,
        isCastingOutward: Bool
    ) -> Bool {
        isRunning
            && (keepAliveInBackground || isInTrackEndHandoffGrace)
            && !isPlaying
            && !isCastingOutward
    }

    /// 计算对外汇报的 `CurrentTransportState`。
    ///
    /// 单曲自然播完时 `AudioPlayerService.stopAtTrackEnd()` 会保留 `currentSong` 以维持本机播放栏，
    /// 同时置 `isAtTrackEnd = true`、`isPlaying = false`。此时对 UPnP 控制点必须汇报 `STOPPED`
    /// 而非 `PAUSED_PLAYBACK`，否则依赖轮询状态切歌的控制点（如 QQ 音乐）会一直停在当前曲目。
    public static func transportState(
        hasPendingStart: Bool,
        isLoading: Bool,
        isPlaying: Bool,
        hasCurrentSong: Bool,
        isAtTrackEnd: Bool
    ) -> String {
        if hasPendingStart || isLoading { return "TRANSITIONING" }
        if isPlaying { return "PLAYING" }
        if hasCurrentSong && !isAtTrackEnd { return "PAUSED_PLAYBACK" }
        return "STOPPED"
    }

    /// 同一控制点在缓冲或起播期间重发相同 URI 的 `SetAVTransportURI` 时是否保持当前会话不中断。
    public static func shouldKeepActivePlaybackOnPrepare(
        isSameController: Bool,
        requestedURI: String,
        currentPreparedURI: String?,
        hasPendingStart: Bool,
        isPlayerLoading: Bool,
        isPlayerPlaying: Bool,
        isAtTrackEnd: Bool,
        currentSongFilePath: String?
    ) -> Bool {
        guard isSameController, currentPreparedURI == requestedURI else { return false }
        if hasPendingStart { return true }
        guard !isAtTrackEnd, isPlayerLoading || isPlayerPlaying else { return false }
        return currentSongFilePath == requestedURI
    }

    /// 播放器尚未解析出流时长前，回退使用 DIDL-Lite `<res duration="...">` 声明的曲目时长。
    public static func effectiveDuration(
        playerDuration: TimeInterval,
        itemDuration: TimeInterval?
    ) -> TimeInterval {
        if playerDuration.isFinite, playerDuration > 0 {
            return playerDuration
        }
        if let itemDuration, itemDuration.isFinite, itemDuration > 0 {
            return itemDuration
        }
        return 0
    }

    /// 解析 `SetAVTransportURI` 或 `SetNextAVTransportURI` 的 SOAP 请求体。
    public static func parseTransportURIRequest(
        uriTag: String,
        metadataTag: String,
        from body: String,
        fallbackTitle: String
    ) -> DLNARendererURIRequest {
        guard let extractedURI = DLNADIDLLiteBuilder.extractTagPreservingSelfClosingEmpty(uriTag, from: body) else {
            return .invalid(reason: "missing \(uriTag)")
        }
        let rawURI = extractedURI.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawURI.isEmpty {
            return .clear
        }
        guard let url = parseHTTPMediaURL(rawURI) else {
            if let schemeEnd = rawURI.range(of: "://")?.lowerBound {
                let scheme = String(rawURI[..<schemeEnd]).lowercased()
                if scheme != "http", scheme != "https" {
                    return .invalid(reason: "unsupported scheme '\(scheme)'")
                }
            }
            return .invalid(reason: "malformed \(uriTag)")
        }

        let metadata = (DLNADIDLLiteBuilder.extractTag(metadataTag, from: body) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let titleCandidate = nonEmpty(DLNADIDLLiteBuilder.extractTag("dc:title", from: metadata))
            ?? nonEmpty(DLNADIDLLiteBuilder.extractTag("title", from: metadata))
            ?? nonEmpty(url.deletingPathExtension().lastPathComponent.removingPercentEncoding)
            ?? fallbackTitle
        let artist = nonEmpty(DLNADIDLLiteBuilder.extractTag("upnp:artist", from: metadata))
            ?? nonEmpty(DLNADIDLLiteBuilder.extractTag("dc:creator", from: metadata))
            ?? nonEmpty(DLNADIDLLiteBuilder.extractTag("creator", from: metadata))
        let album = nonEmpty(DLNADIDLLiteBuilder.extractTag("upnp:album", from: metadata))
            ?? nonEmpty(DLNADIDLLiteBuilder.extractTag("album", from: metadata))
        let artworkURI = nonEmpty(DLNADIDLLiteBuilder.extractTag("upnp:albumArtURI", from: metadata))
            ?? nonEmpty(DLNADIDLLiteBuilder.extractTag("albumArtURI", from: metadata))
        let validatedArtworkURI = artworkURI.flatMap { parseHTTPMediaURL($0)?.absoluteString }
        let resAttributes = firstResourceTagAttributes(in: metadata)
        let duration = resAttributes["duration"].flatMap { raw -> TimeInterval? in
            let parsed = DLNADIDLLiteBuilder.parseTime(raw)
            return parsed.isFinite && parsed > 0 ? parsed : nil
        }
        let sampleRate = resAttributes["samplefrequency"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        let bitDepth = resAttributes["bitspersample"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        let bitRateKbps = resAttributes["bitrate"].flatMap { Int64($0) }.flatMap { bytesPerSec -> Int? in
            guard bytesPerSec > 0 else { return nil }
            return Int((Double(bytesPerSec) * 8 / 1_000).rounded())
        }
        let mimeType = resAttributes["protocolinfo"].flatMap(extractProtocolInfoMIMEType)
        let format = inferredAudioFormat(pathExtension: url.pathExtension, mimeType: mimeType)

        return .load(
            DLNARendererMediaItem(
                uri: rawURI,
                url: url,
                metadata: metadata,
                title: titleCandidate,
                artist: artist,
                album: album,
                artworkURI: validatedArtworkURI,
                duration: duration,
                fileFormat: format,
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                bitRateKbps: bitRateKbps
            )
        )
    }

    /// 为同一首投屏曲目生成稳定的临时 ID，使重播或无缝切歌时能复用已缓存的在线歌词与封面。
    public static func stableSongID(for item: DLNARendererMediaItem, fallbackTitle: String) -> String {
        let normalizedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedArtist = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedAlbum = (item.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let seed: String
        if !normalizedTitle.isEmpty, normalizedTitle != fallbackTitle.lowercased(),
           !normalizedArtist.isEmpty || !normalizedAlbum.isEmpty {
            seed = "meta|\(normalizedTitle)|\(normalizedArtist)|\(normalizedAlbum)"
        } else {
            let host = item.url.host?.lowercased() ?? ""
            let path = item.url.path
            seed = path.isEmpty ? "uri|\(item.uri)" : "url|\(host)\(path)"
        }
        let digest = SHA256.hash(data: Data(seed.utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "dlna:\(hex)"
    }

    public static func audioSpecBadgeText(
        format: AudioFormat,
        audioCodec: AudioFormat?,
        sampleRate: Int?,
        bitDepth: Int?
    ) -> String {
        let displayFormat = (audioCodec ?? format).displayName
        var parts: [String] = [displayFormat]
        if format == .dsf || format == .dff {
            if let sampleRate, sampleRate >= 2_822_400 {
                let multiple = Int((Double(sampleRate) / 44_100).rounded())
                parts.append("DSD\(multiple)")
            }
            return parts.joined(separator: " · ")
        }
        var detail: [String] = []
        if let bitDepth, bitDepth > 0 {
            detail.append("\(bitDepth)-bit")
        }
        if let sampleRate, sampleRate > 0 {
            let khz = Double(sampleRate) / 1_000
            let khzText = khz.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0f kHz", khz)
                : String(format: "%.1f kHz", khz)
            detail.append(khzText)
        }
        if !detail.isEmpty {
            parts.append(detail.joined(separator: " / "))
        }
        return parts.joined(separator: " · ")
    }

    public static func inferredAudioFormat(pathExtension: String, mimeType: String?) -> AudioFormat {
        if !pathExtension.isEmpty, let byExt = AudioFormat.from(fileExtension: pathExtension) {
            return byExt
        }
        if let rawMIME = mimeType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
            switch rawMIME {
            case "audio/flac", "audio/x-flac": return .flac
            case "audio/wav", "audio/x-wav", "audio/wave", "audio/l16": return .wav
            case "audio/aiff", "audio/x-aiff": return .aiff
            case "audio/mp4", "audio/x-m4a", "audio/m4a": return .m4a
            case "audio/aac", "audio/aacp": return .aac
            case "audio/mpeg", "audio/mp3": return .mp3
            case "audio/ogg", "application/ogg": return .ogg
            case "audio/opus": return .opus
            case "audio/x-dsf", "audio/dsf", "audio/x-dsd", "audio/dsd": return .dsf
            case "audio/x-dff", "audio/dff": return .dff
            case "audio/ape", "audio/x-ape", "audio/x-monkeys-audio": return .ape
            case "audio/x-wavpack", "audio/wavpack": return .wv
            case "audio/x-ms-wma": return .wma
            default: break
            }
        }
        return .mp3
    }

    private static func parseHTTPMediaURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func extractProtocolInfoMIMEType(_ protocolInfo: String) -> String? {
        let parts = protocolInfo.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }
        let mime = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        return mime.isEmpty || mime == "*" ? nil : mime
    }

    private static func firstResourceTagAttributes(in didl: String) -> [String: String] {
        guard !didl.isEmpty else { return [:] }
        var cursor = didl.startIndex
        while let lt = didl[cursor...].firstIndex(of: "<") {
            let afterLT = didl.index(after: lt)
            guard afterLT < didl.endIndex,
                  let gt = didl[afterLT...].firstIndex(of: ">") else {
                return [:]
            }
            let token = didl[afterLT..<gt]
            if !token.hasPrefix("/"), !token.hasPrefix("?"), !token.hasPrefix("!") {
                let rawName = token.prefix { !$0.isWhitespace && $0 != "/" }
                let localName = rawName.split(separator: ":").last.map(String.init) ?? String(rawName)
                if localName.lowercased() == "res" {
                    let attrRegion = String(token.dropFirst(rawName.count))
                    return parseXMLAttributes(attrRegion)
                }
            }
            cursor = didl.index(after: gt)
        }
        return [:]
    }

    private static func parseXMLAttributes(_ source: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = source.startIndex
        while index < source.endIndex {
            while index < source.endIndex,
                  source[index].isWhitespace || source[index] == "/" {
                index = source.index(after: index)
            }
            guard index < source.endIndex else { break }
            let nameStart = index
            while index < source.endIndex,
                  !source[index].isWhitespace,
                  source[index] != "=",
                  source[index] != "/" {
                index = source.index(after: index)
            }
            let name = String(source[nameStart..<index]).lowercased()
            while index < source.endIndex, source[index].isWhitespace {
                index = source.index(after: index)
            }
            guard index < source.endIndex, source[index] == "=" else {
                while index < source.endIndex, !source[index].isWhitespace {
                    index = source.index(after: index)
                }
                continue
            }
            index = source.index(after: index)
            while index < source.endIndex, source[index].isWhitespace {
                index = source.index(after: index)
            }
            guard index < source.endIndex else { break }
            let quote = source[index]
            guard quote == "\"" || quote == "'" else {
                let valStart = index
                while index < source.endIndex, !source[index].isWhitespace {
                    index = source.index(after: index)
                }
                if !name.isEmpty {
                    result[name] = DLNADIDLLiteBuilder.xmlUnescape(String(source[valStart..<index]))
                }
                continue
            }
            index = source.index(after: index)
            let valStart = index
            guard let closeQuote = source[valStart...].firstIndex(of: quote) else { break }
            if !name.isEmpty {
                result[name] = DLNADIDLLiteBuilder.xmlUnescape(String(source[valStart..<closeQuote]))
            }
            index = source.index(after: closeQuote)
        }
        return result
    }
}
