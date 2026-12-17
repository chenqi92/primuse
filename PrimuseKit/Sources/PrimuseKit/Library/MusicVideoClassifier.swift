import Foundation

/// 一支 MV 手里的全部依据。
struct MusicVideoEvidence: Equatable, Sendable {
    /// 这支 MV 自己的流派标签。
    var tag = MusicGenreMeaning.none
    /// 标签是用户在 App 里改过的:写的是什么就是什么,不再让位给别的依据。
    var isUserEdited = false
    /// 文件名里写明的字样。
    var note = MusicGenreMeaning.none
    /// 曲库里的同一首歌(几份拷贝,库内顺序)。
    var sameSongs: [MusicGenreMeaning] = []
    /// 这位艺人在曲库里的概况。
    var artist: MusicVideoArtistProfile?
    /// 所在的文件夹,近的在前。
    var folders: [MusicGenreMeaning] = []
    /// 去掉附注之后的歌名与艺人。
    var text = ""
}

/// 曲库里一位艺人的歌是什么曲风、写的是哪种文字。
struct MusicVideoArtistProfile: Equatable, Sendable {
    private var styleCounts: [MusicVideoStyle: Int] = [:]
    private var regionCounts: [MusicVideoRegion: Int] = [:]
    /// 标了具体曲风的歌、只标了「华语流行」「K-Pop」这类的歌、标了地区的歌各有几首。
    private var specificCount = 0
    private var regionalPopCount = 0
    private var regionCount = 0
    private var titleCount = 0
    private var kanaTitleCount = 0
    private var hangulTitleCount = 0
    private var hanTitleCount = 0
    private var westernTitleCount = 0
    /// 写了流派却一个也认不出的歌有几首。
    private(set) var unreadGenreCount = 0

    var hasReadGenres: Bool { specificCount + regionalPopCount > 0 }
    /// 曲库里除了没写流派的独立 MV,还有没有他的东西。
    var isKnown: Bool { titleCount > 0 || hasReadGenres || regionCount > 0 }

    /// 同一位艺人的另一种写法:并在一起算。
    mutating func merge(_ other: MusicVideoArtistProfile) {
        styleCounts.merge(other.styleCounts, uniquingKeysWith: +)
        regionCounts.merge(other.regionCounts, uniquingKeysWith: +)
        specificCount += other.specificCount
        regionalPopCount += other.regionalPopCount
        regionCount += other.regionCount
        addTitles(
            other.titleCount, kana: other.kanaTitleCount, hangul: other.hangulTitleCount,
            han: other.hanTitleCount, western: other.westernTitleCount
        )
        unreadGenreCount += other.unreadGenreCount
    }

    mutating func add(_ meaning: MusicGenreMeaning, count: Int) {
        if meaning.isRegionalPop {
            regionalPopCount += count
        } else if !meaning.styles.isEmpty {
            specificCount += count
            for style in meaning.styles { styleCounts[style, default: 0] += count }
        }
        if let region = meaning.region {
            regionCount += count
            regionCounts[region, default: 0] += count
        }
    }

    mutating func addUnreadGenre(count: Int) { unreadGenreCount += count }

    mutating func addTitles(_ count: Int, kana: Int, hangul: Int, han: Int, western: Int) {
        titleCount += count
        kanaTitleCount += kana
        hangulTitleCount += hangul
        hanTitleCount += han
        westernTitleCount += western
    }

    /// 这位艺人的主要曲风:标了曲风的歌多半说得具体,而且说得具体的里至少一半是它 —— 一百首「华语流行」里夹着几首
    /// 「摇滚」、两首歌里有一首说唱,都说明不了什么。原声、轻音乐、儿歌、宗教这几档说的多半是用途,唱过几首影视歌的
    /// 歌手不是影视歌手,要占到全部的一半以上。
    var styles: [MusicVideoStyle] {
        let total = specificCount + regionalPopCount
        guard total > 0 else { return [] }
        if specificCount * 2 > total {
            let main = MusicVideoStyle.allCases.filter { style in
                let count = styleCounts[style] ?? 0
                guard count * 2 >= specificCount, count > 0 else { return false }
                return Self.usageStyles.contains(style) ? count * 2 > total : true
            }
            if !main.isEmpty { return main }
        }
        let pop = (styleCounts[.pop] ?? 0) + regionalPopCount
        return pop * 2 >= total ? [.pop] : []
    }

    private static let usageStyles: Set<MusicVideoStyle> = [.soundtrack, .easyListening, .children, .religious]

    /// 这位艺人的歌是哪儿的:先看流派标签里写的地区,六成以上一致才算;标签里都没写时看歌名的文字。
    var region: MusicVideoRegion? {
        if regionCount > 0 {
            let chinese = (regionCounts[.chinese] ?? 0) + (regionCounts[.cantonese] ?? 0)
            if chinese * 5 >= regionCount * 3 {
                return (regionCounts[.cantonese] ?? 0) * 5 >= chinese * 4 ? .cantonese : .chinese
            }
            return MusicVideoRegion.allCases.first { (regionCounts[$0] ?? 0) * 5 >= regionCount * 3 }
        }
        guard titleCount > 0 else { return nil }
        if hangulTitleCount * 5 >= titleCount { return .korean }
        if kanaTitleCount * 10 >= titleCount * 3 { return .japanese }
        if hanTitleCount * 2 >= titleCount { return .chinese }
        // 歌名全是西文字母:有三首以上才算欧美,一两首英文歌名说明不了什么。
        if titleCount >= 3, westernTitleCount * 20 >= titleCount * 19 { return .western }
        return nil
    }
}

