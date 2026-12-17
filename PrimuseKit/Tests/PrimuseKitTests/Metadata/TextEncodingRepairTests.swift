import Foundation
import Testing
@testable import PrimuseKit

/// 模拟真实的乱码过程: 标签里写的是 `wrote` 编码的字节, 读的人按 `read`
/// 解出来。测试用例因此不需要硬编码乱码字符串, 而是复现产生它的那一步。
private func mojibake(
    _ text: String,
    wrote: String.Encoding,
    read: String.Encoding
) -> String? {
    guard let bytes = text.data(using: wrote) else { return nil }
    return String(data: bytes, encoding: read)
}

// MARK: - 单字节误读 (旧实现已覆盖的方向, 防回归)

@Test func repairsSimplifiedChineseReadAsLatin1() throws {
    let original = "我的小船上"
    let broken = try #require(mojibake(original, wrote: TextEncodingRepair.gb18030, read: .isoLatin1))

    #expect(broken != original)
    #expect(TextEncodingRepair.repaired(broken) == original)
}

@Test func repairsUTF8ReadAsLatin1() throws {
    let original = "王样例"
    let broken = try #require(mojibake(original, wrote: .utf8, read: .isoLatin1))

    #expect(TextEncodingRepair.repaired(broken) == original)
}

// MARK: - 多字节互串 (Han -> Han, 旧实现完全无法检测)

@Test func repairsUTF8ReadAsGBK() throws {
    // 汉字数取偶数, 12 个 UTF-8 字节才能被 GBK 成对读完、不留落单字节。
    let original = "我的小船"
    let broken = try #require(mojibake(original, wrote: .utf8, read: TextEncodingRepair.gb18030))

    // 这类乱码一个扩展拉丁字符都没有 —— 旧的 A1-FF 计数器看不见它。
    #expect(broken.unicodeScalars.allSatisfy { !(0xA1...0xFF).contains($0.value) })
    #expect(broken != original)
    #expect(TextEncodingRepair.repaired(broken) == original)
}

@Test func repairsLongerUTF8ReadAsGBK() throws {
    let original = "海上明亮的灯塔"
    guard let broken = mojibake(original, wrote: .utf8, read: TextEncodingRepair.gb18030) else {
        // 奇数字节会留下落单尾字节, GBK 可能整串拒解 —— 那就不存在这种乱码。
        return
    }

    #expect(TextEncodingRepair.repaired(broken) == original)
}

// MARK: - CP1252 的 0x80-0x9F 区 (旧实现漏检整个区间)

@Test func repairsCP1252SmartQuoteMojibake() throws {
    let original = "Don\u{2019}t Stop Samplin\u{2019}"
    let broken = try #require(mojibake(original, wrote: .utf8, read: .windowsCP1252))

    // "â€™" 里只有 â 落在 A1-FF, 旧阈值(>=2)因此永远不触发。
    let extendedLatin = broken.unicodeScalars.filter { (0xA1...0xFF).contains($0.value) }.count
    #expect(extendedLatin >= 1)
    #expect(TextEncodingRepair.looksCorrupted(broken))
    #expect(TextEncodingRepair.repaired(broken) == original)
}

// MARK: - 日语 / 韩语

@Test func repairsJapaneseShiftJISReadAsLatin1() throws {
    let original = "空の色は"
    let broken = try #require(mojibake(original, wrote: .shiftJIS, read: .isoLatin1))

    #expect(TextEncodingRepair.repaired(broken) == original)
}

@Test func repairsKatakanaShiftJISReadAsLatin1() throws {
    let original = "オレンジ"
    let broken = try #require(mojibake(original, wrote: .shiftJIS, read: .isoLatin1))

    // 纯假名在旧的 isCJKScalar 里计数为 0, 正确解码会被判成"没有改善"。
    #expect(TextEncodingRepair.repaired(broken) == original)
}

@Test func repairsHalfwidthKatakanaShiftJISReadAsLatin1() throws {
    let original = "ｵﾚﾝｼﾞ"
    let broken = try #require(mojibake(original, wrote: .shiftJIS, read: .isoLatin1))

    #expect(TextEncodingRepair.repaired(broken) == original)
}

