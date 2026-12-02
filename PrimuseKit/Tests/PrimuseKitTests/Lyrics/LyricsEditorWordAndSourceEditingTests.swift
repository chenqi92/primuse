import Foundation
import Testing
@testable import PrimuseKit

@Suite("Lyrics editor word and source editing")
struct LyricsEditorWordAndSourceEditingTests {

    @Test("Audio transcription formatter produces directly editable ELRC even with inter-word pauses")
    func transcriptionFormatterProducesEditableELRC() {
        let result = AIAudioTranscriptionResult(words: [
            AIAudioTranscriptionWord(text: "今", startTime: 1.0, endTime: 1.25),
            AIAudioTranscriptionWord(text: "天", startTime: 1.45, endTime: 1.70),
            AIAudioTranscriptionWord(text: "晴", startTime: 1.95, endTime: 2.35),
        ])
        var document = AIAudioTranscriptionLyricsFormatter.document(from: result)
        document.source = .transcript

        #expect(!LyricsStructuredPersistencePolicy.requiresTTML(document.lyricLines()))
        #expect(document.permitsSourceTextEditing)
        #expect(document.canOpenDirectlyAsELRCSource)
        #expect(document.serialized() == "[00:01.000]<00:01.000>今<00:01.450>天<00:01.950>晴<00:02.350>")

        let edited = document.replacingOriginalSource(
            with: "[00:01.000]<00:01.000>晴<00:01.450>天<00:01.950>好<00:02.350>"
        )
        #expect(edited.lines.first?.text == "晴天好")
        #expect(edited.lines.first?.syllables?.map(\.text) == ["晴", "天", "好"])
        #expect(edited.lines.first?.syllables?.map(\.start) == [1.0, 1.45, 1.95])
        #expect(edited.source == .transcript)
    }

    @Test("Legacy saved transcripts with explicit word ends still open directly as ELRC unless carrying extra tracks")
    func legacySavedTranscriptOpensAsELRCUnlessSupplemented() {
        var legacyTranscript = LyricsEditorDocument(lyricLines: [
            LyricLine(
                timestamp: 1.0,
                text: "Hello world",
                isSynchronized: true,
                syllables: [
                    LyricSyllable(text: "Hello", start: 1.0, end: 1.3, endTiming: .explicit),
                    LyricSyllable(text: " world", start: 1.6, end: 2.1, endTiming: .explicit),
                ],
                endTimestamp: 2.1,
                documentSource: .transcript
            ),
        ])
        #expect(!legacyTranscript.permitsSourceTextEditing)
        #expect(legacyTranscript.canOpenDirectlyAsELRCSource)

        legacyTranscript.updateManualTranslation("你好世界", at: 0, allowsStructuredOnly: true)
        #expect(!legacyTranscript.canOpenDirectlyAsELRCSource)
    }

    @Test("Updating a single syllable preserves word timing and inter-word spacing")
    func updatesSingleSyllablePreservingTimingAndSpacing() {
        var cjk = LyricsEditorDocument(lines: [
            EditableLyricLine(
                timestamp: 12.0,
                text: "今天好",
                syllables: [
                    LyricSyllable(text: "今", start: 12.0, end: 12.4, endTiming: .inferred),
                    LyricSyllable(text: "天", start: 12.4, end: 12.8, endTiming: .inferred),
                    LyricSyllable(text: "好", start: 12.8, end: 13.3, endTiming: .explicit),
                ]
            ),
        ])
        let cjkUpdated = cjk.updateSyllableText("晴", at: 0, syllableIndex: 0)
        #expect(cjkUpdated)
        #expect(cjk.lines[0].text == "晴天好")
        #expect(cjk.lines[0].syllables?.map(\.text) == ["晴", "天", "好"])
        #expect(cjk.lines[0].syllables?.map(\.start) == [12.0, 12.4, 12.8])
        #expect(cjk.lines[0].syllables?.map(\.end) == [12.4, 12.8, 13.3])

        var latin = LyricsEditorDocument(lines: [
            EditableLyricLine(
                timestamp: 2.0,
                text: "Hello old world",
                syllables: [
                    LyricSyllable(text: "Hello", start: 2.0, end: 2.4, endTiming: .inferred),
                    LyricSyllable(text: " old", start: 2.4, end: 2.8, endTiming: .inferred),
                    LyricSyllable(text: " world", start: 2.8, end: 3.4, endTiming: .explicit),
                ]
            ),
        ])
        let latinUpdated = latin.updateSyllableText("new", at: 0, syllableIndex: 1)
        #expect(latinUpdated)
        #expect(latin.lines[0].text == "Hello new world")
        #expect(latin.lines[0].syllables?.map(\.text) == ["Hello", " new", " world"])
        #expect(!LyricsStructuredPersistencePolicy.requiresTTML(latin.lyricLines()))
    }

