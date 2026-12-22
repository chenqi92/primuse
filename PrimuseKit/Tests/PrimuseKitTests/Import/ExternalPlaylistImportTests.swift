import Foundation
import Testing
@testable import PrimuseKit

@Suite struct ExternalPlaylistLinkTests {
    private func playlist(_ text: String) -> ExternalPlaylistLink? {
        if case .playlist(let link) = ExternalPlaylistLink.detect(in: text) { return link }
        return nil
    }

    @Test func netEaseLinksAndShareText() {
        #expect(playlist("https://music.163.com/playlist?id=3778678&userid=1") == .init(platform: .netease, playlistID: "3778678"))
        #expect(playlist("https://music.163.com/#/playlist?id=19723756") == .init(platform: .netease, playlistID: "19723756"))
        #expect(playlist("https://y.music.163.com/m/playlist?id=123&uct2=x") == .init(platform: .netease, playlistID: "123"))
        #expect(playlist("分享Testbit创建的歌单「深夜」: https://music.163.com/playlist?id=42 (来自@网易云音乐)")
            == .init(platform: .netease, playlistID: "42"))
        // 单曲链接不是歌单。
        #expect(playlist("https://music.163.com/song?id=1973665667") == nil)
    }

    @Test func shortLinksAskForRedirect() {
        guard case .needsRedirect(let url, .netease) = ExternalPlaylistLink.detect(in: "看看这个 http://163cn.tv/zoIxm3") else {
            Issue.record("163cn.tv should need a redirect")
            return
        }
        #expect(url.absoluteString == "http://163cn.tv/zoIxm3")
        guard case .needsRedirect(_, .qqMusic) = ExternalPlaylistLink.detect(in: "https://c6.y.qq.com/base/fcgi-bin/u?__=AbCd") else {
            Issue.record("QQ short link should need a redirect")
            return
        }
    }

    @Test func qqMusicLinks() {
        #expect(playlist("https://y.qq.com/n/ryqq/playlist/8416213779") == .init(platform: .qqMusic, playlistID: "8416213779"))
        #expect(playlist("https://i.y.qq.com/n2/m/share/details/taoge.html?platform=11&appshare=iphone&hosteuin=abc&id=7256912512&ADTAG=wxfshare")
            == .init(platform: .qqMusic, playlistID: "7256912512"))
        #expect(playlist("https://y.qq.com/w/taoge.html?id=3602407677") == .init(platform: .qqMusic, playlistID: "3602407677"))
    }

    @Test func kuwoAndBodianLinks() {
        #expect(playlist("https://www.kuwo.cn/playlist_detail/3567349593") == .init(platform: .kuwo, playlistID: "3567349593"))
        #expect(playlist("https://m.kuwo.cn/newh5app/playlist_detail/3567349593?from=ip") == .init(platform: .kuwo, playlistID: "3567349593"))
        #expect(playlist("https://bodian.kuwo.cn/share/playlist?pid=99") == .init(platform: .bodian, playlistID: "99"))
        guard case .needsRedirect(_, .bodian) = ExternalPlaylistLink.detect(in: "https://bodian.kuwo.cn/s/xyz") else {
            Issue.record("an unrecognised bodian link should be followed")
            return
        }
    }

    @Test func kugouLinks() {
        #expect(playlist("https://www.kugou.com/yy/special/single/6914288.html") == .init(platform: .kugou, playlistID: "6914288"))
        #expect(playlist("https://m.kugou.com/plist/list/6914288?json=true") == .init(platform: .kugou, playlistID: "6914288"))
        let share = "https://m.kugou.com/share/zlist.html?listid=4&type=0&uid=44232344&global_collection_id=collection_3_44232344_4_0&sign=0883e935&chain=1ulezd0CTV2"
        let link = playlist("分享歌单 \(share)")
        #expect(link?.platform == .kugou)
        #expect(link?.playlistID == "collection_3_44232344_4_0")
        // 签名只对原样的整串参数有效。
        #expect(link?.parameters["shareQuery"] == "listid=4&type=0&uid=44232344&global_collection_id=collection_3_44232344_4_0&sign=0883e935&chain=1ulezd0CTV2")
        guard case .needsRedirect(_, .kugou) = ExternalPlaylistLink.detect(in: "https://t4.kugou.com/8IhBCd0wiV2") else {
            Issue.record("kugou short link should be followed")
            return
        }
    }

    @Test func miguSodaAppleSpotifyLinks() {
        #expect(playlist("https://music.migu.cn/v3/music/playlist/228114498") == .init(platform: .migu, playlistID: "228114498"))
        #expect(playlist("https://h5.nf.migu.cn/app/v4/p/share/playlist/index.html?id=179730639") == .init(platform: .migu, playlistID: "179730639"))
        #expect(playlist("https://m.music.migu.cn/v4/#/playlist?playlistId=213964542") == .init(platform: .migu, playlistID: "213964542"))
        #expect(playlist("https://music.douyin.com/qishui/share/playlist?playlist_id=7608993469403234344&sec_sharer_id=x") == .init(platform: .soda, playlistID: "7608993469403234344"))
        #expect(playlist("https://www.douyin.com/qishui/playlist/7461037960796833826") == .init(platform: .soda, playlistID: "7461037960796833826"))
        guard case .needsRedirect(_, .soda) = ExternalPlaylistLink.detect(in: "https://qishui.douyin.com/s/i9gReGfB/") else {
            Issue.record("soda short link should be followed")
            return
        }
        #expect(playlist("https://music.apple.com/cn/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb") == .init(platform: .appleMusic, playlistID: "pl.f4d106fed2bd41149aaacabb233eb5eb"))
        #expect(playlist("https://music.apple.com/us/playlist/mine/pl.u-a1b2c3?l=zh") == .init(platform: .appleMusic, playlistID: "pl.u-a1b2c3"))
        #expect(playlist("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc") == .init(platform: .spotify, playlistID: "37i9dQZF1DXcBWIGoYBM5M"))
        #expect(playlist("https://open.spotify.com/intl-ja/playlist/37i9dQZF1DXcBWIGoYBM5M") == .init(platform: .spotify, playlistID: "37i9dQZF1DXcBWIGoYBM5M"))
        #expect(playlist("https://open.spotify.com/album/37i9dQZF1DXcBWIGoYBM5M") == nil)
    }

    @Test func bodianCarriesItsSource() {
        #expect(playlist("https://h5app.kuwo.cn/m/bodian/collection.html?playlistId=2867496601&source=4") == .init(platform: .bodian, playlistID: "2867496601", parameters: ["source": "4"]))
        #expect(playlist("https://bodian.kuwo.cn/share/playlist?pid=99") == .init(platform: .bodian, playlistID: "99"))
        // 普通酷我链接不能被当成波点。
        #expect(playlist("https://www.kuwo.cn/playlist_detail/3567349593")?.platform == .kuwo)
    }

    @Test func xiamiIsDiscontinued() {
        #expect(ExternalPlaylistLink.detect(in: "https://www.xiami.com/collect/1234567") == .discontinued)
        #expect(ExternalPlaylistLink.detect(in: "http://h.xiami.com/collect_detail.html?id=1") == .discontinued)
    }

    @Test func severalLinksInOnePasteAreSplitInOrderAndDeduplicated() {
        let text = """
        分享Testbit创建的歌单「深夜」: https://music.163.com/playlist?id=42 (来自@网易云音乐)
        https://y.qq.com/n/ryqq/playlist/8416213779
        https://music.163.com/#/playlist?id=42
        某首歌 - 陈试声 https://example.com/not-a-playlist
        http://163cn.tv/zoIxm3
        http://163cn.tv/zoIxm3
        https://www.xiami.com/collect/1234567
        https://music.apple.com/cn/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb
        """
        #expect(ExternalPlaylistLink.playlistLinks(in: text) == [
            "https://music.163.com/playlist?id=42",
            "https://y.qq.com/n/ryqq/playlist/8416213779",
            "http://163cn.tv/zoIxm3",
            "https://www.xiami.com/collect/1234567",
            "https://music.apple.com/cn/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb",
        ])
        // 每一条单独交给读取时认出的仍是同一个歌单。
        for link in ExternalPlaylistLink.playlistLinks(in: text) {
            #expect(ExternalPlaylistLink.detect(in: link) != .none, "\(link)")
        }
    }

    @Test func linkSplittingKeepsDifferentNamespacesApart() {
        let text = """
        https://h5app.kuwo.cn/m/bodian/collection.html?playlistId=2867496601&source=4
        https://h5app.kuwo.cn/m/bodian/collection.html?playlistId=2867496601&source=5
        https://h5app.kuwo.cn/m/bodian/collection.html?playlistId=2867496601&source=4&from=share
        """
        #expect(ExternalPlaylistLink.playlistLinks(in: text).count == 2)
        // 同一个酷狗歌单分享两次，签名不同也只读一次。
        let kugou = """
        https://m.kugou.com/share/zlist.html?listid=4&type=0&uid=44232344&global_collection_id=collection_3_44232344_4_0&sign=0883e935&chain=1ulezd0CTV2
        https://m.kugou.com/share/zlist.html?listid=4&type=0&uid=44232344&global_collection_id=collection_3_44232344_4_0&sign=77aa0c11&chain=9xyzd0CTV2
        """
        #expect(ExternalPlaylistLink.playlistLinks(in: kugou).count == 1)
        #expect(ExternalPlaylistLink.playlistLinks(in: "某首歌 - 陈试声\n灯塔 - 陈试声").isEmpty)
        #expect(ExternalPlaylistLink.playlistLinks(in: "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc")
            == ["https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=abc"])
    }

    @Test func unrelatedTextIsNotALink() {
        #expect(ExternalPlaylistLink.detect(in: "某首歌 - 陈试声") == .none)
        #expect(ExternalPlaylistLink.detect(in: "https://example.com/playlist?id=1") == .none)
    }
}