@Test func repairsKoreanEUCKRReadAsLatin1() throws {
    let original = "노래스타일"
    let broken = try #require(mojibake(original, wrote: TextEncodingRepair.eucKR, read: .isoLatin1))

    #expect(TextEncodingRepair.repaired(broken) == original)
}

// MARK: - 保守性: 合法文本不能被改写

@Test func leavesLegitimateWesternTextAlone() {
    for text in ["Renée Sample", "Mötorsample", "café", "Görna", "Prófur Rós", "Mylène Sample"] {
        #expect(TextEncodingRepair.repaired(text) == nil, "误改了 \(text)")
    }
}

@Test func leavesLegitimateWesternTextWithSeveralAccentsAlone() {
    let text = "Görna Guðprófsdóttir"

    #expect(TextEncodingRepair.looksCorrupted(text) == false)
    #expect(TextEncodingRepair.repaired(text) == nil)
}

@Test func leavesLegitimateCJKTextAlone() {
    for text in ["我的小船上", "空の色は", "노래스타일", "紙船夜航", "風に駆ける"] {
        #expect(TextEncodingRepair.repaired(text) == nil, "误改了 \(text)")
    }
}

@Test func leavesPlainASCIITextAlone() {
    for text in ["What??", "Don't Stop", "Track 01", "T.S.T."] {
        #expect(TextEncodingRepair.repaired(text) == nil, "误改了 \(text)")
    }
}

@Test func japaneseAndHongKongStandardKanjiAreNotTreatedAsMojibake() {
    // 説、駆、気、桜、図、鉄是日文新字体,啓、眞、羣、綫是港台写法,嘅、佢、啱、揾是粤语用字,
    // 髑髏、躑躅是日文生僻字:都不在 GB2312、Big5 里,但都是正经字,也找不到「读坏」的还原。
    for text in ["纸船也説愛", "風に駆ける", "天気の歌", "八重桜", "図書館", "鉄道", "啓示",
                 "眞的試過", "羣星", "綫上", "佢哋", "啱啱", "揾到", "嘅歌", "髑髏", "躑躅"] {
        #expect(TextEncodingRepair.looksCorrupted(text) == false, "误判了 \(text)")
        #expect(TextEncodingRepair.requiresRawByteVerification(text) == false, "误判了 \(text)")
        #expect(ServerCatalogMetadataInspectionPolicy.hasUsableTitle(text), "误判了 \(text)")
        #expect(TextEncodingRepair.repaired(text) == nil, "误改了 \(text)")
    }
}

@Test func gbkReadingOfUTF8StaysCorruptedWhenItsOddCharacterIsRareJapaneseKanji() {
    // 「向测」的 UTF-8 字节当 GBK 读成「鍚戞祴」:「戞」在 JIS 第二水准,不能因为日文里有就放过。
    #expect(TextEncodingRepair.looksCorrupted("鍚戞祴"))
}

@Test func misreadsWhoseOddCharactersAreRegionalStandardKanjiStillLookCorrupted() throws {
    // 读坏后冒出的字恰好也是港台、日韩字库里的字:靠「编回去再读得通」认出来。
    for (original, wrote, read) in [
        ("揾到", String.Encoding.utf8, TextEncodingRepair.gb18030),
        ("说画就画", .utf8, TextEncodingRepair.gb18030),
        ("海に一つだけの船", .shiftJIS, TextEncodingRepair.gb18030),
    ] {
        let broken = try #require(mojibake(original, wrote: wrote, read: read))
        #expect(broken != original)
        #expect(TextEncodingRepair.looksCorrupted(broken), "漏判了 \(broken)(\(original))")
    }
}

@Test func privateUseLeftoversNextToHanStillLookCorrupted() {
    // UTF-8 的「海岸之外」被当 GB18030 读出来时,末尾残片落在私用区。
    #expect(TextEncodingRepair.looksCorrupted("娴峰哺涔嬪\u{E63B}"))
    #expect(TextEncodingRepair.looksCorrupted("Track \u{E000}") == false)
}

// MARK: - UTF-16 字节序颠倒

@Test func repairsByteSwappedUTF16WithReversedBOM() {
    let broken = byteSwappedUTF16("Sample Inferno")

    #expect(broken.hasPrefix("\u{FFFE}"))
    #expect(TextEncodingRepair.looksCorrupted(broken))
    #expect(TextEncodingRepair.repaired(broken) == "Sample Inferno")
}

