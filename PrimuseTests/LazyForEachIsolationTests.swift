import Foundation
import XCTest

/// SwiftUI 会在别的线程取 `ForEach` 的元素。交给 `ForEach` 的惰性 map,闭包写在视图里就被推断成主线程隔离,
/// 取元素时隔离检查当场 trap(iOS 歌词页 PM-EQ2KCC)。扫一遍源码:惰性 map 交给 `ForEach` 的,闭包都要带 `@Sendable`。
final class LazyForEachIsolationTests: XCTestCase {
    func testLazyMapsHandedToForEachAreSendable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Primuse").path) else {
            throw XCTSkip("The app sources are not next to the tests")
        }
        var checked: [String] = []
        var offenders: [String] = []
        for folder in ["Primuse", "PrimuseTV"] {
            guard let files = FileManager.default.enumerator(
                at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil
            ) else { continue }
            for case let url as URL in files where url.pathExtension == "swift" {
                let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
                for (index, line) in lines.enumerated() {
                    guard let closure = Self.lazyMapClosure(in: line) else { continue }
                    let handedInline = line.contains("ForEach(")
                    let handedLater = Self.boundName(line).map { name in
                        lines[(index + 1)..<min(lines.count, index + 40)].contains { $0.contains("ForEach(\(name)") }
                    } ?? false
                    guard handedInline || handedLater else { continue }
                    let site = "\(url.lastPathComponent):\(index + 1)"
                    checked.append(site)
                    if !closure.hasPrefix("@Sendable") { offenders.append(site) }
                }
            }
        }
        // 歌词页(iOS)和迷你播放器歌词(Mac)这两处都得认出来,扫描才不是空转。
        XCTAssertTrue(checked.contains { $0.hasPrefix("NowPlayingView.swift:") }, "\(checked)")
        XCTAssertTrue(checked.contains { $0.hasPrefix("MacMiniPlayerView.swift:") }, "\(checked)")
        XCTAssertEqual(offenders, [], "A lazy map handed to ForEach needs a @Sendable closure")
    }

    /// `.lazy.map {` 之后的闭包开头;没有这种写法时 nil。
    private static func lazyMapClosure(in line: String) -> String? {
        for marker in [".lazy.map {", ".lazy.map({"] {
            if let range = line.range(of: marker) {
                return line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// `let name = ….lazy.map {` 里的 name。
    private static func boundName(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("let ") || trimmed.hasPrefix("var ") else { return nil }
        let rest = trimmed.dropFirst(4)
        let name = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        return name.isEmpty ? nil : String(name)
    }
}
