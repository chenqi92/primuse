import Foundation
import Testing
@testable import PrimuseKit

@Suite("投放音箱的音量范围")
struct DLNAVolumeRangeTests {
    private func description(_ volume: String) -> String {
        """
        <?xml version="1.0"?>
        <scpd xmlns="urn:schemas-upnp-org:service-1-0">
          <actionList><action><name>GetVolume</name><argumentList>
            <argument><name>CurrentVolume</name><relatedStateVariable>Volume</relatedStateVariable></argument>
          </argumentList></action></actionList>
          <serviceStateTable>
            <stateVariable sendEvents="no"><name>VolumeDB</name><dataType>i2</dataType>
              <allowedValueRange><minimum>-20480</minimum><maximum>0</maximum></allowedValueRange></stateVariable>
            \(volume)
          </serviceStateTable>
        </scpd>
        """
    }

    @Test("按音箱自己写的刻度换算，不越过它的最大值")
    func readsTheSpeakersOwnScale() throws {
        let range = try #require(DLNAVolumeRange(serviceDescription: description("""
            <stateVariable sendEvents="no"><name>Volume</name><dataType>ui2</dataType>
              <allowedValueRange><minimum>0</minimum><maximum>30</maximum><step>1</step></allowedValueRange></stateVariable>
            """)))
        #expect(range.minimum == 0 && range.maximum == 30)
        #expect(range.value(at: 0.5) == 15)
        #expect(range.value(at: 1) == 30)
        #expect(range.value(at: 7) == 30)
        #expect(range.value(at: -1) == 0)
        #expect(range.level(of: 15) == 0.5)
        #expect(range.level(of: 90) == 1)
    }

    @Test("本机接收端的服务说明读出来是 0 到 100，每一格来回换算不变")
    func roundTripsEveryStepOfOurOwnReceiver() throws {
        let range = try #require(DLNAVolumeRange(serviceDescription: DLNARendererAdvertisement.renderingControlSCPD))
        #expect(range == .percent)
        #expect((0...100).allSatisfy { range.value(at: range.level(of: $0)) == $0 })
    }

    @Test("没写范围、写得不通时不当真")
    func ignoresMissingOrNonsensicalRanges() {
        #expect(DLNAVolumeRange(serviceDescription: "") == nil)
        #expect(DLNAVolumeRange(serviceDescription: description("")) == nil)
        #expect(DLNAVolumeRange(serviceDescription: description("<stateVariable><name>Volume</name><dataType>ui2</dataType></stateVariable>")) == nil)
        #expect(DLNAVolumeRange(serviceDescription: description("""
            <stateVariable><name>Volume</name><allowedValueRange><minimum>0</minimum><maximum>0</maximum></allowedValueRange></stateVariable>
            """)) == nil)
    }

    @Test("从设备说明里找到音量服务自己的说明")
    func findsTheServiceDescription() throws {
        let base = try #require(URL(string: "http://speaker.test:8080/desc/device.xml"))
        func device(_ path: String) -> String {
            """
            <root><device><friendlyName>Speaker</friendlyName><serviceList>
              <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><SCPDURL>/av.xml</SCPDURL></service>
              <service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>\(path)</service>
            </serviceList></device></root>
            """
        }
        #expect(DLNAVolumeRange.serviceDescriptionURL(inDeviceDescription: device("<SCPDURL>/rc.xml</SCPDURL>"), baseURL: base)?.absoluteString
            == "http://speaker.test:8080/rc.xml")
        #expect(DLNAVolumeRange.serviceDescriptionURL(inDeviceDescription: device("<SCPDURL>rc.xml</SCPDURL>"), baseURL: base)?.absoluteString
            == "http://speaker.test:8080/desc/rc.xml")
        #expect(DLNAVolumeRange.serviceDescriptionURL(inDeviceDescription: device(""), baseURL: base) == nil)
    }
}
