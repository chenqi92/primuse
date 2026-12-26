import Foundation
import Testing
@testable import PrimuseKit

@Suite("Source card presentation")
struct SourceCardPresentationPolicyTests {
    private func source(
        _ id: String,
        _ type: MusicSourceType,
        host: String? = nil,
        username: String? = nil
    ) -> MusicSource {
        MusicSource(id: id, name: id, type: type, host: host, username: username)
    }

    @Test("Sources of one type sit together, in first-seen order, keeping their own order")
    func sameTypeTogether() {
        let ordered = SourceCardPresentationPolicy.keepingSameTypeTogether([
            source("a", .synology), source("b", .qnap), source("c", .synology),
            source("d", .ugreen), source("e", .qnap),
        ])
        #expect(ordered.map(\.id) == ["a", "c", "b", "e", "d"])
    }

    @Test("Order is unchanged when every type appears once")
    func distinctTypesUnchanged() {
        let ordered = SourceCardPresentationPolicy.keepingSameTypeTogether([
            source("a", .smb), source("b", .webdav), source("c", .nfs),
        ])
        #expect(ordered.map(\.id) == ["a", "b", "c"])
    }

    @Test("Account is shown only where type and address both repeat")
    func accountDisambiguation() {
        let ids = SourceCardPresentationPolicy.sourceIDsShowingAccount([
            source("home-admin", .synology, host: "192.168.1.10", username: "admin"),
            source("home-kid", .synology, host: "192.168.1.10", username: "kid"),
            source("office", .synology, host: "10.0.0.5", username: "admin"),
            source("smb", .smb, host: "192.168.1.10"),
            source("pan-1", .baiduPan),
            source("pan-2", .baiduPan),
        ])
        #expect(ids == ["home-admin", "home-kid", "pan-1", "pan-2"])
    }

    @Test("Displayed route prefers the active one, then the last that worked, then the chosen one")
    func displayedRoute() {
        let local = SourceConnectionCandidate(
            kind: .localAddress,
            endpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 5001, useSsl: true)
        )
        let remote = SourceConnectionCandidate(kind: .vendorRemote, vendorIdentifier: "home-nas")
        let candidates = [local, remote]

        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: .vendorRemote, lastSuccessful: .localAddress, selected: nil
        )?.kind == .vendorRemote)
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: nil, lastSuccessful: .vendorRemote, selected: .localAddress
        )?.kind == .vendorRemote)
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: nil, lastSuccessful: nil, selected: .vendorRemote
        )?.kind == .vendorRemote)
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: .publicAddress, lastSuccessful: nil, selected: nil
        )?.kind == .localAddress)
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: [], active: .localAddress, lastSuccessful: nil, selected: nil
        ) == nil)
    }

    @Test("Unconfirmed LAN route is suppressed on cellular or after LAN failure on non-NAS Wi-Fi")
    func displayedRouteSuppressesUnconfirmedLocalRoute() {
        let local = SourceConnectionCandidate(
            kind: .localAddress,
            endpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 5001, useSsl: true)
        )
        let remote = SourceConnectionCandidate(
            kind: .publicAddress,
            endpoint: SourceConnectionEndpoint(host: "nas.example.com", port: 5001, useSsl: true)
        )
        let candidates = [local, remote]

        // Cold launch or stale home-LAN memory on cellular shows the public route.
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: nil, lastSuccessful: .localAddress, selected: nil,
            prefersLocalNetwork: false, isLocalRouteUnavailable: false
        )?.kind == .publicAddress)

        // Joining a non-NAS Wi-Fi where LAN already failed also shows the public route.
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: nil, lastSuccessful: .localAddress, selected: nil,
            prefersLocalNetwork: true, isLocalRouteUnavailable: true
        )?.kind == .publicAddress)

        // A genuinely verified active LAN session (e.g. home Wi-Fi or split-tunnel VPN) still displays LAN.
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: .localAddress, lastSuccessful: .localAddress, selected: nil,
            prefersLocalNetwork: false, isLocalRouteUnavailable: true
        )?.kind == .localAddress)

        // Manual user selection of LAN is respected even before connection succeeds.
        #expect(SourceCardPresentationPolicy.displayedRoute(
            candidates: candidates, active: nil, lastSuccessful: nil, selected: .localAddress,
            prefersLocalNetwork: false, isLocalRouteUnavailable: true
        )?.kind == .localAddress)
    }

    @Test("Compact address follows the displayed route and strips default ports")
    func compactAddressFormatting() {
        let nav = MusicSource(id: "nav", name: "Navidrome", type: .navidrome, host: "https://music.example.com", port: 443, useSsl: true)
        let lan = SourceConnectionCandidate(
            kind: .localAddress,
            endpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 4533, useSsl: false)
        )
        let wan = SourceConnectionCandidate(
            kind: .publicAddress,
            endpoint: SourceConnectionEndpoint(host: "music.example.com", port: 443, useSsl: true, pathPrefix: "/navidrome")
        )
        let qc = SourceConnectionCandidate(kind: .vendorRemote, vendorIdentifier: "my-nas")

        #expect(SourceCardPresentationPolicy.compactAddress(for: nav, displayedRoute: lan) == "192.168.1.10:4533")
        #expect(SourceCardPresentationPolicy.compactAddress(for: nav, displayedRoute: wan) == "music.example.com/navidrome")
        #expect(SourceCardPresentationPolicy.compactAddress(for: nav, displayedRoute: qc) == "my-nas")
        #expect(SourceCardPresentationPolicy.compactAddress(for: nav, displayedRoute: nil) == "music.example.com")
        #expect(SourceCardPresentationPolicy.compactAddress(for: source("local", .local, host: "/Music"), displayedRoute: nil) == nil)
    }

    @Test("Active progress and multi-line notices pin the card footer to full-width stacked layout")
    func footerStackedLayoutPolicy() {
        #expect(!SourceCardPresentationPolicy.footerUsesStackedLayout())
        #expect(SourceCardPresentationPolicy.footerUsesStackedLayout(isAccessibilitySize: true))
        #expect(SourceCardPresentationPolicy.footerUsesStackedLayout(isScanning: true))
        #expect(SourceCardPresentationPolicy.footerUsesStackedLayout(isAppleMusicSyncing: true))
        #expect(SourceCardPresentationPolicy.footerUsesStackedLayout(isSourceCaching: true))
        #expect(SourceCardPresentationPolicy.footerUsesStackedLayout(isLocalImporting: true))
        #expect(SourceCardPresentationPolicy.footerUsesStackedLayout(hasFailureMessage: true))
        #expect(SourceCardPresentationPolicy.footerUsesStackedLayout(hasReconciliationMessage: true))
    }
}
