import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectBindingSyncTests {
    private static let binding = PalveniConnectBinding(
        controlURL: "https://connect.example.com",
        nodeID: "node-1",
        nodeName: "Home NAS",
        serviceID: "navidrome",
        serviceName: "Navidrome",
        scheme: "http"
    )

    private func source(binding: PalveniConnectBinding? = Self.binding, name: String = "Navidrome") -> MusicSource {
        MusicSource(
            id: "nd",
            name: name,
            type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 4533, useSsl: false)
            ),
            palveniConnect: binding
        )
    }

    /// 还不认识绑定的版本把源读进来再存回去:两个键都丢了。
    private func savedByOlderBuild(_ source: MusicSource) throws -> MusicSource {
        let data = try JSONEncoder().encode(source)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "palveniConnect")
        object.removeValue(forKey: "palveniConnectWriter")
        return try JSONDecoder().decode(MusicSource.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func roundTrip(_ source: MusicSource) throws -> MusicSource {
        try JSONDecoder().decode(MusicSource.self, from: JSONEncoder().encode(source))
    }

    @Test func thisBuildAlwaysWritesTheMark() throws {
        let data = try JSONEncoder().encode(source(binding: nil))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["palveniConnectWriter"] as? Bool == true)
        #expect(object["palveniConnect"] == nil)
        #expect(try roundTrip(source(binding: nil)).palveniConnectWriter.knowsBinding)
    }

    @Test func jsonWithoutTheMarkCameFromAnOlderBuild() throws {
        let older = try savedByOlderBuild(source())
        #expect(older.palveniConnect == nil)
        #expect(!older.palveniConnectWriter.knowsBinding)
    }

    @Test func theMarkIsProvenanceNotContent() throws {
        // 同一份源各经过一次 JSON:修改时间和日期精度都一样,只差标记。
        let base = source(binding: nil)
        let older = try savedByOlderBuild(base)
        let newer = try roundTrip(base)
        #expect(!older.palveniConnectWriter.knowsBinding && newer.palveniConnectWriter.knowsBinding)
        #expect(older == newer)
        #expect(older.hashValue == newer.hashValue)
    }

    @Test func anOlderBuildsSaveKeepsTheLocalBinding() throws {
        let local = source()
        var remote = try savedByOlderBuild(local)
        remote.name = "Renamed on an older build"
        let merged = remote.mergingPalveniConnect(fromLocal: local)
        #expect(merged.name == "Renamed on an older build")
        #expect(merged.palveniConnect == Self.binding)
        #expect(merged.palveniConnectWriter.knowsBinding)
    }

    @Test func aRemovalOnANewerBuildStillPropagates() throws {
        let local = source()
        let remote = try roundTrip(source(binding: nil))
        let merged = remote.mergingPalveniConnect(fromLocal: local)
        #expect(merged.palveniConnect == nil)
    }

    @Test func anEditThatLeavesTheBindingAloneKeepsItsProvenance() throws {
        // 旧版本存回来的源在编辑页里只改了名字:编辑页新建的那份源带的是默认标记,存回去时要换回原来的。
        let stored = try savedByOlderBuild(source())
        let edited = source(binding: nil, name: "Renamed")
            .applyingPalveniConnectEdit(stored.palveniConnect, original: stored)
        #expect(edited.name == "Renamed")
        #expect(edited.palveniConnect == nil)
        #expect(!edited.palveniConnectWriter.knowsBinding)

        let kept = source(binding: nil).applyingPalveniConnectEdit(Self.binding, original: source())
        #expect(kept.palveniConnect == Self.binding)
        #expect(kept.palveniConnectWriter.knowsBinding)
    }

    @Test func aPickedOrRemovedBindingIsWrittenAsKnown() throws {
        let stored = try savedByOlderBuild(source())
        let picked = source(binding: nil).applyingPalveniConnectEdit(Self.binding, original: stored)
        #expect(picked.palveniConnect == Self.binding)
        #expect(picked.palveniConnectWriter.knowsBinding)

        let removed = source().applyingPalveniConnectEdit(nil, original: source())
        #expect(removed.palveniConnect == nil)
        #expect(removed.palveniConnectWriter.knowsBinding)

        let added = source(binding: nil).applyingPalveniConnectEdit(Self.binding, original: nil)
        #expect(added.palveniConnect == Self.binding)
    }

    @Test func aPickedHTTPSBindingGetsTheSourcesCertificateHost() {
        var https = Self.binding
        https.scheme = "https"
        var nas = source(binding: nil)
        nas.connectionConfiguration = SourceConnectionConfiguration(
            publicEndpoint: SourceConnectionEndpoint(host: "music.example.com", port: 443, useSsl: true)
        )
        #expect(nas.applyingPalveniConnectEdit(https, original: nil).palveniConnect?.originalHost == "music.example.com")
    }

    @Test func aNewBindingFromAnotherDeviceArrives() throws {
        let local = try savedByOlderBuild(source(binding: nil))
        let remote = try roundTrip(source())
        #expect(remote.mergingPalveniConnect(fromLocal: local).palveniConnect == Self.binding)
    }

    @Test func aLocalRowThatNeverKnewTheBindingStaysUnauthoritative() throws {
        // 本机这行也是旧版本写的:留下的仍是「不知道」,传出去不会被别的设备当成删掉了绑定。
        let local = try savedByOlderBuild(source(binding: nil))
        let remote = try savedByOlderBuild(source(binding: nil, name: "Renamed"))
        let merged = remote.mergingPalveniConnect(fromLocal: local)
        #expect(merged.palveniConnect == nil)
        #expect(!merged.palveniConnectWriter.knowsBinding)
        #expect(!(try roundTrip(merged)).palveniConnectWriter.knowsBinding)
    }

    @Test func editingTheBindingMakesTheRowAuthoritative() throws {
        var row = try savedByOlderBuild(source(binding: nil))
        row.palveniConnect = Self.binding
        #expect(row.palveniConnectWriter.knowsBinding)

        var removed = try savedByOlderBuild(source())
        removed.palveniConnect = nil
        #expect(removed.palveniConnectWriter.knowsBinding)
        #expect(try roundTrip(removed).palveniConnectWriter.knowsBinding)
    }

    @Test func aParkedOlderRecordKeepsItsProvenanceOnDisk() throws {
        let older = try savedByOlderBuild(source())
        var settings = MusicSourceDeviceSettings()
        settings.park(older)
        let data = try JSONEncoder().encode(settings)
        let reloaded = try JSONDecoder().decode(MusicSourceDeviceSettings.self, from: data)
        let parked = try #require(reloaded.entries["nd"]?.parkedRemote)
        #expect(!parked.palveniConnectWriter.knowsBinding)
        #expect(parked.mergingPalveniConnect(fromLocal: source()).palveniConnect == Self.binding)
    }
}
