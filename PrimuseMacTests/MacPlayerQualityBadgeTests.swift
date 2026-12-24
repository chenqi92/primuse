import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// Mac 播放页歌名上方的音质标签:没选样式时什么都不多出来;选了以后按歌的档位标,有损的、转码的、还在下载的不标。
/// 以及 Mac 设置里「音质标签」「歌词行距」「波浪起伏」找得到。
@MainActor
final class MacPlayerQualityBadgeTests: XCTestCase {
    private func song(_ format: AudioFormat, sampleRate: Int = 44_100, bitDepth: Int = 16) -> Song {
        Song(
            id: "mac-badge-\(format.rawValue)-\(sampleRate)", title: "Paper Lantern", albumTitle: "Quiet Harbor",
            artistName: "Mira Vale", duration: 214, fileFormat: format,
            filePath: "/Music/Quiet Harbor/01.\(format.rawValue)", sourceID: "attic-nas",
            sampleRate: sampleRate, bitDepth: bitDepth
        )
    }

    private func badges(
        _ song: Song, _ content: AudioQualityBadgeContent?, plan: SourceTranscodePlan = .original, isDownloading: Bool = false
    ) -> [NowPlayingAudioTagBadgePolicy.TierBadge] {
        MacNowPlayingQualityBadges.badges(
            for: song, transcodePlan: plan, isDownloading: isDownloading, content: content
        )
    }

    func testNothingIsMarkedUntilAStyleIsChosen() {
        XCTAssertTrue(badges(song(.flac, sampleRate: 96_000, bitDepth: 24), nil).isEmpty)
        // 没存过时读出来是空字符串,认不成任何一种样式。
        XCTAssertNil(AudioQualityBadgeContent(rawValue: ""))
        XCTAssertEqual(
            MacPlayerQualityBadgeSettingsRow.options.map { $0.value },
            [""] + AudioQualityBadgeContent.allCases.map(\.rawValue)
        )
        for option in MacPlayerQualityBadgeSettingsRow.options {
            XCTAssertNotEqual(Bundle.main.localizedString(forKey: option.label, value: nil, table: nil), option.label)
        }
    }

    func testBadgeFollowsTheSongAndTheChosenStyle() throws {
        let cases: [(Song, AudioQuality)] = [
            (song(.flac), .lossless),
            (song(.flac, sampleRate: 96_000, bitDepth: 24), .hiRes),
            (song(.dsf, sampleRate: 2_822_400, bitDepth: 1), .dsd),
        ]
        for (song, quality) in cases {
            for content in AudioQualityBadgeContent.allCases {
                let shown = badges(song, content)
                XCTAssertEqual(shown, [NowPlayingAudioTagBadgePolicy.tierBadge(for: quality, content: content)])
                XCTAssertEqual(shown.first?.spokenName, quality.displayName)
            }
            let symbol = try XCTUnwrap(badges(song, .symbolOnly).first?.symbol)
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), symbol)
            XCTAssertTrue(badges(song, .symbolAndWords, isDownloading: true).isEmpty)
        }
        XCTAssertTrue(badges(song(.mp3), .symbolAndWords).isEmpty)
    }

    /// 真的画在播放页上的那一小块:没选样式时不占地方,三种样式宽窄不同,只画图标的最窄。
    func testPlayerDrawsTheBadgeOnlyWhenAStyleIsChosen() throws {
        let name = "MacPlayerQualityBadgeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        player.currentSong = song(.flac, sampleRate: 96_000, bitDepth: 24)
        func width(_ stored: String?) -> CGFloat {
            defaults.set(stored, forKey: AudioQualityBadgeContent.macStorageKey)
            let host = NSHostingView(rootView: HStack(spacing: 8) {
                MacNowPlayingQualityBadges(player: player, tint: .primary)
            }.defaultAppStorage(defaults))
            return host.fittingSize.width
        }
        XCTAssertEqual(width(nil), 0, accuracy: 0.5)
        XCTAssertEqual(width(""), 0, accuracy: 0.5)
        let words = width(AudioQualityBadgeContent.words.rawValue)
        let both = width(AudioQualityBadgeContent.symbolAndWords.rawValue)
        let icon = width(AudioQualityBadgeContent.symbolOnly.rawValue)
        XCTAssertGreaterThan(icon, 8)
        XCTAssertLessThan(icon, words)
        XCTAssertGreaterThan(both, words + 6)
    }

    func testNewMacSettingsAreSearchableAndTravel() throws {
        let expectations: [(id: String, page: SettingsPage, queries: [String])] = [
            ("appearance.macQualityBadge", .appearance, ["音质标签", "无损", "Dolby Atmos"]),
            ("lyrics.lineSpacing", .lyrics, ["行距", "line spacing"]),
            ("lyrics.waveFeel", .lyrics, ["波浪", "smooth"]),
        ]
        for item in expectations {
            let definition = try XCTUnwrap(SettingsCatalog.byID[item.id], item.id)
            XCTAssertEqual(definition.page, item.page, item.id)
            for query in item.queries {
                XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == item.id }, "\(item.id) \(query)")
            }
        }
        let key = AudioQualityBadgeContent.macStorageKey
        XCTAssertFalse(key.contains("."))
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(key))
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key))
        XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key))
    }
}
