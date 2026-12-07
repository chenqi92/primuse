import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectPrewarmLedgerTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func binding(_ service: String, node: String = "n1", server: String = "https://connect.example.com")
        -> PalveniConnectBinding {
        PalveniConnectBinding(
            controlURL: server, nodeID: node, nodeName: "Home", serviceID: service,
            serviceName: service, scheme: "http"
        )
    }

    @Test func onlyNetworksWhereTheTunnelWasNeededArePrewarmed() {
        var ledger = PalveniConnectPrewarmLedger()
        #expect(ledger.isEmpty)
        ledger.recordUse(of: binding("navidrome"), network: "cellular", now: start)
        #expect(ledger.bindings(toPrewarmOn: "cellular", now: start).map(\.serviceID) == ["navidrome"])
        // Home Wi-Fi never needed the tunnel: nothing to warm there.
        #expect(ledger.bindings(toPrewarmOn: "home-wifi", now: start).isEmpty)
    }

    @Test func mostRecentFirstAtMostThreeAndNoDuplicates() {
        var ledger = PalveniConnectPrewarmLedger()
        for (offset, service) in ["a", "b", "c", "d"].enumerated() {
            ledger.recordUse(of: binding(service), network: "office", now: start.addingTimeInterval(Double(offset)))
        }
        // Using "b" again moves it to the front instead of adding a second entry.
        ledger.recordUse(of: binding("b"), network: "office", now: start.addingTimeInterval(10))
        let warmed = ledger.bindings(toPrewarmOn: "office", now: start.addingTimeInterval(11)).map(\.serviceID)
        #expect(warmed == ["b", "d", "c"])
    }

    @Test func oldUsesAndOldNetworksAreDropped() {
        var ledger = PalveniConnectPrewarmLedger()
        ledger.recordUse(of: binding("navidrome"), network: "cellular", now: start)
        let weekLater = start.addingTimeInterval(PalveniConnectPrewarmLedger.freshness)
        #expect(ledger.bindings(toPrewarmOn: "cellular", now: weekLater).isEmpty)

        for index in 0...PalveniConnectPrewarmLedger.maximumNetworks {
            ledger.recordUse(of: binding("s"), network: "net-\(index)", now: start.addingTimeInterval(Double(index)))
        }
        let now = start.addingTimeInterval(100)
        // The least recently used network is gone; the newest are kept.
        #expect(ledger.bindings(toPrewarmOn: "net-0", now: now).isEmpty)
        #expect(!ledger.bindings(toPrewarmOn: "net-\(PalveniConnectPrewarmLedger.maximumNetworks)", now: now).isEmpty)
    }

    @Test func forgettingClearsEverythingAndTheLedgerSurvivesEncoding() throws {
        var ledger = PalveniConnectPrewarmLedger()
        ledger.recordUse(of: binding("navidrome"), network: "cellular", now: start)
        let decoded = try JSONDecoder().decode(
            PalveniConnectPrewarmLedger.self, from: JSONEncoder().encode(ledger)
        )
        #expect(decoded == ledger)
        ledger.forgetAll()
        #expect(ledger.isEmpty)
    }
}