@Test func repairsByteSwappedUTF16AcrossScriptsAndSurrogatePairs() {
    for original in ["白瓷杯", "노래스타일", "空の色は", "Music 🎵"] {
        let broken = byteSwappedUTF16(original)
        #expect(TextEncodingRepair.repaired(broken) == original)
    }
}

@Test func rejectsMalformedByteSwappedUTF16Payload() {
    // After swapping, 0xD800 is an unmatched high surrogate. The strict
    // UTF-16 round trip must reject it instead of returning U+FFFD.
    let malformed = String(decoding: [UInt16(0xFFFE), UInt16(0x00D8)], as: UTF16.self)
    #expect(TextEncodingRepair.looksCorrupted(malformed))
    #expect(TextEncodingRepair.repaired(malformed) == nil)
}

// MARK: - 不可恢复字符

@Test func partiallyRestoresOnlyStructurallyIncompleteUTF8Tails() throws {
    let prefix = Data("纸船的情".utf8)
    for tail: [UInt8] in [[0xC2], [0xE6, 0xAD], [0xE0, 0xA0], [0xED, 0x9F],
                          [0xF0, 0x90], [0xF4, 0x8F, 0xBF]] {
        let mojibake = try #require(String(data: prefix + Data(tail), encoding: .isoLatin1))
        #expect(TextEncodingRepair.partiallyRepairedUTF8(mojibake) == "纸船的情\u{FFFD}")
    }
}

@Test func rejectsInvalidUTF8AndPreservesCompleteTextDuringPartialRepair() throws {
    let prefix = Data("纸船的情".utf8)
    for tail: [UInt8] in [[0x80], [0xC0], [0xC1], [0xE0, 0x80], [0xED, 0xA0],
                          [0xF0, 0x80], [0xF4, 0x90], [0xF5, 0x80], [0xE6, 0xAD, 0x8C]] {
        let mojibake = try #require(String(data: prefix + Data(tail), encoding: .isoLatin1))
        #expect(TextEncodingRepair.partiallyRepairedUTF8(mojibake) == nil)
    }
    let middleDamage = try #require(String(
        data: Data([0xFF]) + prefix + Data([0xE6, 0xAD]), encoding: .isoLatin1
    ))
    #expect(TextEncodingRepair.partiallyRepairedUTF8(middleDamage) == nil)
    for text in ["纸船的情歌", "紙船夜航", "龘歌", "Görna", "Music 🎵", "纸船的情\u{FFFD}"] {
        #expect(TextEncodingRepair.partiallyRepairedUTF8(text) == nil)
    }
}

@Test func detectsUnrecoverableReplacementAcrossScripts() {
    #expect(TextEncodingRepair.hasUnrecoverableReplacement(in: "对面\u{FFFD}"))
    #expect(TextEncodingRepair.hasUnrecoverableReplacement(in: "对面??"))
    // 假名/谚文也要算 CJK, 否则日韩标题的 "??" 不会触发文件名兜底。
    #expect(TextEncodingRepair.hasUnrecoverableReplacement(in: "オレンジ??"))
    #expect(TextEncodingRepair.hasUnrecoverableReplacement(in: "강남??"))
    #expect(TextEncodingRepair.hasUnrecoverableReplacement(in: "What??") == false)
}

// MARK: - ID3 帧解码

@Test func decodesID3FrameWithMisdeclaredGBKEncoding() throws {
    // 老工具常把 GBK 字节写进帧里, 却把编码字节留成 0 (标准里是 ISO-8859-1)。
    let original = "小船"
    let payload = try #require(original.data(using: TextEncodingRepair.gb18030))

    #expect(TextEncodingRepair.decodeID3Text(payload, encodingByte: 0) == original)
}

@Test func decodesID3FrameWithMisdeclaredShiftJISEncoding() throws {
    let original = "眠れる海辺のテーマ"
    let payload = try #require(original.data(using: .shiftJIS))

    #expect(TextEncodingRepair.decodeID3Text(payload, encodingByte: 0) == original)
}

@Test func decodesID3FrameWithLegitimateLatin1Text() throws {
    for original in ["Görna", "Mylène Sample", "François"] {
        let payload = try #require(original.data(using: .isoLatin1))
        #expect(TextEncodingRepair.decodeID3Text(payload, encodingByte: 0) == original)
    }
}

