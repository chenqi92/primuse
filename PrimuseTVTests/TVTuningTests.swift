#if os(tvOS)
import AVFoundation
import Network
import XCTest
import PrimuseKit
@testable import PrimuseTV

@MainActor
final class TVTuningTests: XCTestCase {
    func testOldProfilesAndPreviewDoNotReplaceTheSavedSoundUntilApplied() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var old = TVSoundProfile()
        old.select(.jazz)
        defaults.set(try JSONEncoder().encode(["": old]), forKey: "primuse.tv.dsp.profiles.v1")
        let settings = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        settings.setOutput(id: "hdmi", name: "TV")
        XCTAssertEqual(settings.profile, old)
        let editor = TVTuningSession(sound: settings)
        editor.edit { $0.startOverlay(); $0.filters[0].gain = -1.3 }
        XCTAssertEqual(editor.draft.graphic, old.graphic)
        XCTAssertEqual(settings.profile, old)
        editor.listen(toA: true)
        XCTAssertEqual(editor.current, old)
        editor.listen(toA: false)
        XCTAssertEqual(editor.current.filters[0].gain, -1.3)
        editor.finish(apply: false)
        XCTAssertEqual(settings.profile, old)
        let next = TVTuningSession(sound: settings)
        next.load(editor.draft)
        next.finish(apply: true)
        let restored = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        XCTAssertEqual(restored.profile, editor.draft)
    }

    func testSnapshotScopeAndRouteChangeDuringAudition() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        settings.setOutput(id: "hdmi", name: "TV")
        let first = try XCTUnwrap(TVSpeakerModel.personal("Living room"))
        settings.selectSpeaker(first)
        let session = TVTuningSession(sound: settings)
        session.edit { $0[.clarity] = 1.1 }
        XCTAssertTrue(settings.requiresProcessing)
        XCTAssertTrue(settings.saveTuning(name: "Night", profile: session.draft))
        XCTAssertFalse(settings.saveTuning(name: " night ", profile: session.draft))
        XCTAssertTrue(settings.saveTuning(name: "Day", profile: session.reference))
        settings.selectSpeaker(TVSpeakerModel.personal("Desk"))
        XCTAssertTrue(settings.savedTunings.isEmpty)
        XCTAssertFalse(settings.requiresProcessing)
        session.finish(apply: true)
        XCTAssertFalse(settings.profile.enabled)
        settings.selectSpeaker(first)
        settings.setOutput(id: "airplay", name: "AirPlay")
        XCTAssertTrue(settings.savedTunings.isEmpty)
        let restored = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        restored.setOutput(id: "hdmi", name: "TV")
        XCTAssertEqual(restored.savedTunings.map(\.name), ["Day", "Night"])
        restored.removeTuning(try XCTUnwrap(restored.savedTunings.first?.id))
        XCTAssertEqual(restored.savedTunings.map(\.profile), [session.draft])
    }

    func testCascadedFiltersUseCombinedHeadroomAndBypassIndividualSections() throws {
        var value = TVSoundProfile()
        value.select(.bass)
        let original = value.renderConfiguration(sampleRate: 48_000)
        value.startOverlay()
        XCTAssertEqual(value.renderConfiguration(sampleRate: 48_000), original)
        value.filters[0].frequency = 18_000
        XCTAssertEqual(value.coefficients(sampleRate: 32_000), value.renderConfiguration(sampleRate: 32_000)?.filters)
        value.filters[0].gain = 1
        XCTAssertNil(value.coefficients(sampleRate: 32_000))
        XCTAssertNil(value.renderConfiguration(sampleRate: 32_000))
        value.filters[0] = PEQFilter(kind: .peak, frequency: 62, gain: 4.5, q: 1)
        let rate = 48_000.0
        let config = try XCTUnwrap(value.renderConfiguration(sampleRate: rate))
        let boost = config.filters.reduce(0.0) { $0 + $1.gainDB(frequency: 62, sampleRate: rate) }
        XCTAssertGreaterThan(boost, 9)
        XCTAssertLessThanOrEqual(boost + config.preampDB, -0.99)
        value.filters[0].enabled = false
        XCTAssertEqual(try XCTUnwrap(value.coefficients(sampleRate: rate)).count, config.filters.count - 1)
        XCTAssertEqual(value.renderConfiguration(sampleRate: rate), original)
        let dry = TVSoundProfile()
        let matched = try XCTUnwrap(dry.audition(sampleRate: rate, against: value))
        XCTAssertLessThan(matched.preampDB, 0)
        XCTAssertEqual(try XCTUnwrap(value.audition(sampleRate: rate, against: dry)).preampDB,
                       try XCTUnwrap(value.renderConfiguration(sampleRate: rate)).preampDB, accuracy: 0.0001)
    }

    func testFullFilterBankRendersAtEightChannelsAndDynamicReductionTargetsHighFrequencies() throws {
        var value = TVSoundProfile()
        value.select(.custom(bands: .init(repeating: 0.1, count: 10)))
        value.startOverlay()
        value.filters = (0..<16).map { .init(kind: .peak, frequency: Double(60 + 200 * $0), gain: 0.2, q: 1) }
        for tone in TVTone.allCases { value[tone] = 0.3 }
        let config = try XCTUnwrap(value.renderConfiguration(sampleRate: 48_000))
        XCTAssertEqual(config.filters.count, 33)
        let mailbox = EQRenderMailbox()
        mailbox.publish(config)
        let render = EQRealtimeProcessor(mailbox: mailbox, sampleRate: 48_000, channels: 8)
        render.beginBlock()
        for i in 0..<8 { XCTAssertTrue(render.process(0.4, channel: i).isFinite) }
        render.endFrame()

        func peak(at frequency: Double) throws -> Float {
            let control = TVDSPControl()
            var profile = TVSoundProfile()
            profile.enabled = true
            profile.adaptiveSibilance = true
            profile[.sibilance] = 6
            control.publish(profile)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
            let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9600))
            block.frameLength = 9600
            let channels = try XCTUnwrap(block.floatChannelData)
            for i in 0..<9600 {
                channels[0][i] = Float(0.4 * sin(Double(i) * frequency * .pi / 24_000))
                channels[1][i] = -channels[0][i] / 2
            }
            let dsp = try XCTUnwrap(TVDSPProcessor(format: format.streamDescription.pointee, control: control))
            XCTAssertTrue(dsp.process(block.mutableAudioBufferList, frames: 9600))
            XCTAssertEqual(channels[0][8201], -2 * channels[1][8201], accuracy: 0.0001)
            return (8000..<9600).map { abs(channels[0][$0]) }.max() ?? 0
        }
        XCTAssertLessThan(try peak(at: 6500), 0.23)
        XCTAssertEqual(try peak(at: 500), 0.4, accuracy: 0.001)
    }

    func testImportAndEncryptedEditsRejectPartialAndReplayedData() throws {
        let raw = """
        Filter Settings file
        Room EQ V5
        Equaliser: Generic
        Target level: 75.0 dB
        Filter 1: ON PK Fc 91.6 Hz Gain -1.5 dB Q 2.60
        Filter 2: ON None
        """
        let eq = try TVTuningImport.parse(raw, sampleRate: 48_000)
        XCTAssertEqual(eq.filters.map(\.frequency), [91.6])
        let noTarget = raw.replacingOccurrences(of: "Target level: 75.0 dB\n", with: "")
        XCTAssertEqual(try TVTuningImport.parse(noTarget, sampleRate: 48_000), eq)
        let apo = "Preamp: -6 dB\nFilter: OFF LSC Fc 80 Hz Gain +2.2 dB Q 0.8"
        let disabled = try TVTuningImport.parse(apo, sampleRate: 48_000)
        XCTAssertEqual(disabled.preamp, -6)
        XCTAssertFalse(disabled.filters[0].enabled)
        XCTAssertThrowsError(try TVTuningImport.parse(raw + "\nChannel: L", sampleRate: 48_000))
        XCTAssertThrowsError(try TVTuningImport.parse(raw.replacingOccurrences(of: "91.6", with: "18000"), sampleRate: 32_000))
        let link = try XCTUnwrap(TVTuningLink(host: "192.168.12.34", port: 32_145))
        let peer = try XCTUnwrap(TVTuningLink(url: XCTUnwrap(URL(string: link.qrContent))))
        XCTAssertNil(TVTuningLink(host: "203.0.113.7", port: 32_145))
        XCTAssertNil(TVTuningLink(host: "127.0.0.1", port: 32_145))
        var profile = TVSoundProfile()
        profile.replacePEQ(eq)
        var packet = try XCTUnwrap(peer.encode(.edit(profile), sequence: 1))
        XCTAssertEqual(link.decode(packet, sequence: 1), .edit(profile))
        XCTAssertNil(link.decode(packet, sequence: 2))
        packet[0] ^= 1
        XCTAssertNil(link.decode(packet, sequence: 1))
    }

    func testPairedPhonePreviewsOnTVWithoutSavingAndCannotEditAfterStop() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = TVSoundSettings(defaults: defaults, control: TVDSPControl())
        let session = TVTuningSession(sound: settings)
        let server = TVTuningServer()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        server.start(session: session, host: "192.168.1.23", parameters: parameters)
        defer { server.stop(); session.finish(apply: false) }
        for _ in 0..<120 where server.link == nil && !server.failed {
            try await Task.sleep(for: .milliseconds(25))
        }
        let link = try XCTUnwrap(server.link)
        let scanned = try XCTUnwrap(TVTuningLink(url: XCTUnwrap(URL(string: link.qrContent))))
        let connection = NWConnection(host: .ipv4(.loopback), port: try XCTUnwrap(.init(rawValue: scanned.port)), using: .tcp)
        let phone = TVTuningChannel(link: scanned, incoming: connection)
        defer { phone.stop() }
        var acknowledged = false
        var closed = false
        phone.start { [weak phone] message in
            switch message {
            case .ready(var profile, let rate):
                XCTAssertEqual(rate, 48_000)
                profile.enabled = true
                profile[.body] = 1.2
                phone?.send(.edit(profile))
            case .applied: acknowledged = true
            default: XCTFail("Unexpected response")
            }
        } ended: { closed = true }
        phone.send(.join)
        for _ in 0..<120 where !acknowledged && !closed {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(acknowledged)
        XCTAssertNil(server.link)
        XCTAssertTrue(server.connected)
        XCTAssertEqual(session.draft[.body], 1.2)
        XCTAssertFalse(settings.profile.enabled)
        server.stop()
        for _ in 0..<120 where !closed { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(closed)
        XCTAssertFalse(server.connected)
        session.finish(apply: false)
        XCTAssertFalse(settings.requiresProcessing)
    }
}
#endif