    @Test("Removing a syllable updates head or neighbor boundaries and keeps outer spacing clean")
    func removesSyllableCleanly() {
        var document = LyricsEditorDocument(lines: [
            EditableLyricLine(
                timestamp: 1.0,
                text: "uh Hello big world",
                syllables: [
                    LyricSyllable(text: "uh", start: 1.0, end: 1.3, endTiming: .inferred),
                    LyricSyllable(text: " Hello", start: 1.3, end: 1.8, endTiming: .inferred),
                    LyricSyllable(text: " big", start: 1.8, end: 2.2, endTiming: .inferred),
                    LyricSyllable(text: " world", start: 2.2, end: 2.9, endTiming: .explicit),
                ]
            ),
        ])

        let removedHead = document.removeSyllable(at: 0, syllableIndex: 0)
        #expect(removedHead)
        #expect(document.lines[0].timestamp == 1.3)
        #expect(document.lines[0].text == "Hello big world")
        #expect(document.lines[0].syllables?.first?.text == "Hello")

        let removedMiddle = document.removeSyllable(at: 0, syllableIndex: 1)
        #expect(removedMiddle)
        #expect(document.lines[0].text == "Hello world")
        #expect(document.lines[0].syllables?.map(\.start) == [1.3, 2.2])
        #expect(document.lines[0].syllables?.map(\.end) == [2.2, 2.9])

        let removedTail = document.removeSyllable(at: 0, syllableIndex: 1)
        #expect(removedTail)
        #expect(document.lines[0].text == "Hello")
        #expect(document.lines[0].syllables?.map(\.end) == [2.9])
        let removedLastRemaining = document.removeSyllable(at: 0, syllableIndex: 0)
        #expect(!removedLastRemaining)
    }

    @Test("Structured TTML documents round-trip through TTML source editing and allow explicit ELRC conversion")
    func editsTTMLSourceAndConvertsToELRC() throws {
        let backing = LyricLine(
            timestamp: 5.5,
            text: "echo",
            isSynchronized: true,
            endTimestamp: 6.2,
            voice: .secondary
        )
        let original = LyricsEditorDocument(lyricLines: [
            LyricLine(
                timestamp: 5.0,
                text: "Sing now",
                isSynchronized: true,
                syllables: [
                    LyricSyllable(text: "Sing", start: 5.0, end: 5.4, endTiming: .explicit),
                    LyricSyllable(text: " now", start: 5.6, end: 6.1, endTiming: .explicit),
                ],
                endTimestamp: 6.2,
                voice: .primary,
                background: [backing],
                documentSource: .file("song.ttml")
            ),
        ])

        let ttml = original.editableTTMLSource()
            .replacingOccurrences(of: "Sing", with: "Shine")
        let updatedTTML = original.replacingSourceAllowingConversion(with: ttml)
        let line = try #require(updatedTTML.lyricLines().first)
        #expect(line.text == "Shine now")
        #expect(line.background?.first?.text == "echo")
        #expect(updatedTTML.source == .file("song.ttml"))

        let elrc = original.originalOnlySerialized()
            .replacingOccurrences(of: "Sing", with: "Move")
        let converted = original.replacingSourceAllowingConversion(with: elrc)
        #expect(converted.lines.first?.text == "Move now")
        #expect(converted.lines.first?.isWordLevel == true)
        #expect(converted.permitsSourceTextEditing)
    }
}