/// 按可信程度挨个看依据,取到为止;都没有就不归类,不硬猜。
///
/// 曲风:自己的标签 → 文件名里写明的 → 曲库里同一首歌的 → 艺人的主要曲风 → 文件夹名。「华语流行」「K-Pop」
/// 只说清了地区,文件名、艺人、文件夹的「流行」又太笼统,都先记着:后面有更具体的就用后面的,没有再算流行。
/// 地区:文件名里写明的语种 → 自己的标签 → 同一首歌 → 艺人 → 文件夹 → 歌名用的文字。
enum MusicVideoClassifier {
    static func classify(_ evidence: MusicVideoEvidence) -> MusicVideoClassification {
        let (styles, styleEvidence) = styles(evidence)
        let (region, regionEvidence) = region(evidence)
        return MusicVideoClassification(
            styles: styles, styleEvidence: styleEvidence, region: region, regionEvidence: regionEvidence
        )
    }

    /// 自己的标签已经把曲风、地区都说清楚了:不用再去曲库里找依据。
    static func isSettled(tag: MusicGenreMeaning, isUserEdited: Bool) -> Bool {
        !tag.styles.isEmpty && tag.region != nil && (isUserEdited || !tag.isRegionalPop)
    }

    private static func styles(_ evidence: MusicVideoEvidence) -> ([MusicVideoStyle], MusicVideoClassification.Evidence?) {
        if evidence.isUserEdited, !evidence.tag.styles.isEmpty { return (evidence.tag.styles, .tag) }
        var fallback: MusicVideoClassification.Evidence?
        func specific(_ meaning: MusicGenreMeaning, _ source: MusicVideoClassification.Evidence) -> [MusicVideoStyle]? {
            if meaning.isRegionalPop { fallback = fallback ?? source }
            return meaning.specificStyles.isEmpty ? nil : meaning.specificStyles
        }
        if let styles = specific(evidence.tag, .tag) { return (styles, .tag) }
        // KTV 那种「歌名-艺人-国语-流行」几乎每支都写流行。
        if evidence.note.styles == [.pop] {
            fallback = fallback ?? .fileName
        } else if let styles = specific(evidence.note, .fileName) {
            return (styles, .fileName)
        }
        for song in evidence.sameSongs {
            if let styles = specific(song, .sameSong) { return (styles, .sameSong) }
        }
        if let styles = evidence.artist?.styles, !styles.isEmpty {
            if styles != [.pop] { return (styles, .artist) }
            fallback = fallback ?? .artist
        }
        for folder in evidence.folders where !folder.styles.isEmpty {
            if folder.styles != [.pop] { return (folder.styles, .folder) }
            fallback = fallback ?? .folder
            break
        }
        return fallback.map { ([.pop], $0) } ?? ([], nil)
    }

    private static func region(_ evidence: MusicVideoEvidence) -> (MusicVideoRegion?, MusicVideoClassification.Evidence?) {
        // 「国语」「粤语」写在文件名里说的就是这一支;标签常是照着专辑或艺人填的。
        if let region = evidence.note.region { return (region, .fileName) }
        if let region = evidence.tag.region { return (region, .tag) }
        if let region = evidence.sameSongs.lazy.compactMap(\.region).first { return (region, .sameSong) }
        if let region = evidence.artist?.region { return (region, .artist) }
        if let region = evidence.folders.lazy.compactMap(\.region).first { return (region, .folder) }
        if let region = scriptRegion(of: evidence.text) { return (region, .script) }
        return (nil, nil)
    }

    /// 歌名、艺人写的是哪种文字。假名是日本的、谚文是韩国的,汉字按华语算 —— 带日本才有的字形的,和「诺拉·示例」
    /// 这种译名除外。全是西文字母时说不准:K-Pop、华语乐队也常用英文名。
    static func scriptRegion(of text: String) -> MusicVideoRegion? {
        var hasHan = false
        var hasHangul = false
        var isTransliterated = false
        let scalars = Array(text.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            if "·•‧".unicodeScalars.contains(scalar), index > 0, index + 1 < scalars.count,
               MusicVideoScript.isHan(scalars[index - 1]), MusicVideoScript.isHan(scalars[index + 1]) { isTransliterated = true }
            // 「の」单独出现多半是中文歌名的装饰(「示例の歌」)。
            if MusicVideoScript.isKana(scalar), scalar != "の" { return .japanese }
            if japaneseOnlyHan.contains(scalar) { return .japanese }
            hasHangul = hasHangul || MusicVideoScript.isHangul(scalar)
            hasHan = hasHan || MusicVideoScript.isHan(scalar)
        }
        if hasHangul { return .korean }
        return isTransliterated ? .western : (hasHan ? .chinese : nil)
    }

    /// 只有日文这么写的汉字:简体、繁体都是别的字形。
    private static let japaneseOnlyHan = Set(
        "気桜沢辺駅円図広児歩悪圧囲栄営恵蛍県験顕権厳効鉱黒砕済剤雑蔵実釈縦渋獣粛処渉焼奨畳縄嬢譲醸粋瀬専戦銭潜繊禅捜挿騒臓続堕対帯滞択単団弾鋳庁徴聴鎮転伝稲闘徳読届悩脳拝売発髪抜払仏変舗豊満黙訳薬揺様謡頼覧両猟緑塁霊齢労録込峠働枠辻匂雫凪".unicodeScalars
    )
}
