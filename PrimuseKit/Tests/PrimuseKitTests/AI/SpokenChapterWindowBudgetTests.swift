import Testing
@testable import PrimuseKit

struct SpokenChapterWindowBudgetTests {
    private typealias G = SpokenChapterGeneration

    @Test func denseTranscriptSharesItsBudgetWithContext() {
        let lines = (0..<75).map { G.Line(id: String($0), start: Double($0), text: String(repeating: "言", count: 80)) }
        let windows = G.windows(lines, maximumCharacters: 1200, maximumLines: 20)
        for window in windows {
            #expect(window.lines.reduce(0) { $0 + $1.text.count } <= 1200)
            #expect(window.lines.count <= 20)
            #expect(!window.ownedIDs.isEmpty)
        }
        let owned = windows.flatMap { window in window.lines.filter { window.ownedIDs.contains($0.id) } }
        #expect(owned == lines)
        #expect(windows[1].lines.prefix(2).map(\.id) == ["13", "14"])
    }

    @Test func noContextCrossesLongPausesOrSingleRowWindows() {
        let lines = [0.0, 1, 31, 32].enumerated().map { G.Line(id: String($0.offset), start: $0.element, text: "Scene") }
        let groups = G.windows(lines, maximumSeconds: 30)
        #expect(groups.map { $0.lines.map(\.id) } == [["0", "1"], ["2", "3"]])
        #expect(G.windows(lines, maximumLines: 1).map(\.lines) == lines.map { [$0] })
    }

    @Test func oversizedUnicodeCueFitsWithExactlyOneOwnerPerPiece() {
        let text = String(repeating: "Cafe\u{301} sunrise ", count: 100)
        let windows = G.windows([G.Line(id: "0", start: 4, text: text)], maximumCharacters: 256, maximumLines: 2)
        let owned = windows.flatMap { window in window.lines.filter { window.ownedIDs.contains($0.id) } }
        #expect(owned.map(\.text).joined() == text)
        #expect(windows.allSatisfy { $0.lines.count <= 2 && $0.lines.map(\.text).joined().count <= 256 })
    }
}