@Test func decodesID3FrameWithCP1252Punctuation() throws {
    let original = "Don’t Stop"
    let payload = try #require(original.data(using: .windowsCP1252))

    #expect(TextEncodingRepair.decodeID3Text(payload, encodingByte: 0) == original)
}

@Test func bestDecodingPrefersStructurallyValidUTF8() throws {
    let original = "Görna Guðprófsdóttir"
    let payload = try #require(original.data(using: .utf8))

    #expect(
        TextEncodingRepair.bestDecoding(
            of: payload,
            encodings: TextEncodingRepair.legacyTextEncodings
        ) == original
    )
}

@Test func decodesID3FrameWithCorrectUTF8Declaration() throws {
    let original = "小纸船"
    let payload = try #require(original.data(using: .utf8))

    #expect(TextEncodingRepair.decodeID3Text(payload, encodingByte: 3) == original)
}

@Test func decodesID3FrameWithUTF16Declaration() throws {
    let original = "白瓷杯"
    let payload = try #require(original.data(using: .utf16))

    #expect(TextEncodingRepair.decodeID3Text(payload, encodingByte: 1) == original)
}

@Test func rejectsID3FrameWithUnknownEncodingByte() {
    #expect(TextEncodingRepair.decodeID3Text(Data([0x41, 0x42]), encodingByte: 9) == nil)
}

@Test func rewriteEncodingUsesOwnedLosslessConversion() {
    let cases: [(String, String.Encoding, [UInt8])] = [
        ("Görna", .isoLatin1, [0x47, 0xF6, 0x72, 0x6E, 0x61]),
        ("Don’t", .windowsCP1252, [0x44, 0x6F, 0x6E, 0x92, 0x74]),
        ("小船", TextEncodingRepair.gb18030, [0xD0, 0xA1, 0xB4, 0xAC]),
        ("測試", TextEncodingRepair.big5, [0xB4, 0xFA, 0xB8, 0xD5]),
        ("空の色", .shiftJIS, [0x8B, 0xF3, 0x82, 0xCC, 0x90, 0x46]),
        ("강남", TextEncodingRepair.eucKR, [0xB0, 0xAD, 0xB3, 0xB2]),
    ]

    for (text, encoding, expected) in cases {
        #expect(TextEncodingRepair.losslessEncodedData(text, using: encoding) == Data(expected))
    }
    #expect(TextEncodingRepair.losslessEncodedData("€", using: .isoLatin1) == nil)
}

@Test func parsesRewriteFramesDuringConcurrentCancellation() async {
    // The isolated iOS reproduction uses an encoding-3 TALB frame and an
    // encoding-1 TCOM frame. Keep the real media heads outside the repository;
    // these small synthetic frames preserve both decoder/rewrite routes.
    let mojibake = "Donâ€™t Stop Samplinâ€™"
    let repaired = "Don’t Stop Samplin’"
    let utf8Frame = id3v24TextTag(
        id: "TALB",
        encodingByte: 3,
        payload: Data(mojibake.utf8)
    )
    let utf16Frame = id3v24TextTag(
        id: "TCOM",
        encodingByte: 1,
        payload: utf16LEData(mojibake)
    )
    let gb18030Frame = id3v24TextTag(
        id: "TIT2",
        encodingByte: 0,
        payload: Data([0xD6, 0xD0, 0xCE, 0xC4])
    )
    let big5Frame = id3v24TextTag(
        id: "TPE1",
        encodingByte: 0,
        payload: Data([0xB4, 0xFA, 0xB8, 0xD5])
    )
    let latin1Frame = id3v24TextTag(
        id: "TALB",
        encodingByte: 0,
        payload: Data([0x47, 0xF6, 0x72, 0x6E, 0x61])
    )
    let inputs = [utf8Frame, utf16Frame, gb18030Frame, big5Frame, latin1Frame]
    #expect(ID3TextMetadataParser.parse(utf8Frame)?.albumTitle == repaired)

    for _ in 0..<50 {
        let completedCount = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for worker in 0..<32 {
                group.addTask {
                    let parserTask = Task {
                        _ = ID3TextMetadataParser.parse(inputs[worker % inputs.count])
                        return 1
                    }
                    if worker.isMultiple(of: 3) {
                        parserTask.cancel()
                    }
                    return await parserTask.value
                }
            }

            var count = 0
            for await parsed in group {
                count += parsed
            }
            return count
        }
        #expect(completedCount == 32)
    }
}