@Suite struct ExternalPlaylistDecoderTests {
    @Test func netEaseDetailKeepsFullOrderAndKnownTracks() throws {
        let json = """
        {"code":200,"playlist":{"name":"热歌榜","trackIds":[{"id":1973665667},{"id":2},{"id":3}],
         "tracks":[{"name":"远湾灯","id":1973665667,"ar":[{"id":1,"name":"马试_Testbit"}],"al":{"name":"远湾灯"},"dt":295940}]}}
        """
        let decoded = try ExternalPlaylistDecoder.netEasePlaylist(Data(json.utf8))
        #expect(decoded.name == "热歌榜")
        #expect(decoded.trackIDs == ["1973665667", "2", "3"])
        let track = try #require(decoded.tracksByID["1973665667"])
        #expect(track.title == "远湾灯")
        #expect(track.artists == ["马试_Testbit"])
        #expect(track.album == "远湾灯")
        #expect(abs((track.duration ?? 0) - 295.94) < 0.001)
    }

    @Test func netEaseRefusalIsPrivate() {
        #expect(throws: ExternalPlaylistError.notFoundOrPrivate) {
            try ExternalPlaylistDecoder.netEasePlaylist(Data(#"{"code":401,"message":"无权限访问"}"#.utf8))
        }
        #expect(throws: ExternalPlaylistError.notFoundOrPrivate) {
            try ExternalPlaylistDecoder.netEasePlaylist(Data(#"{"code":200}"#.utf8))
        }
    }

    @Test func netEaseSongDetailAcceptsLegacyFields() throws {
        let json = """
        {"songs":[{"name":"远湾灯","id":1973665667,"artists":[{"name":"马试_Testbit"}],"album":{"name":"远湾灯"},"duration":295940}],"code":200}
        """
        let tracks = try ExternalPlaylistDecoder.netEaseSongDetails(Data(json.utf8))
        #expect(tracks["1973665667"]?.artists == ["马试_Testbit"])
        #expect(tracks["1973665667"]?.duration == 295.94)
    }

    @Test func qqPage() throws {
        let json = """
        {"code":0,"cdlist":[{"dissname":"AAA&amp;今日私享","total_song_num":30,"songlist":[
          {"songname":"試聽歌","songmid":"003GAuZN3pyhCR","songid":727900833,"albumname":"紙船Sample 影视原声带","interval":174,
           "singer":[{"name":"亿示_Sampleton"},{"name":"彭样例_Leo"}]}]}]}
        """
        let page = try ExternalPlaylistDecoder.qqPlaylistPage(Data(json.utf8))
        #expect(page.name == "AAA&今日私享")
        #expect(page.total == 30)
        #expect(page.tracks.first?.artists == ["亿示_Sampleton", "彭样例_Leo"])
        #expect(page.tracks.first?.duration == 174)
        #expect(page.tracks.first?.externalID == "003GAuZN3pyhCR")
    }

    @Test func qqEmptyBodyMeansMissing() {
        #expect(throws: ExternalPlaylistError.notFoundOrPrivate) {
            try ExternalPlaylistDecoder.qqPlaylistPage(Data())
        }
    }

    @Test func kuwoPageSplitsArtists() throws {
        let json = """
        {"result":"ok","title":"dump","total":3,"musiclist":[
          {"name":"潮声","artist":"OneSample&amp;某人","album":"潮声","duration":"261","id":"78489062","FSONGNAME":""}]}
        """
        let page = try ExternalPlaylistDecoder.kuwoPlaylistPage(Data(json.utf8))
        #expect(page.total == 3)
        #expect(page.tracks.first?.artists == ["OneSample", "某人"])
        #expect(page.tracks.first?.duration == 261)
    }

    @Test func bodianPage() throws {
        let json = """
        {"code":200,"msg":"success","data":{"total":177,"list":[
          {"id":226543302,"name":"最好的试听","album":"最好的试听","artist":"陈试声","artists":[{"id":336,"name":"陈试声"}],"duration":244},
          {"id":1,"name":"Song &amp; Dance","album":"","artist":"A&amp;B","duration":"200"}]}}
        """
        let page = try ExternalPlaylistDecoder.bodianPage(Data(json.utf8))
        #expect(page.total == 177)
        #expect(page.tracks[0].artists == ["陈试声"])
        #expect(page.tracks[0].duration == 244)
        #expect(page.tracks[1].title == "Song & Dance")
        #expect(page.tracks[1].artists == ["A", "B"])
        #expect(page.tracks[1].album == nil)
        #expect(throws: ExternalPlaylistError.notFoundOrPrivate) {
            try ExternalPlaylistDecoder.bodianPage(Data(#"{"code":-10,"msg":"参数错误"}"#.utf8))
        }
        #expect(ExternalPlaylistDecoder.bodianPlaylistName(Data(#"{"code":200,"data":{"id":1,"name":"终于等到陈试声"}}"#.utf8)) == "终于等到陈试声")
    }

    @Test func miguPage() throws {
        let json = """
        {"code":"000000","info":"操作成功","data":{"totalCount":50,"songList":[
          {"contentId":"600902000006889366","songName":"某首歌","duration":270,"album":"晨光集","singerList":[{"id":"112","name":"陈试声"}]}]}}
        """
        let page = try ExternalPlaylistDecoder.miguPage(Data(json.utf8))
        #expect(page.total == 50)
        #expect(page.tracks.first?.artists == ["陈试声"])
        #expect(page.tracks.first?.duration == 270)
        #expect(throws: ExternalPlaylistError.notFoundOrPrivate) {
            try ExternalPlaylistDecoder.miguPage(Data(#"{"code":"200002","info":"歌单不存在"}"#.utf8))
        }
    }

    @Test func kugouSpecialAndShare() throws {
        let special = """
        {"data":{"total":30,"info":[{"hash":"5BCC","filename":"王测言 - 遇见纸船的人","duration":216,"remark":"风把纸船吹到岸边Ⅰ"},
          {"hash":"X","filename":"A、B - Title - Live","duration":200,"remark":""}]},"errcode":0}
        """
        let page = try ExternalPlaylistDecoder.kugouSpecialPage(Data(special.utf8))
        #expect(page.total == 30)
        #expect(page.tracks[0].title == "遇见纸船的人")
        #expect(page.tracks[0].artists == ["王测言"])
        #expect(page.tracks[0].album == "风把纸船吹到岸边Ⅰ")
        // 只按第一个 " - " 切：歌名里的 " - Live" 留着给版本标记。
        #expect(page.tracks[1].title == "Title - Live")
        #expect(page.tracks[1].artists == ["A", "B"])

        let share = """
        {"errcode":0,"status":1,"info":[{"name":"【十年榜】华语热门金曲TOP100","count":10}],
         "list":{"count":10,"info":[{"name":"张测涵 - 透明的纸船","timelen":224130,"hash":"H"}]}}
        """
        let sharePage = try ExternalPlaylistDecoder.kugouSharePage(Data(share.utf8))
        #expect(sharePage.name == "【十年榜】华语热门金曲TOP100")
        #expect(sharePage.tracks.first?.artists == ["张测涵"])
        #expect(abs((sharePage.tracks.first?.duration ?? 0) - 224.13) < 0.001)
        #expect(throws: ExternalPlaylistError.notFoundOrPrivate) {
            try ExternalPlaylistDecoder.kugouSharePage(Data(#"{"errcode":101,"status":0,"error":"签名错误"}"#.utf8))
        }
    }

    @Test func sodaPageFromHTML() throws {
        let html = """
        <html><script>window.x={"a":1,"qishui_playlist":{"UniqId":"7461037960796833826","keyword":"治愈精神内耗的音乐","music_list":[
          {"track_id":"7153508211503400962","duration_ms":120047,"name":"备考｜大脑放松 {专注}","artist_name_list":["治愈音乐集"],"album_name":"图书馆"},
          {"track_id":"2","duration_ms":259000,"name":"禅 \\\"静\\\"","artist_name_list":["心的帮助","身心康复"],"album_name":""}]},"b":2}</script></html>
        """
        let page = try ExternalPlaylistDecoder.sodaPlaylistPage(html)
        #expect(page.name == "治愈精神内耗的音乐")
        #expect(page.tracks.count == 2)
        #expect(page.tracks[0].title == "备考｜大脑放松 {专注}")
        #expect(page.tracks[1].artists == ["心的帮助", "身心康复"])
        #expect(page.tracks[1].album == nil)
        #expect(abs((page.tracks[0].duration ?? 0) - 120.047) < 0.001)
        #expect(throws: ExternalPlaylistError.notFoundOrPrivate) {
            try ExternalPlaylistDecoder.sodaPlaylistPage("<html>未知歌单</html>")
        }
    }

    @Test func spotifyEmbed() throws {
        let html = """
        <script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"name":"Today’s Top Hits","trackList":[
          {"uri":"spotify:track:2FZ","title":"Bass Persuades","subtitle":"Mira Sol, Someone","duration":202460}]}}}}}}</script>
        """
        let page = try ExternalPlaylistDecoder.spotifyEmbedPage(html)
        #expect(page.name == "Today’s Top Hits")
        #expect(page.tracks.first?.artists == ["Mira Sol", "Someone"])
        #expect(abs((page.tracks.first?.duration ?? 0) - 202.46) < 0.001)
    }

    @Test func garbageIsUnexpected() {
        #expect(throws: ExternalPlaylistError.unexpectedResponse) {
            try ExternalPlaylistDecoder.kuwoPlaylistPage(Data("<html>".utf8))
        }
    }
}

@Suite struct ExternalPlaylistTextParserTests {
    @Test func titleFirstWithNumberingAndBlankLines() {
        let tracks = ExternalPlaylistTextParser.parse("""
        1. 某首歌 - 陈试声
        2、Orbit Window - Live - Paper Satellites

        # 注释
        4096
        纸船 – 陈试声/某人
        """)
        #expect(tracks.map(\.title) == ["某首歌", "Orbit Window - Live", "4096", "纸船"])
        #expect(tracks[0].artists == ["陈试声"])
        #expect(tracks[1].artists == ["Paper Satellites"])
        #expect(tracks[2].artists.isEmpty)
        #expect(tracks[3].artists == ["陈试声", "某人"])
    }

    @Test func artistFirstSplitsOnFirstSeparator() {
        let tracks = ExternalPlaylistTextParser.parse("Paper Satellites - Orbit Window - Live", order: .artistFirst)
        #expect(tracks.first?.title == "Orbit Window - Live")
        #expect(tracks.first?.artists == ["Paper Satellites"])
    }

    @Test func tabSeparatedColumns() {
        let tracks = ExternalPlaylistTextParser.parse("某首歌\t陈试声\t晨光集")
        #expect(tracks.first?.title == "某首歌")
        #expect(tracks.first?.artists == ["陈试声"])
    }
}

@Suite struct ExternalTrackMatchPolicyTests {
    @Test func titleBucketsPreserveAnnotationsAndUnicodeNormalization() {
        let cases: [(String, String)] = [
            ("夜航 (Live)", "夜航"), ("夜航（现场[嘉宾]）尾声", "夜航尾声"),
            ("Ｎｉｇｈｔ - Remastered", "night"), ("A - B", "ab"),
            ("後來【現場】", "后来"), ("未完（备注", "未完"),
            ("Live Lanterns", "livelanterns"), ("Night－伴奏", "night"),
            ("Café [2024] – Acoustic", "cafe"), ("夜航现场版", "夜航现场版"),
            ("（Live）", ""), ("", "")
        ]
        for (title, expected) in cases {
            #expect(ExternalTrackMatchPolicy.normalizedCoreTitle(title) == expected)
            #expect(ExternalTrackMatchPolicy.splitTitle(title).core == expected)
        }
        for title in ["Night", "後來", "Ｎｉｇｈｔ", "Café", "夜航现场版"] {
            for suffix in ["", " (Live)", "【伴奏】", " (outer [inner])", " - Live", " – Remastered", "－B", " (未闭合"] {
                let annotated = title + suffix
                #expect(ExternalTrackMatchPolicy.normalizedCoreTitle(annotated)
                    == ExternalTrackMatchPolicy.splitTitle(annotated).core)
            }
        }
    }

    private func key(_ title: String, _ artists: [String], _ duration: Double?) -> ExternalTrackMatchPolicy.Key {
        .init(.init(title: title, artists: artists, duration: duration))
    }

    @Test func traditionalWidthAndCaseDoNotMatter() {
        #expect(ExternalTrackMatchPolicy.verdict(key("試聽歌", ["陳試聲"], 174), key("试听歌", ["陈试声"], 175)) == .confident)
        #expect(ExternalTrackMatchPolicy.verdict(key("ＨＥＬＬＯ", ["Testora"], 295), key("Hello", ["TESTORA"], 296)) == .confident)
    }

    @Test func versionMarkersMustAgree() {
        #expect(ExternalTrackMatchPolicy.verdict(key("Hello (Live)", ["Testora"], 300), key("Hello", ["Testora"], 300)) == .none)
        #expect(ExternalTrackMatchPolicy.verdict(key("某首歌 (伴奏)", ["陈试声"], 269), key("某首歌", ["陈试声"], 269)) == .none)
        #expect(ExternalTrackMatchPolicy.verdict(key("Orbit Window - Live", ["Paper Satellites"], 400), key("Orbit Window (Live)", ["Paper Satellites"], 401)) == .confident)
        // 与版本无关的附注照样对得上。
        #expect(ExternalTrackMatchPolicy.verdict(key("First Sample (Remastered 2009)", ["The Mock Quartet"], 125), key("First Sample", ["The Mock Quartet"], 126)) == .confident)
        #expect(ExternalTrackMatchPolicy.verdict(key("远湾之外 (电影《纸船旅客》中国区主题曲)", ["S.M.P. 邓试棋"], 235), key("远湾之外", ["S.M.P. 邓试棋"], 235)) == .confident)
        // 歌名里的普通英文单词不是现场版标记。
        #expect(ExternalTrackMatchPolicy.verdict(key("Live Lanterns", ["Glass Trio"], 276), key("Live Lanterns", ["Glass Trio"], 277)) == .confident)
    }

    @Test func artistsNeedAnOverlap() {
        #expect(ExternalTrackMatchPolicy.verdict(key("試聽歌", ["亿示_Sampleton", "彭样例_Leo"], 174), key("试听歌", ["彭样例_Leo"], 174)) == .confident)
        #expect(ExternalTrackMatchPolicy.verdict(key("试听歌", ["王样例"], 274), key("试听歌", ["张测友"], 274)) == .none)
        #expect(ExternalTrackMatchPolicy.verdict(key("Muestra Pequeña", ["Kieran Vale feat. Mira Sol"], 191), key("Muestra Pequena", ["Mira Sol"], 190)) == .confident)
    }

    @Test func durationDecidesTheTier() {
        #expect(ExternalTrackMatchPolicy.verdict(key("某首歌", ["陈试声"], 269), key("某首歌", ["陈试声"], 275)) == .probable)
        #expect(ExternalTrackMatchPolicy.verdict(key("某首歌", ["陈试声"], 269), key("某首歌", ["陈试声"], 300)) == .none)
        #expect(ExternalTrackMatchPolicy.verdict(key("某首歌", ["陈试声"], nil), key("某首歌", ["陈试声"], 269)) == .confident)
    }

    @Test func missingArtistIsNeverConfident() {
        #expect(ExternalTrackMatchPolicy.verdict(key("某首歌", [], 269), key("某首歌", ["陈试声"], 269)) == .probable)
        #expect(ExternalTrackMatchPolicy.verdict(key("某首歌", ["未知歌手"], nil), key("某首歌", ["陈试声"], 269)) == .probable)
    }

    @Test func indexReturnsConfidentBeforeProbable() {
        let index = ExternalTrackMatchIndex<String>([
            (id: "a", subject: .init(title: "某首歌", artists: [], duration: 269)),
            (id: "b", subject: .init(title: "某首歌", artists: ["陈试声"], duration: 270)),
            (id: "c", subject: .init(title: "某首歌 (Live)", artists: ["陈试声"], duration: 300)),
            (id: "d", subject: .init(title: "纸船", artists: ["陈试声"], duration: 270)),
        ])
        let hits = index.matches(for: .init(title: "某首歌", artists: ["陳試聲"], duration: 269))
        #expect(hits.map(\.id) == ["b", "a"])
        #expect(hits.map(\.verdict) == [.confident, .probable])
        #expect(index.matches(for: .init(title: "某首歌", artists: ["陈试声"], duration: 269), minimum: .confident).map(\.id) == ["b"])
    }
}

@Suite struct PlayableCopyPreferencePolicyTests {
    @Test func availabilityThenLocalAudioThenQuality() {
        let candidates: [PlayableCopyPreferencePolicy.Candidate] = [
            .init(id: "nas-flac", isAvailable: false, hasLocalAudio: false, qualityScore: 20_000),
            .init(id: "cloud-mp3", isAvailable: true, hasLocalAudio: false, qualityScore: 320),
            .init(id: "cached-aac", isAvailable: true, hasLocalAudio: true, qualityScore: 256),
            .init(id: "cloud-flac", isAvailable: true, hasLocalAudio: false, qualityScore: 18_000),
        ]
        #expect(PlayableCopyPreferencePolicy.ordered(candidates).map(\.id) == ["cached-aac", "cloud-flac", "cloud-mp3", "nas-flac"])
        #expect(PlayableCopyPreferencePolicy.preferred(candidates)?.id == "cached-aac")
        #expect(PlayableCopyPreferencePolicy.preferred([candidates[0]]) == nil)
    }
}

@Suite struct QueueCopySubstitutionWindowPolicyTests {
    @Test func windowStartsAtStartAndWraps() {
        #expect(QueueCopySubstitutionWindowPolicy.indices(count: 5, startingAt: 3, limit: 4) == [3, 4, 0, 1])
        #expect(QueueCopySubstitutionWindowPolicy.indices(count: 3, startingAt: 1, limit: 10) == [1, 2, 0])
    }

