import Foundation
import Testing
@testable import PrimuseKit

@Suite("Song script analysis cost")
struct SongScriptAnalyzerPerformanceTests {
    @Test("A four-minute song is analysed within the time budget and encodes to a few kilobytes")
    func fourMinuteBudget() throws {
        let block = SongScriptSynthesizer.verseChorusSong()
        var song = SongScriptSynthesizer(seconds: 0)
        while song.duration < 240 { song.append(block) }
        var script: SongScript?
        let elapsed = ContinuousClock().measure { script = analyzeSongScript(song) }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("[song-script] four-minute analysis: \(seconds) s for \(song.duration) s of audio")
        let result = try #require(script)
        // 上限按 Debug 构建定（Release 快得多）；抓的是退化成平方复杂度这类问题。
        #expect(seconds < 10)
        let data = try result.encoded()
        print("[song-script] four-minute script: \(data.count) bytes, \(result.beatCount) beats, "
            + "\(result.segments.count) segments, tempo \(result.tempo)")
        #expect(data.count < 16 * 1024)
        #expect(abs(result.tempo - 120) < 1)
    }
}
