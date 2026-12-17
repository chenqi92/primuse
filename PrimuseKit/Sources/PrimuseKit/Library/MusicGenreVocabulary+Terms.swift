/// 曲风词表。一行里用 `|` 隔开;大小写、繁简、全半角、连字符写一种就行(`MusicGenreVocabulary.normalized`)。
/// 各地区音乐商店的官方译名、ID3 的固定流派名和中文平台常用的叫法都照这张表归类,见 `MusicGenreVocabularyTests`。
extension MusicGenreVocabulary {
    static let styleTerms: [(MusicVideoStyle, String)] = [
        (.pop, """
            pop|pops|popular|top 40|kpop|k pop|jpop|j pop|cpop|c pop|mandopop|cantopop|hkpop|hk pop|taipop|tai pop|tpop|t pop
            vpop|v pop|ppop|p pop|opm|original pilipino|manila sound|manilla sound|britpop|synthpop|synth pop|electropop|dancepop
            deutschpop|italo pop|schlager|oldies|adult contemporary|standards|kayokyoku|enka|trot|variete|chanson|idol|idols
            ballad|ballads|boy band|girl group|shibuya kei|pinoy
            流行|通俗|香颂|偶像|网络歌曲|歌谣曲|歌謡曲|歌謡|演歌|韩国演歌|怀旧|成人当代|老歌|传统流行
            ポップス|ポップ|マンドポップ|アイドル|シャンソン|オールディーズ|アダルトコンテンポラリー|スタンダード|トロット|マニラサウンド|팝|발라드|트로트|가요|아이돌|поп|эстрада|шансон|엔카|가요쿄쿠|샹송|추억의명곡|스탠다드|어덜트컨템포러리
            """),
        (.rock, """
            rock|punk|metal|heavy metal|grunge|emo|shoegaze|britpop|rockabilly|psychobilly|post rock|post punk|thrash|doom
            screamo|jrock|j rock|krock|k rock|c rock|visual kei|new wave|no wave|psychedelic|psychedelia|british invasion|jam bands
            surf|garage rock|garage punk|jangle|goth|gothic|indie|alternative|alternativo|alt|college|hardcore|aor
            摇滚|金属|朋克|庞克|后摇|英伦|情感核|盯鞋|自赏|迷幻|油渍|冲浪|另类|独立|新浪潮|英伦入侵|即兴乐团|山地摇滚|流行朋克|硬核
            ロック|メタル|パンク|ヴィジュアル|ビジュアル|グランジ|ニューウェイブ|ニューウェーブ|サイケデリック|サーフ
            オルタナティブ|アルタナティブ|ジャムバンド|ロカビリー|ニューウェイヴ|ハードコア|ブリットポップ|ブリティッシュインベージョン|オルタナティヴ|オルタナ|インディーズ|インディー|インディ|エモ
            록|락|메탈|펑크록|그런지|뉴웨이브|웨이브|사이키델릭|얼터너티브|인디|이모|рок|펑크|로커빌리|로큰롤|서프|잼밴드|하드코어|브릿팝|팝펑크|металл|метал|панк|альтернатива|инди
            """),
        (.hipHop, """
            hip hop|hiphop|rap|trap|drill|grime|boom bap|g funk|crunk|hyphy|deutschrap|dirty south|k hip hop|khiphop|j hip hop
            c rap|k rap|j rap|bongo flava|说唱|嘻哈|饶舌|ヒップホップ|ラップ|ダーティサウス|힙합|랩|хип хоп|рэп
            """),
        (.rnb, """
            rnb|r b|randb|rhythm blues|soul|neo soul|funk|funky|motown|doo wop|quiet storm|new jack swing
            灵魂乐|灵魂|节奏布鲁斯|节奏蓝调|节奏与蓝调|放克|疯克|摩城|骚灵|嘟哇|ソウル|ファンク|リズムアンドブルース|モータウン|ドゥーワップ|クワイエットストーム|알앤비|소울|펑키|모타운|두왑|соул|фанк
            """),
        (.electronic, """
            electronic|electronica|electro|edm|house|techno|trance|dubstep|dnb|drum bass|drumnbass|d b|jungle|dance|disco|idm|synth
            synthwave|synthpop|synth pop|electropop|dancepop|retrowave|vaporwave|darkwave|coldwave|chillwave|breakbeat|breaks|big beat|garage
            hardstyle|gabber|psytrance|goa|trip hop|downtempo|industrial|ebm|phonk|hyperpop|moombahton|club|dj|remix|amapiano|gqom
            bass|future bass|eurodance|eurobeat|rave|2 step|electroacoustic|shangaan electro
            电子|电音|舞曲|迪斯科|的士高|浩室|铁克诺|回响贝斯|碎拍|合成器|慢摇|车库|工业|丛林|鼓打贝斯|智能舞曲|迪斯可|电子乐|贝斯|低音|缓拍|硬蕊
            エレクトロニカ|エレクトロニック|エレクトロ|テクノ|ダンス|ハウス|トランス|ディスコ|ユーロビート|ダブステップ|インダストリアル|ガレージ|ブレイクビーツ|ガラージ|ドラムンベース|ジャングル|ダウンテンポ|ベース|アマピアノ
            일렉트로니카|일렉트로닉|일렉트로|댄스|하우스|테크노|트랜스|디스코|덥스텝|인더스트리얼|개러지|브레이크비트|가라지|다운템포|드럼앤베이스|정글|베이스|아마피아노
            электроника|электронная|танцевальная|хаус|техно|транс|диско
            """),
        (.folk, """
            folk|acoustic|unplugged|singer songwriter|songwriter|songwriters|volksmusik|bard|民谣|民歌|唱作|创作歌手|原音|弹唱|校园民谣
            フォーク|シンガーソングライター|アコースティック|アコーステイック|포크|싱어송라이터|어쿠스틱|фолк|бард
            """),
        (.chineseTraditional, """
            guofeng|gufeng|chinese traditional|traditional chinese|chinese classical|chinese opera|chinese flute|chinese strings
            chinese orchestral|chinese regional folk|chinese folk|chinese instrumental|peking opera|beijing opera|cantonese opera
            国风|古风|中国风|中国古典|中国戏曲|中国民族管弦乐|中国民族|中国笛箫|中国弦乐|中国地方民歌|中国民歌|中国传统|戏曲|京剧|越剧|黄梅戏
            豫剧|昆曲|粤剧|川剧|评剧|秦腔|沪剧|锡剧|二人转|曲艺|民乐|国乐|古筝|古琴|二胡|琵琶|戏腔|仙侠|国剧
            中国地方民谣|中国地区民谣|中国管弦乐|中国クラシック|中国オーケストラ|中国地域民謡|中国地域別民謡|中国笛|中国弦楽
            중국클래식|중국오페라|중국오케스트라|중국지역포크|중국지역민요
            """),
        (.country, """
            country|americana|bluegrass|honky tonk|urban cowboy|western swing|乡村|蓝草|カントリー|ブルーグラス|アメリカーナ|ホンキートンク|컨트리|블루그래스|아메리카나|홍키통크|кантри
            """),
        (.jazzBlues, """
            jazz|blues|swing|big band|bebop|hard bop|bop|dixieland|ragtime|bossa nova|bossa|boogie woogie|fusion
            爵士|蓝调|布鲁斯|怨曲|摇摆乐|大乐队|大乐团|迪克西兰|拉格泰姆|狄克西兰|硬式波普|波普爵士|巴萨诺瓦|波萨诺瓦|融合
            ジャズ|ブルース|スウィング|スイング|ボサノヴァ|ボサノバ|ビッグバンド|バップ|フュージョン|ディキシーランド|ラグタイム|재즈|블루스|보사노바|스윙|빅밴드|하드밥|딕시랜드|래그타임|퓨전|джаз|блюз
            """),
        (.classical, """
            classical|baroque|symphony|symphonic|orchestral|orchestra|opera|operatic|concerto|chamber|chamber music|choral|choir|chant
            cantata|oratorio|sonata|requiem|string quartet|neoclassical|renaissance|medieval|early music
            古典|交响|歌剧|室内乐|管弦|协奏曲|奏鸣曲|美声|合唱|巴洛克|康塔塔|清唱剧|文艺复兴|中世纪|艺术歌曲
            クラシック|オペラ|オーケストラ|バロック|클래식|오페라|교향곡|오케스트라|классика|классическая|опера
            """),
        (.latin, """
            latin|latino|latina|latinos|reggaeton|salsa|bachata|merengue|cumbia|samba|bossa nova|bossa|tango|flamenco|mariachi|banda
            norteno|nortena|ranchera|rancheras|corrido|corridos|regional mexican|regional mexicano|musica mexicana|musica tropical
            bolero|boleros|mambo|chachacha|cha cha cha|cha cha|vallenato|urbano|mpb|pagode|sertanejo|forro|axe|choro|frevo|timba
            guajira|guaracha|tejano|tex mex|baile funk|funk carioca|brazilian|brazil|cuban|rock espanol|rock spanish|pop spanish|raices
            拉丁|雷鬼顿|萨尔萨|莎莎|桑巴|探戈|弗拉明戈|弗拉门戈|恰恰|曼波|波丽露|波莱罗|波丽|森巴|佛朗明哥|佛兰明高|曼波舞曲|里约放克|热带音乐|延巴|廷巴|瓜希拉|瓜拉恰|特加诺|古巴|巴西|墨西哥|巴萨诺瓦|波萨诺瓦|拉美
            ラテン|サルサ|サンバ|タンゴ|フラメンコ|マンボ|ボレロ|レゲトン|ボサノヴァ|ボサノバ|ブラジル|キューバ|ブラジリアン|メキシカン|メキシコ|라틴|살사|탱고|삼바|레게톤|보사노바|브라질|쿠바|멕시코|볼레로|латино
            """),
        (.reggae, """
            reggae|dancehall|ska|dub|ragga|rocksteady|lovers rock|雷鬼|斯卡|浪漫摇滚|レゲエ|スカ|ダブ|ラヴァーズロック|ラバーズロック|ダンスホール|레게|스카|덥|댄스홀|러버스록|регги
            """),
        (.soundtrack, """
            soundtrack|soundtracks|ost|original score|film score|score|film music|movie music|musical|musicals|broadway|show tunes|foreign cinema
            anime|anisong|video game|video games|game music|vgm|acg|vocaloid|disney|bollywood|music theatre
            影视|原声带|原声|电影|电视剧|电视|动漫|动画片|动画|二次元|游戏|配乐|音乐剧|主题曲|插曲|片尾曲|片头曲|国漫|日漫|宝莱坞|波里活|迪士尼|原创音乐
            サウンドトラック|サントラ|アニメ|アニソン|ゲーム|ミュージカル|映画|劇伴|特撮|ボーカロイド|ボカロ|ディズニー|スコア|ボリウッド
            사운드트랙|애니메이션|애니|게임|뮤지컬|영화|드라마|디즈니|오리지널스코어|볼리우드|саундтрек|саундтреки
            """),
        (.easyListening, """
            easy listening|new age|newage|ambient|lounge|chill|chillout|chill out|chillhop|lo fi|lofi|relax|relaxing|relaxation
            meditation|healing|spa|sleep|yoga|nature|environmental|bgm|instrumental|instrumentals|piano|guitar|violin|cello
            轻音乐|新世纪|新纪元|冥想|放松|治愈|疗愈|氛围|瑜伽|瑜珈|休闲|大自然|自然之声|自然|环境|背景音乐|沙发|纯音乐|器乐|演奏|钢琴|吉他|小提琴|大提琴
            ヒーリング|イージーリスニング|ニューエイジ|アンビエント|ラウンジ|癒し|ヨガ|リラクゼーション|リラックス|瞑想|インストゥルメンタル|インスト|ピアノ|ギター
            뉴에이지|이지리스닝|힐링|앰비언트|라운지|명상|요가|릴렉스|자연|환경음악|연주곡|연주|피아노|기타
            """),
        (.world, """
            world|worldwide|worldbeat|ethnic|celtic|african|afrobeat|afro beat|afrobeats|afropop|afro|highlife|soukous|kizomba|kuduro|zouk
            calypso|soca|cajun|zydeco|polka|klezmer|jewish|fado|rai|tarab|arabic|indian|bhangra|qawwali|sufi|ghazal|ghazals|carnatic|hindustani
            dangdut|gamelan|hawaiian|hawaii|balkan|gypsy|tibetan|mongolian|halk|fantezi|dabke|khaleeji|levant|maghreb
            世界|民族|凯尔特|非洲|阿拉伯|印度|藏族|藏歌|蒙古|草原|波尔卡|夏威夷|凯金|卡里普索|法朵|克列兹姆|柴迪科
            ワールド|民族音楽|ケルト|アフリカ|ハワイ|アラブ|インド|チベット|クレズマー|タラーブ|월드|민속|국악|아프리카|켈틱|아랍|인도|티베트|클레즈머|타라브|한국전통음악|한국전통
            """),
        (.children, """
            children|childrens|kids|nursery|nursery rhymes|nursery rhyme|lullaby|lullabies|sing along
            儿歌|儿童|童谣|童声|少儿|幼儿|亲子|摇篮曲|早教|启蒙|宝宝|跟唱曲|跟唱|キッズ|童謡|こども|子供|子ども|チルドレン|ララバイ|シングアロング|동요|어린이|키즈|자장가|싱어롱|детская|детские
            """),
        (.religious, """
            christian|gospel|worship|praise|ccm|hymn|hymns|devotional|sacred|spirituals|inspirational|islamic|nasheed|religious|buddhist
            福音|基督教|基督|圣歌|圣乐|赞美诗|赞美|敬拜|礼拜|佛教|佛乐|佛歌|梵音|梵呗|宗教|净化心灵|正能量|信仰之声|ゴスペル|クリスチャン|賛美|礼拝|インスピレーショナル|가스펠|기독교|찬송가|불교|종교|크리스천|찬양|예배
            """),
    ]

