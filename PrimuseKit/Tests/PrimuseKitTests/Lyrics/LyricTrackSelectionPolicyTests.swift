import Foundation
import Testing
@testable import PrimuseKit

@Suite("ELRC 行内和声")
struct ELRCBackingVocalTests {
    private let duet = """
    [00:01.000]<00:01.000>星<00:01.500>河<00:02.000>(<00:02.200>风<00:02.500>起<00:02.900>) <00:03.000>泛<00:03.500>舟<00:04.000>（<00:04.100>云<00:04.500>开<00:04.900>）<00:05.000>
    """

    private func display(_ lines: [LyricLine]) -> [LyricLine] {
        LyricTrackSelectionPolicy.presenting(
            lines, selection: .automatic, showsBundledTranslations: true
        ).lines
    }

    @Test("主唱中间和末尾的和声各有逐字时间，主唱在两段之间恢复")
    func interleavedParts() throws {
        let source = LyricsContentParser.parseText(duet)
        let lines = display(source)
        #expect(lines.count == 1)
        let lead = try #require(lines.first)
        #expect(lead.id == source.first?.id)
        #expect(lead.text == "星河 泛舟")
        #expect(lead.syllables?.map(\.text).joined() == lead.text)
        #expect(lead.syllables?.map(\.start) == [1, 1.5, 3, 3.5])
        #expect(lead.syllables?.map(\.end) == [1.5, 2, 3.5, 4])
        let parts = try #require(lead.background)
        #expect(parts.map(\.text) == ["风起", "云开"])
        #expect(parts.map(\.timestamp) == [2.2, 4.1])
        #expect(parts.map(\.endTime) == [2.9, 4.9])
        #expect(parts.allSatisfy { $0.isBackingVocal && $0.voice == .secondary && $0.background == nil })
        #expect(parts.map { $0.syllables?.map(\.start) } == [[2.2, 2.5], [4.1, 4.5]])
        #expect(!PlayerLyricsDocument(lines).isDuet)
        let sounding = [2.2, 2.9, 3.5, 4.5, 4.9].map { instant in
            parts.filter { LyricVoiceTimelinePolicy.isActive($0, at: instant) }.map(\.text)
        }
        #expect(sounding == [["风起"], [], [], ["云开"], []])
        #expect(display(source) == lines)
        #expect(display(lines) == lines)
    }

    @Test("缓存的四组和声、紧贴歌词的括号和整曲偏移")
    func cachedAndOffset() throws {
        let input = """
        [offset:250]
        [00:01.000]<00:01.000>海<00:01.500>(星<00:01.750>光)<00:02.000>浪<00:02.500>（晨<00:02.750>露）<00:03.000>(<00:03.100>啊<00:03.400>)<00:03.500>（<00:03.600>轻<00:03.800>响<00:04.000>）
        """
        let source = LyricsContentParser.parse(input)
        let cached = try JSONDecoder().decode([LyricLine].self, from: JSONEncoder().encode(source))
        let line = try #require(display(cached).first)
        let parts = try #require(line.background)
        #expect(line.text == "海浪")
        #expect(parts.map(\.text) == ["星光", "晨露", "啊", "轻响"])
        #expect(Set(parts.map(\.id)).count == 4)
        #expect(line.timestamp == 0.75)
        #expect(parts.map(\.timestamp) == [1.25, 2.25, 2.85, 3.35])
        #expect(parts.last?.endTime == 3.75)
    }

    @Test("紧靠主唱的开括号和连续两组共用时间点的括号不占用音节")
    func adjacentMarkers() throws {
        let input = "[00:01.00]<00:01.00>灯(<00:01.50>微<00:02.00>亮<00:02.50>)(<00:03.00>浮<00:03.50>动)<00:04.00>塔"
        let lead = try #require(display(LyricsContentParser.parse(input)).first)
        #expect(lead.text == "灯塔")
        #expect(lead.syllables?.map(\.end) == [1.5, 4.4])
        #expect(lead.background?.map(\.text) == ["微亮", "浮动"])
        #expect(lead.background?.map(\.timestamp) == [1.5, 3])
    }

    @Test("保留各声部英文单词之间的空格")
    func keepsSpaces() throws {
        let input = "[00:01.00]<00:01.00>Sky <00:01.50>(echo <00:02.00>here) <00:02.50>grey<00:03.00> (still <00:03.50>alive)"
        let lead = try #require(display(LyricsContentParser.parse(input)).first)
        #expect(lead.text == "Sky grey")
        #expect(lead.background?.map(\.text) == ["echo here", "still alive"])
        #expect(lead.background?.first?.syllables?.map(\.text) == ["echo ", "here"])
    }

    @Test("不改写已标注声部、文字稿或结构化字幕")
    func respectsStructuredDocuments() throws {
        let parsed = LyricsContentParser.parse(duet)
        var line = try #require(parsed.first)
        for source in [LyricsDocumentSource.transcript, .file("test.ttml"), .file("test.vtt")] {
            line.documentSource = source
            #expect(display([line]) == [line])
        }
        line.documentSource = nil
        line.background = [LyricLine(timestamp: 1.5, text: "潮音", isBackingVocal: true)]
        #expect(display([line]) == [line])
    }

    @Test("原文编辑和 LRC 回写保留括号和打轴，转换到 TTML 保留每一声部的字尾")
    func editingAndConversion() throws {
        let source = LyricsContentParser.parse(duet)
        let shown = try #require(display(source).first)
        let editor = LyricsEditorDocument(lyricLines: source)
        #expect(editor.permitsSourceTextEditing)
        #expect(editor.serialized() == duet)
        let lrc = try LyricsFileConverter.convert(duet, to: .lrc)
        #expect(lrc.output == duet)
        let ttml = try LyricsFileConverter.convert(duet, to: .ttml)
        let restored = try #require(LyricsContentParser.parse(ttml.output).first)
        #expect(restored.text == shown.text)
        #expect(restored.syllables?.map(\.end) == [1.5, 2, 3.5, 4])
        #expect(restored.background?.map(\.text) == ["风起", "云开"])
        #expect(restored.background?.map { $0.syllables?.map(\.start) } == [[2.2, 2.5], [4.1, 4.5]])
        #expect(restored.background?.map(\.endTime) == [2.9, 4.9])
    }