private func id3v24TextTag(id: String, encodingByte: UInt8, payload: Data) -> Data {
    let frameSize = payload.count + 1
    let tagSize = 10 + frameSize
    var tag = Data([
        0x49, 0x44, 0x33, 0x04, 0x00, 0x00,
        UInt8((tagSize >> 21) & 0x7F), UInt8((tagSize >> 14) & 0x7F),
        UInt8((tagSize >> 7) & 0x7F), UInt8(tagSize & 0x7F),
    ])
    tag.append(contentsOf: id.utf8)
    tag.append(contentsOf: [
        UInt8((frameSize >> 21) & 0x7F), UInt8((frameSize >> 14) & 0x7F),
        UInt8((frameSize >> 7) & 0x7F), UInt8(frameSize & 0x7F),
        0x00, 0x00, encodingByte,
    ])
    tag.append(payload)
    return tag
}

private func utf16LEData(_ text: String) -> Data {
    var data = Data([0xFF, 0xFE])
    for codeUnit in text.utf16 {
        data.append(UInt8(truncatingIfNeeded: codeUnit))
        data.append(UInt8(truncatingIfNeeded: codeUnit >> 8))
    }
    return data
}

private func byteSwappedUTF16(_ text: String) -> String {
    let units = [UInt16(0xFEFF)] + Array(text.utf16)
    return String(decoding: units.map(\.byteSwapped), as: UTF16.self)
}

// MARK: - 打分

@Test func scoresCommonHanAboveRareHan() throws {
    // "Han -> Han" 乱码的特征是生僻字扎堆; 常用字应当得分明显更高。
    let clean = "我的小船"
    let garbled = try #require(mojibake(clean, wrote: .utf8, read: TextEncodingRepair.gb18030))

    #expect(TextEncodingRepair.plausibility(clean) > TextEncodingRepair.plausibility(garbled))
    #expect(TextEncodingRepair.looksCorrupted(clean) == false)
    #expect(TextEncodingRepair.looksCorrupted(garbled))
}

// MARK: - 手动修正

@Test func offersManualFixForGarbledFields() throws {
    let title = try #require(mojibake("小船", wrote: TextEncodingRepair.gb18030, read: .isoLatin1))
    let artist = try #require(mojibake("林小测", wrote: TextEncodingRepair.gb18030, read: .isoLatin1))

    let fixes = TextEncodingRepair.availableFixes(for: [title, artist, "", ""])
    let winner = try #require(fixes.first)

    // 整批应用: 选一次, 每个字段一起改。
    #expect(winner.fields[0] == "小船")
    #expect(winner.fields[1] == "林小测")
    // 空字段原样返回, 字段数与输入对齐, 调用方可以按位置回填。
    #expect(winner.fields.count == 4)
    #expect(winner.fields[2].isEmpty)
    #expect(winner.label.contains("Latin-1"))
}

@Test func ranksBetterManualFixesFirst() throws {
    let garbled = try #require(mojibake("海上明亮的灯塔", wrote: TextEncodingRepair.gb18030, read: .isoLatin1))
    let fixes = TextEncodingRepair.availableFixes(for: [garbled])

    #expect(fixes.count >= 2, "应当列出多套方案供人工比较")
    // 排序是降序的, 正确那套排第一。
    #expect(fixes.first?.fields[0] == "海上明亮的灯塔")
    for (earlier, later) in zip(fixes, fixes.dropFirst()) {
        #expect(earlier.scoreDelta >= later.scoreDelta)
    }
}

@Test func manualFixesAreDistinctAndNonEmpty() throws {
    let garbled = try #require(mojibake("纸船夜航", wrote: TextEncodingRepair.gb18030, read: .isoLatin1))
    let fixes = TextEncodingRepair.availableFixes(for: [garbled])

    #expect(Set(fixes.map(\.id)).count == fixes.count, "id 必须唯一, 否则 ForEach 会错乱")
    #expect(fixes.allSatisfy { $0.fields != [garbled] }, "没有变化的方案不该列出来")
}