    static let regionTerms: [(MusicVideoRegion, String)] = [
        (.chinese, """
            chinese|china|mandarin|mandopop|cpop|c pop|c rock|c rap|taiwanese|taiwan|taipop|tai pop|hokkien|hong kong|guofeng|gufeng|tibetan
            chinese traditional|traditional chinese|chinese classical|chinese opera|chinese flute|chinese strings|chinese orchestral
            chinese regional folk|chinese folk|chinese instrumental|peking opera|beijing opera
            华语|国语|中文|普通话|汉语|中国|内地|大陆|国内|港台|港澳台|香港|台湾|台语|闽南语|闽南|客家|华人|校园民谣|藏族|藏歌|草原
            国风|古风|中国风|中国古典|中国戏曲|中国民族管弦乐|中国民族|中国笛箫|中国弦乐|中国地方民歌|中国民歌|中国传统|戏曲|京剧|越剧|黄梅戏
            豫剧|昆曲|川剧|评剧|秦腔|沪剧|锡剧|二人转|曲艺|民乐|国乐|古筝|古琴|二胡|琵琶|戏腔|仙侠|国漫|中国語|華流|중국|대만|国剧|台灣|マンドポップ|만다린|타이완
            """),
        (.cantonese, """
            cantonese|cantopop|hkpop|hk pop|cantonese opera|粤语|广东话|广东歌|粤剧|広東語|광둥어|香港流行|広東|광둥|홍콩팝
            """),
        (.western, """
            western|european|europe|british|britpop|english|american|america|french|francais|francaise|france|german|germany|deutsch|deutschpop
            deutschrap|italian|italiano|italo|italo pop|spanish|espanol|portuguese|latin|latino|latina|latinos|brazilian|brazil|cuban|musica mexicana
            regional mexican|regional mexicano|rock espanol|rock spanish|pop spanish|russian|polish|swedish|irish|celtic|nordic|greek|schlager|chanson
            variete|volksmusik|americana|motown|british invasion|iberia
            欧美|西洋|英文|英语|欧洲|美国|英国|英伦|法语|法国|德语|德国|意大利|西班牙|葡萄牙|俄语|俄罗斯|拉丁|古巴|巴西|墨西哥|北欧|爱尔兰
            洋楽|ラテン|ドイツ|ジャーマン|フランス|フレンチ|イギリス|ブリティッシュ|ブリットポップ|アメリカ|ロシア|ブラジル|キューバ|メキシコ|メキシカン|팝송|독일|프랑스|영국|미국|러시아|라틴|브라질|쿠바|멕시코|브릿팝|русский|русская|русское
            """),
        (.japanese, """
            japanese|japan|jpop|j pop|jrock|j rock|j rap|j hip hop|anime|anisong|enka|kayokyoku|vocaloid|visual kei|shibuya kei
            日语|日文|日本|日系|日漫|日韩|韩日|东瀛|邦楽|和楽|演歌|歌謡曲|アニメ|アニソン|ボーカロイド|ボカロ|일본|엔카|가요쿄쿠
            """),
        (.korean, """
            korean|korea|kpop|k pop|krock|k rock|k hip hop|khiphop|k rap|k indie|trot
            韩语|韩文|韩国|韩系|韩流|韩剧|日韩|韩日|韩国演歌|韓流|韓国|케이팝|가요|한국|트로트|국악|トロット|韓国演歌
            """),
        (.other, """
            thai|thailand|tpop|t pop|luk thung|vietnamese|vietnam|vpop|v pop|indonesian|indonesia|indo|dangdut|malay|malaysian|filipino|pilipino
            original pilipino|manila sound|manilla sound|pinoy|ppop|p pop|opm|indian|india|hindi|bollywood|bhangra|punjabi|tamil|telugu|carnatic|hindustani|urdu|bengali
            arabic|arab|khaleeji|levant|maghreb|egyptian|iraqi|tarab|turkish|persian|farsi|iranian|israeli|hebrew|african|afrobeat|afro beat|afrobeats|afropop|afro
            amapiano|gqom|bongo flava|nigerian|ghanaian|mongolian
            泰国|泰语|越南|印尼|印度尼西亚|印度|菲律宾|马来西亚|马来|阿拉伯|土耳其|波斯|伊朗|以色列|非洲|宝莱坞|东南亚|小语种|埃及|伊拉克|黎凡特|马格里布|波里活
            タイ|ベトナム|インド|アラブ|アラビア|トルコ|アフリカ|アラビック|インディアン|フィリピン|マレーシア|ボリウッド|태국|베트남|인도|아랍|터키|아프리카|튀르키예|필리핀|말레이시아|볼리우드|인도네시아
            """),
    ]