    @Test("普通括注、版本、署名、行首角色和损坏的括号保留原文", arguments: [
        "[00:01.00]萤火（轻响）",
        "[00:01.00]<00:01.00>海<00:02.00>浪<00:03.00>(回响)",
        "[00:01.00]<00:01.00>海<00:02.00>(Live <00:03.00>Version)",
        "[00:01.00]<00:01.00>海<00:02.00>（现<00:03.00>场）",
        "[00:01.00]<00:01.00>海<00:02.00>（主<00:03.00>题<00:04.00>曲）",
        "[00:01.00]<00:01.00>海<00:02.00>（合<00:03.00>唱）",
        "[00:01.00]<00:01.00>作词：<00:02.00>星<00:03.00>(流<00:04.00>萤)",
        "[00:01.00]<00:01.00>(女<00:02.00>声)<00:03.00>晚风",
        "[00:01.00]<00:01.00>海<00:02.00>（轻<00:03.00>响)",
        "[00:01.00]<00:01.00>海<00:02.00>(轻<00:03.00>(响)<00:04.00>)",
        "[00:01.00]<00:01.00>海<00:02.00>(轻<00:03.00>响)<00:04.00>(",
        "[00:01.00]<00:01.00>海<00:02.00>(轻<00:01.50>响)"
    ])
    func keepsLiteralText(_ input: String) throws {
        let lines = LyricsContentParser.parse(input)
        #expect(!lines.isEmpty)
        #expect(display(lines) == lines)
    }
}

@Suite("Lyric group voice & multi-track selection")
struct LyricTrackSelectionPolicyTests {
    // MARK: - Chorus / Group Voice (`type="group"` / `v1000`)

    @Test("TTML parses <ttm:agent type=\"group\"> and v1000 into .group voice and centers layout")
    func parsesGroupAgentAndCentersInDuetAndSolo() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xml:lang="en">
          <head>
            <metadata>
              <ttm:agent type="person" xml:id="v1"/>
              <ttm:agent type="person" xml:id="v2"/>
              <ttm:agent type="group" xml:id="v1000"/>
              <ttm:agent type="group" xml:id="chorus"/>
            </metadata>
          </head>
          <body>
            <div>
              <p begin="00:00:01.000" end="00:00:03.000" ttm:agent="v1">Lead singer</p>
              <p begin="00:00:03.000" end="00:00:05.000" ttm:agent="v2">Partner singer</p>
              <p begin="00:00:05.000" end="00:00:08.000" ttm:agent="v1000">Everyone together</p>
              <p begin="00:00:08.000" end="00:00:10.000" ttm:agent="chorus">Named group chorus</p>
              <p begin="00:00:10.000" end="00:00:12.000" ttm:agent="v1 v2">Multi-agent unison</p>
            </div>
          </body>
        </tt>
        """

        let lines = LyricsContentParser.parseText(ttml)
        #expect(lines.map(\.voice) == [.primary, .secondary, .group, .group, .group])
        #expect(KaraokeDuetGatePolicy.hasDuetParts(lines))

        // In duet mode: primary leading, secondary trailing, group centered.
        #expect(LyricDuetLayoutPolicy.side(for: .primary, preferred: .leading, isDuet: true) == .leading)
        #expect(LyricDuetLayoutPolicy.side(for: .secondary, preferred: .leading, isDuet: true) == .trailing)
        #expect(LyricDuetLayoutPolicy.side(for: .group, preferred: .leading, isDuet: true) == .center)
        #expect(LyricDuetLayoutPolicy.side(for: .group, preferred: .trailing, isDuet: true) == .center)
        // Even in non-duet songs (solo + chorus), group lines stay centered.
        #expect(LyricDuetLayoutPolicy.side(for: .group, preferred: .leading, isDuet: false) == .center)

        // Karaoke duet parts both sing group chorus lines.
        #expect(KaraokePart.primary.includes(.group))
        #expect(KaraokePart.secondary.includes(.group))
        #expect(KaraokePart.all.includes(.group))
    }

    @Test("TTML recognizes v1000 as .group even without <ttm:agent> metadata and round-trips v1000")
    func recognizesImplicitV1000AndRoundTripsTTML() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body>
            <div>
              <p begin="00:00:01.000" end="00:00:03.000" ttm:agent="v1000">Opening chorus</p>
              <p begin="00:00:03.000" end="00:00:05.000" ttm:agent="singerA">Verse one</p>
              <p begin="00:00:05.000" end="00:00:07.000" ttm:agent="singerB">Verse two</p>
            </div>
          </body>
        </tt>
        """

        let lines = LyricsContentParser.parseText(ttml)
        #expect(lines.map(\.voice) == [.group, .primary, .secondary])

        let serialized = LyricsContentParser.serializeTTML(lines)
        #expect(serialized.contains(#"<ttm:agent xml:id="v1000" type="group"/>"#))
        #expect(serialized.contains(#"ttm:agent="v1000""#))
        #expect(serialized.contains(#"<ttm:agent xml:id="v2" type="person"/>"#))

