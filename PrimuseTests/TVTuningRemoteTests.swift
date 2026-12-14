#if os(iOS)
import Network
import SwiftUI
import XCTest
import PrimuseKit
@testable import Primuse

@MainActor
private final class TuningReceiver {
    var port: NWEndpoint.Port?
    var channel: TVTuningChannel?
    var received: [TVSoundProfile] = []
}

@MainActor
final class TVTuningRemoteTests: XCTestCase {
    func testPhoneSendsLatestCurveOnlyAndClearsStateOnDisconnect() async throws {
        let fixture = TuningReceiver()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let link = try XCTUnwrap(TVTuningLink(host: "192.168.1.2", port: 45678))
        let phone = TVTuningRemote()
        defer {
            phone.stop()
            fixture.channel?.stop()
            fixture.channel = nil
            listener.cancel()
        }
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                let port = listener?.port
                Task { @MainActor in fixture.port = port }
            case .failed(let error): XCTFail("Listener failed: \(error)")
            default: break
            }
        }
        listener.newConnectionHandler = { inbound in
            Task { @MainActor in
                let peer = TVTuningChannel(link: link, incoming: inbound)
                fixture.channel = peer
                peer.start { [weak peer] message in
                    switch message {
                    case .join:
                        var profile = TVSoundProfile()
                        profile.select(.jazz)
                        peer?.send(.ready(profile, rate: 44_100))
                    case .edit(let draft):
                        fixture.received.append(draft)
                    default: XCTFail("Unexpected message")
                    }
                } ended: {}
            }
        }
        listener.start(queue: .global(qos: .userInitiated))
        try await waitUntil("listener ready") { fixture.port != nil }
        let connection = NWConnection(host: .ipv4(.loopback), port: try XCTUnwrap(fixture.port), using: .tcp)
        phone.connect(TVTuningChannel(link: link, incoming: connection))
        try await waitUntil("initial profile") { phone.profile != nil }
        XCTAssertEqual(phone.rate, 44_100)
        phone.edit { $0.startOverlay(); $0.filters[0].gain = -1 }
        try await waitUntil("first edit") { fixture.received.count == 1 }
        for i in 1...40 {
            phone.edit { $0.filters[0].gain = -Double(i) / 10 }
        }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(fixture.received.count, 1)
        fixture.channel?.send(.applied)
        try await waitUntil("coalesced edit") { fixture.received.count == 2 }
        XCTAssertEqual(fixture.received.last?.filters.first?.gain, -4)
        XCTAssertEqual(fixture.received.last?.graphic, .jazz)
        fixture.channel?.send(.applied)
        try await waitUntil("last acknowledgement") { !phone.sending }
        fixture.channel?.stop()
        try await waitUntil("disconnect") { phone.failed }
        XCTAssertNil(phone.profile)
    }

    private func waitUntil(_ stage: String, line: UInt = #line, _ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch {
                XCTFail("Interrupted waiting for \(stage)", line: line)
                throw error
            }
        }
        XCTFail("Timed out waiting for \(stage)", line: line)
        throw URLError(.timedOut)
    }

    func testPhoneEditorAtCompactWidth() async throws {
        var profile = TVSoundProfile()
        profile.select(.jazz)
        profile.startOverlay()
        profile.filters[0] = PEQFilter(kind: .peak, frequency: 80, gain: -2.5, q: 1.4)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let content = TVTuningPhoneEditor(profile: profile, rate: 48_000, edit: { _ in }, importFile: {})
        let host = UIHostingController(rootView: NavigationStack { content.navigationTitle("Apple TV").navigationBarTitleDisplayMode(.inline) }
            .frame(width: 375, height: 760).preferredColorScheme(.dark))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(450))
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Tuning-Phone"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