    /// 旁边有别的曲风时只是修饰,单独出现才算数。
    static let modifierTerms = """
        alternative|alternativo|alt|indie|college|hardcore|fusion|popular|instrumental|instrumentals|piano|guitar|violin|cello|acoustic|unplugged|psychedelic|bass|synth|industrial
        world|worldwide|worldbeat|ethnic|celtic|african|afrobeat|afro beat|afro|jewish|arabic|indian|tibetan|mongolian|khaleeji|levant|maghreb|hawaii|hawaiian
        brazilian|brazil|cuban|latin|latino|latina|latinos|opera|musical|score|christian|religious|inspirational|sacred
        另类|独立|融合|纯音乐|器乐|演奏|钢琴|吉他|硬核|硬蕊|贝斯|低音|自然|环境|休闲|老歌|原创音乐|小提琴|大提琴|迷幻|原音|世界|民族|非洲|阿拉伯|印度|藏族|蒙古|凯尔特|拉丁|古巴|巴西|墨西哥|工业|怀旧|偶像
        オルタナティブ|オルタナティヴ|オルタナ|インディーズ|インディー|インディ|インストゥルメンタル|インスト|ピアノ|ギター|アコースティック|アイドル|フュージョン|サイケデリック|インダストリアル|ラテン|ブラジル|キューバ|ワールド|アフリカ|クリスチャン|アルタナティブ|ハードコア|ベース|アラブ|インド|チベット|ブラジリアン|メキシカン|メキシコ|スタンダード|オーケストラ
        얼터너티브|인디|연주곡|연주|피아노|기타|어쿠스틱|아이돌|인더스트리얼|사이키델릭|라틴|브라질|쿠바|월드|아프리카|기독교|베이스|하드코어|아랍|인도|티베트|멕시코|자연|퓨전|오케스트라|한국전통|펑크|альтернатива|инди
        """