        let reparsed = LyricsContentParser.parseText(serialized)
        #expect(reparsed.map(\.voice) == [.group, .primary, .secondary])
        #expect(LyricsContentParser.areSemanticallyEquivalent(lines, reparsed))
    }

    @Test("LyricLine Codable round-trips .group, replacement kind, and legacy JSON without kind")
    func codableBackwardCompatibility() throws {
        let original = LyricLine(
            id: "l1",
            timestamp: 1.0,
            text: "繁體歌詞",
            voice: .group,
            manualTranslation: LyricManualTranslation(
                id: "sub1",
                text: "Traditional lyrics",
                languageCode: "en-US",
                source: .embeddedField,
                kind: .subtitle
            ),
            alternateManualTranslations: [
                LyricManualTranslation(
                    id: "rep1",
                    text: "简体歌词",
                    languageCode: "zh-Hans",
                    source: .embeddedField,
                    syllables: [LyricSyllable(text: "简体", start: 1.0, end: 1.5), LyricSyllable(text: "歌词", start: 1.5, end: 2.0)],
                    kind: .replacement
                ),
            ],
            romanization: "fan ti ge ci",
            romanizationLanguageCode: "zh-Latn",
            alternateRomanizations: [
                LyricTransliteration(id: "rom2", text: "faan4 tai2 go1 ci4", languageCode: "yue-Latn")
            ]
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(LyricLine.self, from: data)
        #expect(decoded.voice == .group)
        #expect(decoded.manualTranslation?.kind == .subtitle)
        #expect(decoded.replacementTracks.count == 1)
        #expect(decoded.replacementTracks.first?.kind == .replacement)
        #expect(decoded.replacementTracks.first?.syllables?.map(\.text) == ["简体", "歌词"])
        #expect(decoded.romanizationLanguageCode == "zh-Latn")
        #expect(decoded.alternateRomanizations.map(\.languageCode) == ["yue-Latn"])

        // Legacy JSON omitting `kind`, `romanizationLanguageCode`, and `alternateRomanizations`
        let legacyJSON = #"""
        {
          "id": "legacy-1",
          "timestamp": 2.0,
          "text": "Hello",
          "manualTranslation": {
            "id": "t1",
            "text": "你好",
            "languageCode": "zh-Hans",
            "source": "embeddedField"
          }
        }
        """#
        let legacy = try JSONDecoder().decode(LyricLine.self, from: Data(legacyJSON.utf8))
        #expect(legacy.voice == .primary)
        #expect(legacy.manualTranslation?.kind == .subtitle)
        #expect(legacy.replacementTracks.isEmpty)
        #expect(legacy.alternateRomanizations.isEmpty)
    }

    // MARK: - Replacement, Multi-Language Subtitles, and Multi-Transliteration TTML

    private let multiTrackTTML = """
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
        xml:lang="zh-Hant">
      <head>
        <metadata>
          <ttm:agent type="person" xml:id="v1"/>
          <ttm:agent type="group" xml:id="v1000"/>
          <itunes:iTunesMetadata>
            <itunes:translations>
              <itunes:translation type="replacement" xml:lang="zh-Hans">
                <itunes:text for="L1">
                  <span begin="1.000" end="1.500">你好</span><span begin="1.500" end="2.200">世界</span>
                  <span ttm:role="x-bg" begin="1.600" end="2.100"><span begin="1.600" end="2.100">回声</span></span>
                </itunes:text>
                <itunes:text for="L2">合唱时间</itunes:text>
              </itunes:translation>
              <itunes:translation type="subtitle" xml:lang="en-US">
                <itunes:text for="L1"><span begin="1.000" end="1.500">Hello </span><span begin="1.500" end="2.200">world</span></itunes:text>
                <itunes:text for="L2">Chorus time</itunes:text>
              </itunes:translation>
              <itunes:translation type="subtitle" xml:lang="ja-JP">
                <itunes:text for="L1"><span begin="1.000" end="2.200">こんにちは世界</span></itunes:text>
                <itunes:text for="L2">合唱の時間</itunes:text>
              </itunes:translation>
            </itunes:translations>
            <itunes:transliterations>
              <itunes:transliteration xml:lang="zh-Latn">
                <itunes:text for="L1"><span begin="1.000" end="1.500">nǐ hǎo </span><span begin="1.500" end="2.200">shì jiè</span></itunes:text>
                <itunes:text for="L2">hé chàng shí jiān</itunes:text>
              </itunes:transliteration>
              <itunes:transliteration xml:lang="yue-Latn">
                <itunes:text for="L1">nei5 hou2 sai3 gaai3</itunes:text>
                <itunes:text for="L2">hap6 coeng3 si4 gaan3</itunes:text>
              </itunes:transliteration>
            </itunes:transliterations>
          </itunes:iTunesMetadata>
        </metadata>
      </head>
      <body>
        <div>
          <p itunes:key="L1" begin="1.000" end="2.200" ttm:agent="v1">
            <span begin="1.000" end="1.500">妳好</span><span begin="1.500" end="2.200">世界</span>
            <span ttm:role="x-bg" begin="1.600" end="2.100"><span begin="1.600" end="2.100">回聲</span></span>
          </p>
          <p itunes:key="L2" begin="3.000" end="5.000" ttm:agent="v1000">合唱時間</p>
        </div>
      </body>
    </tt>
    """

    @Test("Parses replacement, multiple subtitle tracks, and multiple transliterations, and round-trips TTML")
    func parsesAndRoundTripsMultiTrackTTML() throws {
        let lines = LyricsContentParser.parseText(multiTrackTTML)
        #expect(lines.count == 2)
        #expect(lines.map(\.voice) == [.primary, .group])

        let first = try #require(lines.first)
        // manualTranslation stays reserved for subtitle tracks, never replacement.
        #expect(first.manualTranslation?.kind == .subtitle)
        #expect(first.manualTranslation?.languageCode == "en-US")
        #expect(first.subtitleTranslations.map(\.languageCode) == ["en-US", "ja-JP"])
        #expect(first.replacementTracks.map(\.languageCode) == ["zh-Hans"])
        #expect(first.replacementTracks.first?.text == "你好世界")
        #expect(first.replacementTracks.first?.syllables?.map(\.text) == ["你好", "世界"])
        #expect(first.background?.first?.replacementTracks.first?.text == "回声")
        #expect(first.romanization == "nǐ hǎo shì jiè")
        #expect(first.romanizationLanguageCode == "zh-Latn")
        #expect(first.alternateRomanizations.map(\.languageCode) == ["yue-Latn"])

        // Export to TTML preserves v1000, type="replacement", xml:lang, and word-level syllables.
        let exported = LyricsContentParser.serializeTTML(lines)
        #expect(exported.contains(#"<ttm:agent xml:id="v1000" type="group"/>"#))
        #expect(exported.contains(#"type="replacement" xml:lang="zh-Hans""#))
        #expect(exported.contains(#"ttm:role="x-translation" xml:lang="en-US""#))
        #expect(exported.contains(#"ttm:role="x-translation" xml:lang="ja-JP""#))
        #expect(exported.contains(#"ttm:role="x-roman" xml:lang="zh-Latn""#))
        #expect(exported.contains(#"ttm:role="x-roman" xml:lang="yue-Latn""#))

        let reparsed = LyricsContentParser.parseText(exported)
        #expect(LyricsContentParser.areSemanticallyEquivalent(lines, reparsed))
        #expect(reparsed[0].replacementTracks.first?.syllables?.map(\.text) == ["你好", "世界"])
        #expect(reparsed[0].background?.first?.replacementTracks.first?.text == "回声")
    }

    @Test("Track selection replaces primary text + syllables, selects subtitle language, and switches transliteration")
    func appliesReplacementSubtitleAndTransliterationSelections() throws {
        let lines = LyricsContentParser.parseText(multiTrackTTML)
        let catalog = LyricTrackSelectionPolicy.catalog(for: lines)

        #expect(catalog.originalLanguageCode == "zh-Hant")
        #expect(catalog.replacementTracks.map(\.languageCode) == ["zh-Hans"])
        #expect(catalog.subtitleTracks.map(\.languageCode) == ["en-US", "ja-JP"])
        #expect(catalog.transliterationTracks.map(\.languageCode) == ["zh-Latn", "yue-Latn"])
        #expect(catalog.tracks == [.translation, .romanization, .replacement])

        // 1. Select replacement zh-Hans + subtitle ja-JP + transliteration yue-Latn
        let zhHansID = try #require(catalog.replacementTracks.first?.id)
        let jaID = try #require(catalog.subtitleTracks.last?.id)
        let yueID = try #require(catalog.transliterationTracks.last?.id)

        let selected = LyricTrackSelectionPolicy.presenting(
            lines,
            selection: LyricTrackSelection(
                replacementTrackID: zhHansID,
                subtitleTrackID: jaID,
                transliterationTrackID: yueID
            ),
            showsBundledTranslations: true,
            targetLanguageCode: "en"
        )

        #expect(selected.lines.map(\.text) == ["你好世界", "合唱时间"])
        #expect(selected.lines[0].syllables?.map(\.text) == ["你好", "世界"])
        #expect(selected.lines[0].syllables?.map(\.start) == [1.0, 1.5])
        #expect(selected.lines[0].background?.first?.text == "回声")
        #expect(selected.lines[0].background?.first?.syllables?.map(\.text) == ["回声"])
        // Replacement tracks are stripped from display companions.
        #expect(selected.lines[0].replacementTracks.isEmpty)
        // Subtitle selection pinned ja-JP with its word-level syllables.
        #expect(selected.lines[0].manualTranslation?.text == "こんにちは世界")
        #expect(selected.lines[0].manualTranslation?.syllables?.map(\.start) == [1.0])
        #expect(LyricTrackSelectionPolicy.pinnedSubtitleLanguageCode(in: selected.lines) == "ja-JP")
        // Transliteration switched to Cantonese Jyutping.
        #expect(selected.lines[0].romanization == "nei5 hou2 sai3 gaai3")
        #expect(selected.lines[0].romanizationLanguageCode == "yue-Latn")

        // 2. Turn bundled translations off: replacement and transliteration still work, subtitles hidden.
        let hiddenSub = LyricTrackSelectionPolicy.presenting(
            lines,
            selection: LyricTrackSelection(replacementTrackID: zhHansID),
            showsBundledTranslations: false,
            targetLanguageCode: "en"
        )
        #expect(hiddenSub.lines[0].text == "你好世界")
        #expect(hiddenSub.lines[0].allManualTranslations.isEmpty)
        #expect(hiddenSub.lines[0].romanization == "nǐ hǎo shì jiè")
        #expect(LyricTrackSelectionPolicy.pinnedSubtitleLanguageCode(in: hiddenSub.lines) == nil)
    }

    @Test("Replacement-only TTML does not show a spurious subtitle translation")
    func replacementOnlyDocumentHasNoSubtitleTrack() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" xml:lang="zh-Hant">
          <head><metadata><itunes:iTunesMetadata><itunes:translations>
            <itunes:translation type="replacement" xml:lang="zh-Hans">
              <itunes:text for="L1">简体歌词</itunes:text>
            </itunes:translation>
          </itunes:translations></itunes:iTunesMetadata></metadata></head>
          <body><div><p itunes:key="L1" begin="1s" end="3s">繁體歌詞</p></div></body>
        </tt>
        """

        let lines = LyricsContentParser.parseText(ttml)
        let first = try #require(lines.first)
        #expect(first.manualTranslation == nil)
        #expect(first.replacementTracks.map(\.text) == ["简体歌词"])
        #expect(LyricCompanionTextPolicy.items(for: first, translatedText: nil).isEmpty)

        let bundled = LyricBundledTranslationPolicy.presentation(of: lines, showsBundledTranslations: true)
        #expect(!bundled.tracks.contains(.translation))
        #expect(bundled.tracks.contains(.replacement))

        let catalog = LyricTrackSelectionPolicy.catalog(for: lines)
        #expect(catalog.hasReplacementTracks)
        #expect(!catalog.hasSubtitleTracks)
        #expect(!catalog.hasTransliteration)
    }

    // MARK: - OpenSubsonic `type` Extension & Group Agent

    @Test("OpenSubsonic supports structuredLyrics[].type (replacement / subtitle / omitted / unknown) and group agents")
    func openSubsonicSupportsTrackTypeAndGroupAgent() throws {
        let json = #"""
        [
          {
            "kind": "main",
            "lang": "zh-Hant",
            "synced": true,
            "agents": [
              {"id": "v1", "role": "main"},
              {"id": "v1000", "role": "group"}
            ],
            "line": [
              {"start": 1000, "end": 3000, "value": "繁體一句"},
              {"start": 3500, "end": 5500, "value": "全體合唱"}
            ],
            "cueLine": [
              {"index": 0, "agentId": "v1", "start": 1000, "end": 3000, "value": "繁體一句"},
              {"index": 1, "agentId": "v1000", "start": 3500, "end": 5500, "value": "全體合唱"}
            ]
          },
          {
            "kind": "translation",
            "type": "replacement",
            "lang": "zh-Hans",
            "synced": true,
            "line": [
              {"start": 1000, "end": 3000, "value": "简体一句"},
              {"start": 3500, "end": 5500, "value": "全体合唱"}
            ],
            "cueLine": [
              {
                "index": 0, "start": 1000, "end": 3000, "value": "简体一句",
                "cue": [
                  {"start": 1000, "end": 2000, "value": "简体"},
                  {"start": 2000, "end": 3000, "value": "一句"}
                ]
              }
            ]
          },
          {
            "kind": "translation",
            "type": "subtitle",
            "lang": "en-US",
            "synced": true,
            "line": [
              {"start": 1000, "end": 3000, "value": "Line one"}
            ]
          },
          {
            "kind": "translation",
            "lang": "ja-JP",
            "synced": true,
            "line": [
              {"start": 1000, "end": 3000, "value": "一行目"}
            ]
          },
          {
            "kind": "translation",
            "type": "future-custom-type",
            "lang": "fr",
            "synced": true,
            "line": [
              {"start": 1000, "end": 3000, "value": "Première ligne"}
            ]
          }
        ]
        """#

        let tracks = try JSONDecoder().decode([OpenSubsonicLyricsConverter.Track].self, from: Data(json.utf8))
        let lines = OpenSubsonicLyricsConverter.read(from: tracks).lines
        #expect(lines.count == 2)
        #expect(lines.map(\.voice) == [.primary, .group])

        let first = try #require(lines.first)
        #expect(first.replacementTracks.count == 1)
        #expect(first.replacementTracks.first?.languageCode == "zh-Hans")
        #expect(first.replacementTracks.first?.syllables?.map(\.text) == ["简体", "一句"])

        // subtitle + omitted type + unknown type all default to .subtitle
        #expect(first.subtitleTranslations.map(\.languageCode) == ["en-US", "ja-JP", "fr"])
        #expect(first.manualTranslation?.languageCode == "en-US")

        let catalog = LyricTrackSelectionPolicy.catalog(for: lines)
        #expect(catalog.replacementTracks.map(\.languageCode) == ["zh-Hans"])
        #expect(catalog.subtitleTracks.map(\.languageCode) == ["en-US", "ja-JP", "fr"])
    }

    @Test("Comments on chorus lines keep the anchor older versions wrote and never sync the group voice")
    func chorusLineCommentAnchorsStayCompatible() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body>
            <div>
              <p begin="00:00:01.000" end="00:00:03.000" ttm:agent="v1">Lead line</p>
              <p begin="00:00:05.000" end="00:00:08.000" ttm:agent="v1000">Everyone together</p>
            </div>
          </body>
        </tt>
        """
        let lines = LyricsContentParser.parseText(ttml)
        #expect(lines.map(\.voice) == [.primary, .group])

        let anchor = try #require(LyricLineCommentAnchor.index(lines)[lines[1].id])
        // Before chorus lines had their own voice, v1000 was read as the primary voice.
        let writtenByOlderVersion = LyricLineCommentAnchor(text: "Everyone together", occurrence: 0, voice: .primary, timestamp: 5)
        #expect(anchor.id == writtenByOlderVersion.id)
        let encoded = String(decoding: try JSONEncoder().encode(anchor), as: UTF8.self)
        #expect(!encoded.contains("\"group\""))
    }

    // MARK: - Issue #456 Real-World Apple Music TTML Scenarios

    @Test("Pretty-printed word-level TTML restores Korean/Latin word spaces while keeping CJK and syllable-split spans tight")
    func handlesPrettyPrintedInterSpanWhitespaceAndDivAgentInheritance() throws {
        // Mirrors Issue #456 sample 02: pretty-printed spans without intra-span spaces,
        // `div`-level `ttm:agent` inheritance + `<p>` override, `v1`/`v2`/`v1000`, and English lines
        // whose head `<translation>` and `<transliteration>` repeat the English text verbatim.
        let sample02TTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml"
            xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
            xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
            itunes:timing="Word"
            xml:lang="ko">
          <head>
            <metadata>
              <ttm:agent type="person" xml:id="v1"/>
              <ttm:agent type="person" xml:id="v2"/>
              <ttm:agent type="group" xml:id="v1000"/>
              <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
                <translations>
                  <translation type="subtitle" xml:lang="zh-Hans">
                    <text for="L1">Oh, lanterns glow along the pier</text>
                    <text for="L2">每当那只小船离开岸边</text>
                    <text for="L3">我们一起去灯塔吧</text>
                    <text for="L4">请记住 Oh, oh, oh, oh</text>
                  </translation>
                </translations>
                <transliterations>
                  <transliteration automaticallyCreated="true" xml:lang="ko-Latn">
                    <text for="L1">
                      <span xmlns="http://www.w3.org/ns/ttml" begin="0.515" end="1.323">Oh,</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="1.323" end="2.555">lanterns</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="2.555" end="3.213">glow</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="3.213" end="3.570">along</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="3.570" end="4.874">the</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="4.874" end="5.664">pier</span>
                    </text>
                    <text for="L2">
                      <span xmlns="http://www.w3.org/ns/ttml" begin="5.848" end="6.555">ja geun</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="6.555" end="7.067">bae ga</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="7.067" end="7.401">gal</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="7.401" end="8.800">ttae myeon</span>
                    </text>
                    <text for="L3">
                      <span xmlns="http://www.w3.org/ns/ttml" begin="10.000" end="11.000">deung dae ro</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="11.000" end="12.000">ga ja</span>
                    </text>
                    <text for="L4">
                      <span xmlns="http://www.w3.org/ns/ttml" begin="12.500" end="13.500">gi eok hae</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="13.500" end="14.500">Oh,</span>
                      <span xmlns="http://www.w3.org/ns/ttml" begin="14.500" end="15.500">oh</span>
                    </text>
                  </transliteration>
                </transliterations>
              </iTunesMetadata>
            </metadata>
          </head>
          <body dur="0:20.000">
            <div begin="0.515" end="8.800" itunes:songPart="Chorus" ttm:agent="v2">
              <p begin="0.515" end="5.664" itunes:key="L1">
                <span begin="0.515" end="1.323">Oh,</span>
                <span begin="1.323" end="2.555">lanterns</span>
                <span begin="2.555" end="3.213">glow</span>
                <span begin="3.213" end="3.570">along</span>
                <span begin="3.570" end="4.874">the</span>
                <span begin="4.874" end="5.664">pier</span>
              </p>
              <p begin="5.848" end="8.800" itunes:key="L2">
                <span begin="5.848" end="6.555">작은</span>
                <span begin="6.555" end="7.067">배가</span>
                <span begin="7.067" end="7.401">갈</span>
                <span begin="7.401" end="8.800">때면</span>
              </p>
            </div>
            <div begin="10.000" end="15.500" itunes:songPart="Chorus" ttm:agent="v1000">
              <p begin="10.000" end="12.000" itunes:key="L3">
                <span begin="10.000" end="11.000">등대로</span>
                <span begin="11.000" end="12.000">가자</span>
              </p>
              <p begin="12.500" end="15.500" itunes:key="L4" ttm:agent="v1">
                <span begin="12.500" end="13.500">기억해</span>
                <span begin="13.500" end="14.500">Oh,</span>
                <span begin="14.500" end="15.500">oh</span>
              </p>
            </div>
          </body>
        </tt>
        """

        let lines = LyricsContentParser.parseText(sample02TTML)
        #expect(lines.count == 4)
        #expect(lines.map(\.voice) == [.secondary, .secondary, .group, .primary])
        #expect(lines[0].text == "Oh, lanterns glow along the pier")
        #expect(lines[0].syllables?.map(\.text) == ["Oh, ", "lanterns ", "glow ", "along ", "the ", "pier"])
        #expect(lines[1].text == "작은 배가 갈 때면")
        #expect(lines[1].syllables?.map(\.text) == ["작은 ", "배가 ", "갈 ", "때면"])
        #expect(lines[1].romanization == "ja geun bae ga gal ttae myeon")
        #expect(lines[1].romanizationSyllables?.map(\.text) == ["ja geun ", "bae ga ", "gal ", "ttae myeon"])
        #expect(lines[2].text == "등대로 가자")
        #expect(lines[3].text == "기억해 Oh, oh")

        // Duplicate English transliteration and translation on English-only lines stay hidden on screen.
        let line0Items = LyricCompanionTextPolicy.items(for: lines[0], translatedText: lines[0].manualTranslation?.text)
        #expect(line0Items.isEmpty)
        let line2Items = LyricCompanionTextPolicy.items(for: lines[1], translatedText: lines[1].manualTranslation?.text)
        #expect(line2Items.map(\.text) == ["ja geun bae ga gal ttae myeon", "每当那只小船离开岸边"])
        #expect(line2Items[0].isWordLevel)

        // Pretty-printed CJK Han/Kana never receives spaces across XML newlines.
        let cjkPretty = """
        <tt xmlns="http://www.w3.org/ns/ttml" xml:lang="ja">
          <body><div>
            <p begin="1s" end="3s">
              <span begin="1s" end="2s">君</span>
              <span begin="2s" end="2.5s">と</span>
              <span begin="2.5s" end="3s">歩く</span>
            </p>
          </div></body>
        </tt>
        """
        let cjkLine = try #require(LyricsContentParser.parseText(cjkPretty).first)
        #expect(cjkLine.text == "君と歩く")
        #expect(cjkLine.syllables?.map(\.text) == ["君", "と", "歩く"])

        // Syllable-timed TTML (either via intra-span spaces elsewhere in body or itunes:timing="Syllable")
        // keeps single-word syllable splits tight across XML newlines, and survives TTML round-trip.
        let syllableTTML = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" itunes:timing="Syllable">
          <body><div>
            <p begin="1s" end="2s">
              <span begin="1s" end="1.5s">BA</span>
              <span begin="1.5s" end="2s">BY</span>
            </p>
          </div></body>
        </tt>
        """
        let syllableParsed = LyricsContentParser.parseText(syllableTTML)
        #expect(syllableParsed.first?.text == "BABY")
        let syllableRoundTrip = LyricsContentParser.parseText(LyricsContentParser.serializeTTML(syllableParsed))
        #expect(syllableRoundTrip.first?.text == "BABY")
        #expect(syllableRoundTrip.first?.syllables?.map(\.text) == ["BA", "BY"])
    }

    @Test("Cantonese TTML resolves v2000 type=other overlapping vocals, out-of-order Jyutping, and x-bg replacements")
    func parsesCantoneseV2000OverlapAndJyutpingReplacementTracks() throws {
        // Mirrors Issue #456 sample 03: `v1` + `v2000` (`type="other"`),
        // NBSP between phrases, untimed outer `x-bg` with timed inner syllables, out-of-order
        // `zh-Latn-jyutping` transliteration, and overlapping climax lines L27 (`v1`) + L28 (`v2000`).
        let cantoneseTTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml"
            xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
            xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
            itunes:timing="Word"
            xml:lang="zh-Hant">
          <head>
            <metadata>
              <ttm:agent type="person" xml:id="v1"/>
              <ttm:agent type="other" xml:id="v2000"/>
              <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
                <translations>
                  <translation type="replacement" xml:lang="zh-Hans">
                    <text for="L4"><span begin="33.920" end="36.636">纸船飘过旧码头</span>\u{00A0}<span begin="37.047" end="38.824">会记得</span> <span ttm:role="x-bg"><span begin="38.256" end="39.099">(灯还</span><span begin="39.099" end="40.184">亮着)</span></span></text>
                    <text for="L27"><span begin="205.621" end="210.134">你我同行</span> <span begin="210.134" end="211.856">Oh, yeah</span></text>
                    <text for="L28"><span begin="211.067" end="216.676">愿这盏灯火照亮每一条归家路</span></text>
                  </translation>
                </translations>
                <transliterations>
                  <transliteration xml:lang="zh-Latn-jyutping">
                    <text for="L28"><span begin="211.067" end="216.676">jyun ze zaan dang fo ziu loeng mui jat tiu gwai gaa lou</span></text>
                    <text for="L4"><span begin="33.920" end="36.636">zi syun piu gwo gau maa tau</span> <span begin="37.047" end="38.824">wui gei dak</span> <span ttm:role="x-bg"><span begin="38.256" end="39.099">(dang waan</span> <span begin="39.099" end="40.184">loeng zoek)</span></span></text>
                    <text for="L27"><span begin="205.621" end="210.134">nei ngo tung hang</span> <span begin="210.134" end="211.856">Oh, yeah</span></text>
                  </transliteration>
                </transliterations>
              </iTunesMetadata>
            </metadata>
          </head>
          <body>
            <div>
              <p begin="33.920" end="40.184" itunes:key="L4" ttm:agent="v1"><span begin="33.920" end="36.636">紙船飄過舊碼頭</span> <span begin="37.047" end="38.824">會記得</span> <span ttm:role="x-bg"><span begin="38.256" end="39.099">(燈還</span><span begin="39.099" end="40.184">亮著)</span></span></p>
              <p begin="205.621" end="211.856" itunes:key="L27" ttm:agent="v1"><span begin="205.621" end="210.134">你我同行</span> <span begin="210.134" end="211.856">Oh, yeah</span></p>
            </div>
            <div begin="211.067" end="216.676" ttm:agent="v2000">
              <p begin="211.067" end="216.676" itunes:key="L28"><span begin="211.067" end="216.676">願這盞燈火照亮每一條歸家路</span></p>
            </div>
          </body>
        </tt>
        """

        let lines = LyricsContentParser.parseText(cantoneseTTML)
        #expect(lines.count == 3)
        #expect(lines.map(\.voice) == [.primary, .primary, .secondary])
        #expect(KaraokeDuetGatePolicy.hasDuetParts(lines))

        // At 211.4s, L27 (v1) and L28 (v2000) overlap and highlight concurrently!
        let active = try #require(LyricConcurrentVoicePolicy.activeRows(in: lines, at: 211.4))
        #expect(active.rows == [1, 2])
        #expect(active.isConcurrent)

        // Language identity for zh-Latn-jyutping stays Latin (`zh-Latn`), never collapsing into Han `zh`.
        #expect(LyricTranslationGroupingPolicy.languageIdentity("zh-Latn-jyutping") == "zh-Latn")

        let catalog = LyricTrackSelectionPolicy.catalog(for: lines)
        #expect(catalog.replacementTracks.map(\.languageCode) == ["zh-Hans"])
        #expect(catalog.transliterationTracks.map(\.languageCode) == ["zh-Latn-jyutping"])

        let zhHansID = try #require(catalog.replacementTracks.first?.id)
        let presented = LyricTrackSelectionPolicy.presenting(
            lines,
            selection: LyricTrackSelection(replacementTrackID: zhHansID),
            showsBundledTranslations: true
        )
        #expect(presented.lines[0].text == "纸船飘过旧码头\u{00A0}会记得")
        #expect(presented.lines[0].syllables?.count == 2)
        #expect(presented.lines[0].background?.first?.text == "(灯还亮着)")
        #expect(presented.lines[0].background?.first?.syllables?.map(\.text) == ["(灯还", "亮着)"])
        #expect(presented.lines[0].background?.first?.romanization == "(dang waan loeng zoek)")
        #expect(presented.lines[0].background?.first?.romanizationSyllables?.count == 2)
        #expect(presented.lines[2].text == "愿这盏灯火照亮每一条归家路")

        // Round-trip through TTML serializer preserves replacement, Jyutping, backing vocals, and voice roles.
        let serialized = LyricsContentParser.serializeTTML(lines)
        let reparsed = LyricsContentParser.parseText(serialized)
        #expect(LyricsContentParser.areSemanticallyEquivalent(lines, reparsed))
        #expect(reparsed.map(\.voice) == [.primary, .primary, .secondary])
    }

    @Test("Distinct transliteration variants (zh-Latn-jyutping vs zh-Latn-pinyin) and regional subtitle tracks stay selectable")
    func preservesDistinctVariantAndRegionalTracks() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml"
            xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
            xml:lang="zh-Hant">
          <head><metadata><itunes:iTunesMetadata>
            <itunes:translations>
              <itunes:translation type="subtitle" xml:lang="en-US">
                <itunes:text for="L1">Color</itunes:text>
              </itunes:translation>
              <itunes:translation type="subtitle" xml:lang="en-GB">
                <itunes:text for="L1">Colour</itunes:text>
              </itunes:translation>
            </itunes:translations>
            <itunes:transliterations>
              <itunes:transliteration xml:lang="zh-Latn-jyutping">
                <itunes:text for="L1">sik1 coi2</itunes:text>
              </itunes:transliteration>
              <itunes:transliteration xml:lang="zh-Latn-pinyin">
                <itunes:text for="L1">sè cǎi</itunes:text>
              </itunes:transliteration>
            </itunes:transliterations>
          </itunes:iTunesMetadata></metadata></head>
          <body><div><p itunes:key="L1" begin="1s" end="3s">色彩</p></div></body>
        </tt>
        """

        let lines = LyricsContentParser.parseText(ttml)
        let catalog = LyricTrackSelectionPolicy.catalog(for: lines)
        #expect(catalog.transliterationTracks.count == 2)
        #expect(catalog.transliterationTracks.map(\.languageCode) == ["zh-Latn-jyutping", "zh-Latn-pinyin"])
        #expect(catalog.subtitleTracks.count == 2)
        #expect(catalog.subtitleTracks.map(\.languageCode) == ["en-US", "en-GB"])

        let zhLocale = Locale(identifier: "zh-Hans")
        let jyutpingLabel = LyricTrackSelectionPolicy.displayName(forLanguageCode: "zh-Latn-jyutping", fallback: "", locale: zhLocale)
        let pinyinLabel = LyricTrackSelectionPolicy.displayName(forLanguageCode: "zh-Latn-pinyin", fallback: "", locale: zhLocale)
        #expect(jyutpingLabel != pinyinLabel)

        // Automatic subtitle matching prefers exact regional tag `en-GB` over `en-US`.
        let autoGB = LyricTrackSelectionPolicy.presenting(
            lines,
            selection: .automatic,
            showsBundledTranslations: true,
            targetLanguageCode: "en-GB"
        )
        #expect(autoGB.lines[0].manualTranslation?.text == "Colour")

        // Selecting Pinyin switches active romanization away from Jyutping.
        let pinyinID = try #require(catalog.transliterationTracks.last?.id)
        let pinyinPresented = LyricTrackSelectionPolicy.presenting(
            lines,
            selection: LyricTrackSelection(transliterationTrackID: pinyinID),
            showsBundledTranslations: true
        )
        #expect(pinyinPresented.lines[0].romanization == "sè cǎi")
        #expect(pinyinPresented.lines[0].romanizationLanguageCode == "zh-Latn-pinyin")
    }

    @Test("xml:space=preserve and OpenSubsonic v2000/other/organization agents + TTML sourceText export work end-to-end")
    func preservesXMLSpaceAndExportsOpenSubsonicMultiTrackTTML() throws {
        let preserved = """
        <tt xmlns="http://www.w3.org/ns/ttml" xml:space="preserve">
          <body><div><p begin="1s" end="3s"><span begin="1s" end="2s">A</span>  <span begin="2s" end="3s">B</span></p></div></body>
        </tt>
        """
        let preservedLine = try #require(LyricsContentParser.parseText(preserved).first)
        #expect(preservedLine.text == "A  B")

        let json = #"""
        [
          {
            "kind": "main",
            "lang": "zh-Hant",
            "synced": true,
            "agents": [
              {"id": "v1", "role": " main "},
              {"id": "v2000", "role": "other"},
              {"id": "choir", "role": "organization"},
              {"id": "echo", "role": " BG "}
            ],
            "line": [
              {"start": 1000, "end": 4000, "value": "主唱"},
              {"start": 3500, "end": 6000, "value": "副聲部"},
              {"start": 6500, "end": 9000, "value": "大合唱"}
            ],
            "cueLine": [
              {"index": 0, "agentId": "v1", "start": 1000, "end": 4000, "value": "主唱"},
              {"index": 0, "agentId": "echo", "start": 2500, "end": 3800, "value": "(回音)"},
              {"index": 1, "agentId": "v2000", "start": 3500, "end": 6000, "value": "副聲部"},
              {"index": 2, "agentId": "choir", "start": 6500, "end": 9000, "value": "大合唱"}
            ]
          },
          {
            "kind": "translation",
            "type": "replacement",
            "lang": "zh-Hans",
            "synced": true,
            "line": [
              {"start": 1000, "end": 4000, "value": "主唱简体"},
              {"start": 3500, "end": 6000, "value": "副声部"},
              {"start": 6500, "end": 9000, "value": "大合唱"}
            ]
          },
          {
            "kind": "pronunciation",
            "lang": "zh-Latn-jyutping",
            "synced": true,
            "line": [
              {"start": 1000, "end": 4000, "value": "zyu2 coeng3"}
            ]
          }
        ]
        """#

        let tracks = try JSONDecoder().decode([OpenSubsonicLyricsConverter.Track].self, from: Data(json.utf8))
        let result = OpenSubsonicLyricsConverter.read(from: tracks)
        #expect(result.lines.map(\.voice) == [.primary, .secondary, .group])
        #expect(result.lines[0].background?.first?.text == "(回音)")
        #expect(result.lines[0].romanizationLanguageCode == "zh-Latn-jyutping")

        let exportedTTML = try #require(result.sourceText)
        let reparsed = LyricsContentParser.parseText(exportedTTML)
        #expect(LyricsContentParser.areSemanticallyEquivalent(result.lines, reparsed))
        #expect(reparsed.map(\.voice) == [.primary, .secondary, .group])
    }
}