@Test func offersNoManualFixForEmptyInput() {
    #expect(TextEncodingRepair.availableFixes(for: []).isEmpty)
    #expect(TextEncodingRepair.availableFixes(for: ["", "  "]).isEmpty)
}

@Test func offersManualFixEvenWhenAutoRepairDeclines() throws {
    // 自动修复对 GBK<->Big5 要求很大分差, 多数情况下会放弃; 手动模式必须仍然
    // 把候选列出来 —— 这正是它存在的意义。
    let text = "測試歌曲"
    let fixes = TextEncodingRepair.availableFixes(for: [text])

    if TextEncodingRepair.repaired(text) == nil {
        #expect(!fixes.isEmpty, "自动放弃时手动仍应给出候选")
    }
}

// MARK: - 标签 / 文件名取舍

@Test func prefersFileNameOverGarbledTag() {
    // 用户实际遇到的场景: 列表显示乱码, 刮削搜索框(走文件名)却是正常的。
    #expect(
        MediaMetadataTextRepair.preferred(embedded: "对面??", fromFileName: "对面的纸船漂过来")
            == "对面的纸船漂过来"
    )
}

@Test func prefersCleanCloudFileNameWhenHeaderAlreadyLostBytes() {
    // Screenshot pattern: a replacement glyph is followed by Han-to-Han
    // mojibake. Once U+FFFD exists those bytes are gone; the independent API
    // filename is the only source that may replace it.
    let damagedHeader = "\u{FFFD}倀勬彿淇"
    #expect(TextEncodingRepair.hasUnrecoverableReplacement(in: damagedHeader))
    #expect(
        MediaMetadataTextRepair.preferred(
            embedded: damagedHeader,
            fromFileName: "林小测 - 某首歌"
        ) == "林小测 - 某首歌"
    )
}

@Test func repairsReversibleHeaderBeforeUsingFileNameFallback() throws {
    let original = "我的小船"
    let reversible = try #require(
        mojibake(original, wrote: .utf8, read: TextEncodingRepair.gb18030)
    )

    #expect(
        MediaMetadataTextRepair.preferred(
            embedded: reversible,
            fromFileName: "林小测 - 我的小船"
        ) == original
    )
}

@Test func doesNotInventTextWhenBothCloudSourcesLostBytes() {
    let damagedHeader = "\u{FFFD}倀勬"
    let damagedFileName = "歌曲\u{FFFD}"

    #expect(
        MediaMetadataTextRepair.preferred(
            embedded: damagedHeader,
            fromFileName: damagedFileName
        ) == damagedHeader
    )
}

@Test func prefersTagWhenTagIsClean() {
    // 标签好使就用标签 —— 它比文件名精确(文件名常带音质/厂牌等噪音)。
    #expect(
        MediaMetadataTextRepair.preferred(embedded: "某首歌", fromFileName: "林小测 - 某首歌")
            == "某首歌"
    )
}

@Test func keepsGarbledTagWhenFileNameIsAlsoGarbled() {
    // 两边都坏时保留标签原文: 至少让用户看见, 也还能用手动编码修正去救。
    #expect(
        MediaMetadataTextRepair.preferred(embedded: "对面??", fromFileName: "纸船??")
            == "对面??"
    )
}

@Test func fallsBackToFileNameWhenTagMissing() {
    #expect(MediaMetadataTextRepair.preferred(embedded: nil, fromFileName: "某首歌") == "某首歌")
    #expect(MediaMetadataTextRepair.preferred(embedded: "   ", fromFileName: "某首歌") == "某首歌")
    #expect(MediaMetadataTextRepair.preferred(embedded: "某首歌", fromFileName: nil) == "某首歌")
    #expect(MediaMetadataTextRepair.preferred(embedded: nil, fromFileName: nil) == nil)
}

// MARK: - 旁挂文本文件(歌词)的解码

@Suite("Sidecar text file decoding")
struct SidecarTextFileDecodingTests {
    private let lyrics = """
    [ti:纸船]
    [00:12.30]河边的小纸船
    [00:15.80]从清晨那时就漂着
    [00:19.20]晚风里的旧秋千
    """