    /// 说的是编曲或版本。写在文件名里(「某首歌 (钢琴版)」)不说明这首歌是什么曲风。
    static let arrangementTerms = """
        acoustic|unplugged|instrumental|instrumentals|piano|guitar|violin|cello|orchestral|orchestra|symphonic|symphony|choir|remix|sing along
        纯音乐|器乐|演奏|钢琴|吉他|小提琴|大提琴|原音|弹唱|交响|管弦|合唱|童声|アコースティック|インストゥルメンタル|インスト|ピアノ|ギター|オーケストラ|어쿠스틱|연주곡|연주|피아노|기타|오케스트라
        """

    /// 视频文件名里的杂字:清晰度、「官方」「MV」。没有意思,也不会是歌名。
    static let noiseTerms = """
        mv|mvs|m v|mtv|official|officiel|oficial|karaoke|ktv|hd|hq|uhd|sd|4k|8k|2k|1080p|2160p|1440p|720p|480p|60fps|hdr|hevc|x264|x265|h264|h265
        web|webrip|web dl|bluray|bdrip|brrip|hdtv|hdtvrip|dvdrip|dvd rip|vcd|svcd|ntsc|pal|ac3|dts|avc|xvid|divx|10bit|aac|flac|lyric|lyrics|lyrical|visualizer|visualiser|teaser|trailer|remaster|remastered|restored|upscaled
        ai|fps|dolby|atmos|hi res|hires
        官方|高清|超清|标清|蓝光|无损|画质|修复|重制|字幕|双语|中字|双字|中英|中日|中韩|中文字幕|歌词|伴奏|伴唱|原唱|左声道|右声道|声道|立体声|高品质|音质|无水印|竖屏|横屏|卡拉|纯享|练习室|预告|双音轨|音轨|音乐视频
        帧|杜比|全景声|收藏级|珍藏|熟肉|生肉
        ミュージックビデオ|公式|歌詞|뮤직비디오|공식|가사
        """

    /// 没有意思、但歌名里也会有的字样(有的歌就叫「Music」「New Song」):判断「整段都是曲风」时跳过。
    static let fillerTerms = """
        music|musics|song|songs|video|videos|clip|clips|collection|collections|best|greatest|hits|hit|chart|charts
        new|latest|classic|classics|vol|volume|disc|disk|cd|dvd|bd|version|ver|style|genre|live|concert|tour|performance|audio|full|original|for|in|with|my
        音乐|歌曲|歌单|歌手|歌|曲|乐|视频|合集|合辑|精选|专区|专辑|系列|大全|全集|金曲|经典|老歌|新歌|热门|热歌|排行榜|榜|单曲|首播|正式|完整|原版
        现场|演唱会|收藏|下载|动态|舞蹈|单唱|对唱|独唱|未分类|其他|其它|我的|版|类型|类|风格|风|区|系|部|辑|集|年代|年|月|日
        ミュージック|ビデオ|音楽|フル|ライブ|뮤직|비디오|음악|노래|모음|라이브|музыка|музыкальная|песни|клип|клипы
        """
}