    @Test func wholeLibraryQueueIsBounded() {
        let window = QueueCopySubstitutionWindowPolicy.indices(count: 70_000, startingAt: 69_990)
        #expect(window.count == QueueCopySubstitutionWindowPolicy.defaultLimit)
        #expect(window.first == 69_990)
        #expect(window[10] == 0)
    }

    @Test func degenerateInputs() {
        #expect(QueueCopySubstitutionWindowPolicy.indices(count: 0, startingAt: 0).isEmpty)
        #expect(QueueCopySubstitutionWindowPolicy.indices(count: 4, startingAt: 9, limit: 2) == [3, 0])
        #expect(QueueCopySubstitutionWindowPolicy.indices(count: 4, startingAt: -1, limit: 2) == [0, 1])
    }
}

@Suite struct PlaylistPendingEntryTests {
    @Test func syncIdentityRoundTrip() throws {
        let entry = PlaylistPendingEntry(title: "某首歌", artists: ["陈试声", "某人"], album: "晨光集", duration: 269, origin: "netease")
        #expect(PlaylistPendingEntry.isPendingID(entry.id))
        let identity = entry.syncIdentity
        #expect(identity.filePath.isEmpty)
        let restored = try #require(PlaylistPendingEntry(syncIdentity: identity))
        #expect(restored.id == entry.id)
        #expect(restored.title == "某首歌")
        #expect(restored.duration == 269)
        #expect(ExternalTrackMatchPolicy.Key(restored.matchSubject).artistTokens == ["陈试声", "某人"])
    }

    @Test func idOnlyNetEasePlaceholderSurvivesCloudEncoding() throws {
        let original = PlaylistPendingEntry(title: "", artists: [], origin: "netease", externalID: "123")
        let data = try JSONEncoder().encode(original.syncIdentity)
        let restored = try #require(PlaylistPendingEntry(syncIdentity: JSONDecoder().decode(SongIdentity.self, from: data)))
        #expect(restored.importKey == original.importKey)
        #expect(restored.id == original.id)
        #expect(!restored.hasPlayableMetadata)
    }

    @Test func ordinaryIdentityIsNotPending() {
        let identity = SongIdentity(songID: "abc", title: "某首歌", artistName: nil, duration: 1, cloudAccountID: nil, filePath: "")
        #expect(PlaylistPendingEntry(syncIdentity: identity) == nil)
    }
}