    @Test("UTF-8 with and without BOM")
    func utf8() throws {
        let plain = try #require(TextEncodingRepair.decodeTextFile(Data(lyrics.utf8)))
        #expect(plain.text == lyrics)
        #expect(plain.encodingName == "UTF-8")
        let bom = try #require(TextEncodingRepair.decodeTextFile(Data([0xEF, 0xBB, 0xBF]) + Data(lyrics.utf8)))
        #expect(bom.text == lyrics)
    }

    @Test("A read cut in the middle of a multi-byte character is still UTF-8")
    func truncatedUTF8() throws {
        let bytes = Data(lyrics.utf8)
        let cut = bytes.prefix(bytes.count - 2)
        let decoded = try #require(TextEncodingRepair.decodeTextFile(cut))
        #expect(decoded.encoding == .utf8)
        #expect(lyrics.hasPrefix(decoded.text))
        #expect(decoded.text.count == lyrics.count - 1)
    }

    @Test("GBK, Big5 and Shift_JIS lyrics are no longer rejected or turned into Latin-1 mojibake")
    func legacyCJK() throws {
        let gbk = try #require(lyrics.data(using: TextEncodingRepair.gb18030))
        let decodedGBK = try #require(TextEncodingRepair.decodeTextFile(gbk))
        #expect(decodedGBK.text == lyrics)
        #expect(decodedGBK.encodingName == "GBK")

        let traditional = "[00:12.30]河邊的小紙船\n[00:15.80]從清晨那時就漂著"
        let big5 = try #require(traditional.data(using: TextEncodingRepair.big5))
        #expect(TextEncodingRepair.decodeTextFile(big5)?.text == traditional)

        let japanese = "[00:10.00]ためし ためし\n[00:14.00]ゆうべの空は"
        let sjis = try #require(japanese.data(using: .shiftJIS))
        #expect(TextEncodingRepair.decodeTextFile(sjis)?.text == japanese)
    }

    @Test("UTF-16 is recognised with or without a BOM")
    func utf16() throws {
        let little = try #require(lyrics.data(using: .utf16LittleEndian))
        let decodedLittle = try #require(TextEncodingRepair.decodeTextFile(little))
        #expect(decodedLittle.text == lyrics)
        #expect(decodedLittle.encodingName == "UTF-16LE")

        let big = try #require(lyrics.data(using: .utf16BigEndian))
        #expect(TextEncodingRepair.decodeTextFile(big)?.text == lyrics)

        let marked = Data([0xFF, 0xFE]) + little
        #expect(TextEncodingRepair.decodeTextFile(marked)?.text == lyrics)
    }

    @Test("Western text in Latin-1 keeps its accents")
    func latin1() throws {
        let text = "[00:01.00]Mylène Sample — Rêverie dorée"
        let data = try #require(text.data(using: .isoLatin1, allowLossyConversion: true))
        let decoded = try #require(TextEncodingRepair.decodeTextFile(data))
        #expect(decoded.text.contains("Mylène"))
    }

    @Test("Empty input decodes to nothing")
    func empty() {
        #expect(TextEncodingRepair.decodeTextFile(Data()) == nil)
    }
}

@Suite("Media bytes are not lyrics (#304)")
struct MediaFileSignatureTests {
    /// 一段 M4A 文件的开头:`ftyp` 盒子、`moov`、`mvhd`。
    private static let m4aHead: Data = {
        var bytes: [UInt8] = [0x00, 0x00, 0x00, 0x20]
        bytes += Array("ftypM4A ".utf8) + [0x00, 0x00, 0x02, 0x00] + Array("M4A isomiso2".utf8)
        bytes += [0x00, 0x01, 0xC5, 0x10] + Array("moov".utf8) + [0x00, 0x00, 0x00, 0x6C] + Array("mvhd".utf8)
        bytes += [0x0A, 0xE8, 0xD8, 0xCB, 0x40, 0x0A] + Array("trak\\tkhd".utf8)
        return Data(bytes)
    }()

    @Test("Audio container heads are refused as text files")
    func refusesMediaHeads() {
        #expect(MediaFileSignature.matches(Self.m4aHead))
        #expect(TextEncodingRepair.decodeTextFile(Self.m4aHead) == nil)
        let id3 = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x1F, 0x76]) + Data(count: 32)
        #expect(TextEncodingRepair.decodeTextFile(id3) == nil)
        let mpegFrame = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(count: 32)
        #expect(MediaFileSignature.matches(mpegFrame))
        let adts = Data([0xFF, 0xF1, 0x50, 0x80]) + Data(count: 32)
        #expect(MediaFileSignature.matches(adts))
        for magic in ["fLaC", "OggS"] {
            #expect(MediaFileSignature.matches(Data(magic.utf8) + Data(count: 16)))
        }
    }

    @Test("Ordinary lyric files still decode")
    func keepsLyrics() throws {
        let lrc = Data("[00:01.00]ftyp 不是开头\n[00:02.00]ID3 也不是".utf8)
        #expect(!MediaFileSignature.matches(lrc))
        #expect(TextEncodingRepair.decodeTextFile(lrc)?.text.hasPrefix("[00:01.00]") == true)
        let gbk = try #require("[00:01.00]我的小船上".data(using: TextEncodingRepair.gb18030))
        #expect(TextEncodingRepair.decodeTextFile(gbk)?.text == "[00:01.00]我的小船上")
        let utf16 = try #require("\u{FEFF}[00:01.00]hello".data(using: .utf16LittleEndian))
        #expect(TextEncodingRepair.decodeTextFile(utf16)?.text == "[00:01.00]hello")
    }

    @Test("A cached document decoded from an M4A head is recognised")
    func recognisesDecodedHeads() {
        let latin1 = String(decoding: Self.m4aHead.filter { $0 != 0 }, as: UTF8.self)
        #expect(MediaFileSignature.matchesDecodedText(latin1))
        #expect(MediaFileSignature.matchesDecodedText(" ftypM4A M4A isomiso2Åmoovlmvhd"))
        #expect(MediaFileSignature.matchesDecodedText("$ftypM4B M4B mp42isom"))
        #expect(MediaFileSignature.matchesDecodedText("ID3\u{03}\u{1F}v TIT2"))
        #expect(!MediaFileSignature.matchesDecodedText("第一回 河边纸船夜访"))
        #expect(!MediaFileSignature.matchesDecodedText("ID3 was the tag format of the day"))
        #expect(!MediaFileSignature.matchesDecodedText("I wrote ftyp on the board"))
    }
}

@Suite("Lyrics documents a server read as Latin-1 / Windows-1252")
struct LyricsDocumentMojibakeRepairTests {
    private let simplified = "[00:01.00]晚风吹过旧街口\n[00:05.00]路灯照亮你回头\n[00:09.00]说好明天一起走"
    private let traditional = "[00:01.00]晚風吹過舊街口\n[00:05.00]路燈照亮你回頭\n[00:09.00]說好明天一起走"

    @Test("GBK and Big5 documents read as Latin-1 come back byte for byte")
    func wholeDocument() throws {
        let gbk = try #require(mojibake(simplified, wrote: TextEncodingRepair.gb18030, read: .isoLatin1))
        #expect(TextEncodingRepair.repairedLyricsDocument(gbk) == simplified)
        let big5 = try #require(mojibake(traditional, wrote: TextEncodingRepair.big5, read: .isoLatin1))
        #expect(TextEncodingRepair.repairedLyricsDocument(big5) == traditional)
        let cp1252 = try #require(mojibake(simplified, wrote: TextEncodingRepair.gb18030, read: .windowsCP1252))
        #expect(TextEncodingRepair.repairedLyricsDocument(cp1252) == simplified)
    }

    @Test("Only the lines that were misread are rewritten")
    func mixedDocument() throws {
        // 服务端逐行兜底时, 本来是 UTF-8 的行原样交出, 只有非 UTF-8 的行按 1252 解。
        let misread = try #require(
            mojibake("[00:05.00]路灯照亮你回头", wrote: TextEncodingRepair.gb18030, read: .windowsCP1252)
        )
        let document = "[00:01.00]晚风吹过旧街口\n\(misread)\n[00:09.00]说好明天一起走"
        #expect(TextEncodingRepair.repairedLyricsDocument(document) == simplified)
    }

    @Test("Clean lyrics, accented Western lyrics included, are left alone")
    func cleanDocuments() {
        #expect(TextEncodingRepair.repairedLyricsDocument(simplified) == nil)
        let french = "[00:01.00]Déjà vu, je t'ai aimée\n[00:05.00]Où es-tu à présent"
        #expect(TextEncodingRepair.repairedLyricsDocument(french) == nil)
    }
}
