import Foundation
import GRDB

/// `library-catalog.sqlite` 的表结构。歌曲行的列即真相,不存整首 JSON;
/// 派生列由写入方(`LibraryCatalogWriter`)算好。
///
/// 体积纪律(PLAN §5,每首 ≤ 900 字节):
/// - 分组表一律用整数引用(`artistRef`、`album.key`、`genreName.ref`),不重复存 32 位十六进制 id;
/// - 路径、专辑标题只索引 47 位哈希(`pathHash`、`titleHash`),查到后再比原文;
/// - 目录查询走文件夹树(`folder` + `song.folderKey`),不索引整条路径;
/// - 库内顺序就是行号顺序(导入按 (orderKey, id) 写、新行追加到尾),索引不再带 orderKey。
enum LibraryCatalogSchema {
    /// 目录还没随版本发布,v1 的布局原地替换。v2:专辑记下各源的艺人名(`album.sourceArtistNames`)。
    /// v3:逐首维护表(`songMaintenance`)改按歌曲 id 记,`songOffline` 加离线状态的整表标记
    /// (见 `LibraryCatalog+Offline.swift`)。v4:专辑的发行类别(`album.releaseTitleFlags`、
    /// `albumSourceStat.releaseFlags`),已有的专辑在后台补算(`backfillReleaseCategories`)。
    static let schemaVersion = 4

    /// GRDB 内置的本地化比较(每个连接打开时 GRDB 自动注册)。名字写进索引定义,
    /// 系统语言或系统版本变了,用到它们的索引要拆掉重建(见 `localizedIndexes`)。
    static let localizedCollation = DatabaseCollation.localizedCompare.name
    static let localizedStandardCollation = DatabaseCollation.localizedStandardCompare.name

    static func registerMigrations(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("catalog-v1") { db in
            try createV1(db)
        }
        migrator.registerMigration("catalog-v2-album-source-artists") { db in
            let columns = try db.columns(in: "album")
            if !columns.contains(where: { $0.name == "sourceArtistNames" }) {
                try db.execute(sql: "ALTER TABLE album ADD COLUMN sourceArtistNames TEXT")
            }
        }
        migrator.registerMigration("catalog-v3-maintenance") { db in
            try migrateV3(db)
        }
        migrator.registerMigration("catalog-v4-release-categories") { db in
            try migrateV4(db)
        }
    }

    /// 专辑显示的版本(`album.version`,#35;取自歌曲的 `contentMetadata.albumVersion`)。与专辑墙的键列一样在打开时补,
    /// 放在迁移器之外(旧版打开这个文件时没有它不认识的迁移记录):只加一列,已有的行为 NULL,不读也不改别的行。
    /// 升级前读的标签里没有版本,已有专辑本来就没有;歌曲重读标签后由分组维护写上。旧版写的专辑行不带这一列,同样是 NULL。
    static func ensureAlbumVersionColumn(in db: Database) throws {
        if try !db.columns(in: "album").contains(where: { $0.name == "version" }) {
            try db.execute(sql: "ALTER TABLE album ADD COLUMN version TEXT")
        }
    }

    /// v4:专辑的发行类别。只加两列(不读也不改已有的行,与曲库大小无关,不拖慢打开);已经有专辑的目录记下
    /// 「待补算」,由镜像在空闲时分批补(可续、可中断,补完才算齐 —— 齐之前读它的界面照旧用内存模型)。
    /// 新建的空目录没有要补的,当场算齐。
    private static func migrateV4(_ db: Database) throws {
        if try !db.columns(in: "album").contains(where: { $0.name == "releaseTitleFlags" }) {
            try db.execute(sql: "ALTER TABLE album ADD COLUMN releaseTitleFlags INTEGER NOT NULL DEFAULT 0")
        }
        if try !db.columns(in: "albumSourceStat").contains(where: { $0.name == "releaseFlags" }) {
            try db.execute(sql: "ALTER TABLE albumSourceStat ADD COLUMN releaseFlags INTEGER NOT NULL DEFAULT 0")
        }
        let hasAlbums = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM album)") ?? false
        try db.execute(
            sql: "INSERT OR REPLACE INTO catalogMeta (key, value) VALUES ('releaseCategories', ?)",
            arguments: [hasAlbums ? LibraryCatalog.ReleaseCategoryState.backfill(after: 0).metaValue
                                  : LibraryCatalog.ReleaseCategoryState.complete.metaValue]
        )
        try db.execute(sql: "UPDATE catalogMeta SET value = '4' WHERE key = 'schemaVersion'")
    }

    /// v3:标签补读的逐首记账按歌曲 id 记(目录跟写比内存慢一拍,刚进库的歌还没有行号也要能记;
    /// 导入换行号、删歌都不动它)。`songRowid` 列只为写入方删歌时那句按行号删的语句留着,一直为 NULL。
    /// 少数行才有的位(失败、待重试、本次启动的暂停……)另有部分索引,数这些位、列出这些行不用扫全表。
    /// `songOffline` 布局不变:行号为 0 的那一行是「已按当前目录填满」的标记(见 `LibraryCatalog+Offline`)。
    private static func migrateV3(_ db: Database) throws {
        try db.execute(sql: """
            DROP TABLE IF EXISTS songMaintenance;
            CREATE TABLE songMaintenance (
                songID TEXT PRIMARY KEY NOT NULL,
                songRowid INTEGER,
                flags INTEGER NOT NULL DEFAULT 0,
                retryCount INTEGER NOT NULL DEFAULT 0,
                lastAttemptAt REAL,
                detail TEXT
            ) WITHOUT ROWID;
            CREATE INDEX songMaintenance_rowid ON songMaintenance(songRowid) WHERE songRowid IS NOT NULL;
            CREATE INDEX songMaintenance_rare ON songMaintenance(songID) WHERE \(maintenanceRareTerm);
            UPDATE catalogMeta SET value = '3' WHERE key = 'schemaVersion';
            """)
    }

    /// `songMaintenance_rare` 部分索引的条件。查询里要写成一字不差的同一个表达式,查询规划才用得上它。
    static let maintenanceRareTerm = "(flags & \(LibraryCatalogMaintenanceFlags.rareStorageMask)) != 0"

    private static func createV1(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE catalogMeta (
                key TEXT PRIMARY KEY NOT NULL,
                value TEXT NOT NULL
            ) WITHOUT ROWID;

            CREATE TABLE source (
                key INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                name TEXT,
                enabled INTEGER NOT NULL DEFAULT 1,
                hasDirectoryAuthority INTEGER NOT NULL DEFAULT 0,
                fileNamesFromIndex INTEGER NOT NULL DEFAULT 0,
                usesFolderParents INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE song (
                rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL,
                orderKey INTEGER NOT NULL,
                sourceKey INTEGER NOT NULL,
                title TEXT NOT NULL,
                artistName TEXT,
                albumTitle TEXT,
                albumArtistName TEXT,
                albumID TEXT,
                artistID TEXT,
                trackNumber INTEGER,
                discNumber INTEGER,
                year INTEGER,
                duration REAL NOT NULL,
                fileFormat TEXT NOT NULL,
                audioCodec TEXT,
                filePath TEXT NOT NULL,
                serverFilePath TEXT,
                fileSize INTEGER NOT NULL,
                bitRate INTEGER,
                sampleRate INTEGER,
                bitDepth INTEGER,
                effectiveBitDepth INTEGER,
                genre TEXT,
                dateAdded REAL NOT NULL,
                serverDateAdded REAL,
                lastModified REAL,
                serverPlayCount INTEGER,
                coverArtFileName TEXT,
                artistArtworkFileName TEXT,
                lyricsFileName TEXT,
                revision TEXT,
                lyricsText TEXT,
                extra BLOB,
                fileNameKey TEXT NOT NULL,
                fileNameOverride TEXT,
                titleKey BLOB NOT NULL,
                sectionBucket INTEGER NOT NULL,
                durationKey REAL NOT NULL,
                discKey INTEGER NOT NULL,
                trackKey INTEGER NOT NULL,
                kind INTEGER NOT NULL DEFAULT 0,
                flags INTEGER NOT NULL,
                matchKey TEXT NOT NULL,
                pathHash INTEGER NOT NULL,
                titleHash INTEGER,
                inferenceDirectory TEXT,
                folderKey INTEGER,
                effectiveAlbumRef INTEGER
            );

            CREATE TABLE fileParent (
                sourceKey INTEGER NOT NULL,
                filePath TEXT NOT NULL,
                parent TEXT NOT NULL,
                PRIMARY KEY (sourceKey, filePath)
            ) WITHOUT ROWID;

            CREATE TABLE artistRef (
                ref INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE
            );

            CREATE TABLE album (
                key INTEGER PRIMARY KEY AUTOINCREMENT,
                id TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                titleKey BLOB NOT NULL,
                artistRef INTEGER NOT NULL,
                artistID TEXT NOT NULL,
                artistName TEXT NOT NULL,
                artistKey BLOB NOT NULL,
                sourceArtistNames TEXT,
                year INTEGER,
                genre TEXT,
                sourceID TEXT,
                firstRowid INTEGER NOT NULL DEFAULT 0,
                songCount INTEGER NOT NULL DEFAULT 0,
                duration REAL NOT NULL DEFAULT 0,
                ownerCredited INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX album_title ON album(title COLLATE \(localizedCollation), firstRowid);
            CREATE INDEX album_owner ON album(artistRef) WHERE ownerCredited = 1;

            CREATE TABLE albumSourceStat (
                albumKey INTEGER NOT NULL,
                sourceKey INTEGER NOT NULL,
                kind INTEGER NOT NULL,
                songCount INTEGER NOT NULL,
                duration REAL NOT NULL,
                maxDateAdded REAL,
                PRIMARY KEY (albumKey, sourceKey, kind)
            ) WITHOUT ROWID;

            CREATE TABLE albumArtistCredit (
                albumKey INTEGER NOT NULL,
                ordinal INTEGER NOT NULL,
                artistRef INTEGER NOT NULL,
                name TEXT,
                PRIMARY KEY (albumKey, ordinal)
            ) WITHOUT ROWID;
            CREATE INDEX albumArtistCredit_artist ON albumArtistCredit(artistRef);

            CREATE TABLE artist (
                key INTEGER PRIMARY KEY,
                id TEXT NOT NULL,
                name TEXT NOT NULL,
                nameKey BLOB NOT NULL,
                firstRowid INTEGER NOT NULL,
                firstOrdinal INTEGER NOT NULL,
                songCount INTEGER NOT NULL,
                albumCount INTEGER NOT NULL,
                thumbnailPath TEXT
            );
            CREATE INDEX artist_name ON artist(name COLLATE \(localizedCollation), firstRowid, firstOrdinal);

            CREATE TABLE songArtist (
                songRowid INTEGER NOT NULL,
                ordinal INTEGER NOT NULL,
                artistRef INTEGER NOT NULL,
                artwork INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (songRowid, ordinal)
            ) WITHOUT ROWID;

            CREATE TABLE songArtistLookup (
                songRowid INTEGER NOT NULL,
                artistRef INTEGER NOT NULL,
                PRIMARY KEY (songRowid, artistRef)
            ) WITHOUT ROWID;

            CREATE TABLE artistSourceStat (
                artistRef INTEGER NOT NULL,
                sourceKey INTEGER NOT NULL,
                kind INTEGER NOT NULL,
                songCount INTEGER NOT NULL,
                PRIMARY KEY (artistRef, sourceKey, kind)
            ) WITHOUT ROWID;

            CREATE TABLE genreName (
                ref INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                genreID TEXT NOT NULL,
                UNIQUE (name, genreID)
            );
            CREATE INDEX genreName_genre ON genreName(genreID);

            CREATE TABLE songGenre (
                songRowid INTEGER NOT NULL,
                ordinal INTEGER NOT NULL,
                genreRef INTEGER NOT NULL,
                PRIMARY KEY (songRowid, ordinal)
            ) WITHOUT ROWID;

            CREATE TABLE folder (
                key INTEGER PRIMARY KEY AUTOINCREMENT,
                sourceKey INTEGER NOT NULL,
                parentKey INTEGER NOT NULL,
                name TEXT NOT NULL,
                oddPath TEXT NOT NULL DEFAULT '',
                songCount INTEGER NOT NULL DEFAULT 0,
                UNIQUE (sourceKey, parentKey, name, oddPath)
            );
            CREATE INDEX folder_withSongs ON folder(sourceKey) WHERE songCount > 0;

            CREATE TABLE songBook (
                songRowid INTEGER PRIMARY KEY,
                kind INTEGER NOT NULL,
                folderLink TEXT,
                albumLink TEXT,
                bookID TEXT,
                displayTitle TEXT
            );
            CREATE TABLE book (
                id TEXT NOT NULL,
                kind INTEGER NOT NULL,
                title TEXT,
                PRIMARY KEY (id, kind)
            ) WITHOUT ROWID;

            CREATE TABLE playlistEntry (
                playlistID TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                songID TEXT NOT NULL,
                songRowid INTEGER,
                PRIMARY KEY (playlistID, ordinal)
            ) WITHOUT ROWID;
            CREATE INDEX playlistEntry_song ON playlistEntry(songID);
            CREATE TABLE likedSong (
                songID TEXT PRIMARY KEY NOT NULL,
                songRowid INTEGER,
                likedAt REAL
            ) WITHOUT ROWID;
            CREATE TABLE dislikedSong (
                songID TEXT PRIMARY KEY NOT NULL,
                songRowid INTEGER,
                dislikedAt REAL
            ) WITHOUT ROWID;
            CREATE TABLE shuffleLink (
                fromSongID TEXT NOT NULL,
                toSongID TEXT NOT NULL,
                PRIMARY KEY (fromSongID, toSongID)
            ) WITHOUT ROWID;
            CREATE TABLE songStat (
                songRowid INTEGER PRIMARY KEY,
                localPlayCount INTEGER NOT NULL DEFAULT 0,
                lastPlayedAt REAL
            );
            CREATE TABLE songOffline (
                songRowid INTEGER PRIMARY KEY,
                state INTEGER NOT NULL,
                bytes INTEGER NOT NULL DEFAULT 0,
                updatedAt REAL
            );
            CREATE TABLE songMaintenance (
                songRowid INTEGER PRIMARY KEY,
                flags INTEGER NOT NULL DEFAULT 0,
                retryCount INTEGER NOT NULL DEFAULT 0,
                lastAttemptAt REAL,
                detail TEXT
            );

            CREATE TABLE catalogChange (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                kind INTEGER NOT NULL,
                songRowid INTEGER NOT NULL,
                songID TEXT NOT NULL
            );
            """)
        try createDeferredIndexes(db)
    }

    /// 歌曲表的二级索引:id(唯一)、按源、路径哈希、所在文件夹、扫描索引给的父文件夹、身份匹配键。
    /// id 的唯一性也放在这里(不写进表定义),导入时才能先拆掉、导完排序一次建好。
    static let secondaryIndexes: [(name: String, sql: String)] = [
        ("song_id", "CREATE UNIQUE INDEX IF NOT EXISTS song_id ON song(id)"),
        ("song_source", "CREATE INDEX IF NOT EXISTS song_source ON song(sourceKey)"),
        ("song_path", "CREATE INDEX IF NOT EXISTS song_path ON song(pathHash)"),
        ("song_folder", "CREATE INDEX IF NOT EXISTS song_folder ON song(folderKey)"),
        ("song_parentDirectory", """
            CREATE INDEX IF NOT EXISTS song_parentDirectory ON song(sourceKey, inferenceDirectory)
            WHERE inferenceDirectory IS NOT NULL
            """),
        ("song_match", "CREATE INDEX IF NOT EXISTS song_match ON song(matchKey)"),
    ]

    /// 分组派生表的索引:导入时逐行写分组表,这些也延后到导完一次建。
    static let linkIndexes: [(name: String, sql: String)] = [
        ("songArtist_artist", "CREATE INDEX IF NOT EXISTS songArtist_artist ON songArtist(artistRef)"),
        ("songArtist_artwork", "CREATE INDEX IF NOT EXISTS songArtist_artwork ON songArtist(artistRef) WHERE artwork = 1"),
        ("songArtistLookup_artist", "CREATE INDEX IF NOT EXISTS songArtistLookup_artist ON songArtistLookup(artistRef)"),
        ("songGenre_genre", "CREATE INDEX IF NOT EXISTS songGenre_genre ON songGenre(genreRef)"),
        ("songBook_book", "CREATE INDEX IF NOT EXISTS songBook_book ON songBook(bookID) WHERE bookID IS NOT NULL"),
        ("songBook_folder", "CREATE INDEX IF NOT EXISTS songBook_folder ON songBook(kind, folderLink) WHERE folderLink IS NOT NULL"),
        ("songBook_album", "CREATE INDEX IF NOT EXISTS songBook_album ON songBook(kind, albumLink) WHERE albumLink IS NOT NULL"),
        ("song_title", "CREATE INDEX IF NOT EXISTS song_title ON song(titleHash) WHERE titleHash IS NOT NULL"),
    ]

    /// 专辑归属的索引:整库重建时最后一步统一回写 `effectiveAlbumRef`,写前拆掉、写完再建。
    static let albumIndex = (
        name: "song_album",
        sql: "CREATE INDEX IF NOT EXISTS song_album ON song(effectiveAlbumRef) WHERE effectiveAlbumRef IS NOT NULL"
    )

    static var groupingIndexes: [(name: String, sql: String)] { linkIndexes + [albumIndex] }

    /// 歌曲列表排序用的覆盖索引:标题、艺人、专辑、加入时间、文件名。键全相等的行按行号排
    /// (行号显式写进索引,排在覆盖列之前),降序就是倒着扫同一条索引。其余排序走 ORDER BY 加结果缓存。
    /// 专辑排序的两个文本键直接索引表达式(`coalesce(albumTitle, '')`),不再单独存一份。
    static let sortIndexes: [(name: String, sql: String)] = [
        // 标题排序:读音键(`titleKey`)之后只用二进制比较,没有任何本地化排序规则,所以这条索引不会因系统或语言变化而内部不一致,
        // 也不进 `localizedIndexes`(不拆、不验证、不隔离、不重验)。取代旧的 `song_sort_title`(见 `legacyTitleIndexName`)。
        (keyedTitleIndexName, """
            CREATE INDEX IF NOT EXISTS song_k_title ON song(
                kind, titleKey, title, rowid, sourceKey, sectionBucket)
            """),
        ("song_sort_artist", """
            CREATE INDEX IF NOT EXISTS song_sort_artist ON song(
                kind, coalesce(artistName, '') COLLATE \(localizedCollation), rowid, sourceKey, sectionBucket)
            """),
        ("song_sort_album", """
            CREATE INDEX IF NOT EXISTS song_sort_album ON song(
                kind, \(albumSortExpression) COLLATE \(localizedCollation),
                \(albumIDSortExpression) COLLATE \(DatabaseCollation.unicodeCompare.name), discKey, trackKey,
                title COLLATE \(localizedStandardCollation), rowid, sourceKey, sectionBucket)
            """),
        ("song_sort_dateAdded", "CREATE INDEX IF NOT EXISTS song_sort_dateAdded ON song(kind, dateAdded, rowid, sourceKey)"),
        ("song_sort_fileName", """
            CREATE INDEX IF NOT EXISTS song_sort_fileName ON song(
                kind, fileNameKey COLLATE \(localizedStandardCollation), rowid, sourceKey)
            """),
    ]

    /// 比较器把 nil 当 "":与列里存的文本(NUL 已换成 U+FFFD)按同一口径比。索引与查询必须写成同一个表达式。
    static let albumSortExpression = "coalesce(albumTitle, '')"
    static let albumIDSortExpression = "coalesce(albumID, '')"
    static let genreSortExpression = "nullif(trim(s.genre, ' ' || char(9) || char(10) || char(13)), '')"

    static func sortGenre(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var scalars = Substring.UnicodeScalarView(raw.unicodeScalars)
        while let first = scalars.first, first == " " || first == "\t" || first == "\n" || first == "\r" {
            scalars.removeFirst()
        }
        while let last = scalars.last, last == " " || last == "\t" || last == "\n" || last == "\r" {
            scalars.removeLast()
        }
        return scalars.isEmpty ? nil : String(scalars)
    }

    /// 批量导入时先拆掉、导完一次建好(建索引走排序器,比逐行维护快得多)。都用
    /// IF NOT EXISTS,幂等。
    static var deferredIndexes: [(name: String, sql: String)] {
        secondaryIndexes + groupingIndexes + sortIndexes + plainBackgroundIndexes
    }

    /// 带 MV 的歌的部分索引(只收 `flags` 里 MV 位立着的行,真机 37 万首里只有一百来行,一页就放得下)。
    /// 「MV 计数」`musicVideoSongCount` 与挑选、列表用的 `(s.flags & 2) != 0` 必须与这里的 WHERE 是同一个表达式,
    /// SQLite 才认得出它蕴含查询条件而改走这条索引(不然沿 `song_sort_dateAdded` 把全表读一遍,真机上启动时 3.5 s)。
    /// 列是 (sourceKey, kind):查询的停用源条件与类别条件正好是这两列。没有本地化比较,不进 `localizedIndexes`。
    /// 旧目录打开时不建(建它要整表扫一遍),由 `LibraryCatalog.buildPendingSortIndexes` 在后台补;补建之前计数照旧整表答,结果一样。
    static let musicVideoIndexName = "song_mv"
    static let musicVideoIndex = (
        name: musicVideoIndexName,
        sql: "CREATE INDEX IF NOT EXISTS song_mv ON song(sourceKey, kind) WHERE (flags & \(LibraryCatalogSongFlags.hasMusicVideo)) != 0"
    )

    /// 每个源的总数与可播放数(`fetchSongAndPlayableCounts`)的覆盖索引:`GROUP BY s.sourceKey` 与可播放位只用这两列,
    /// 走它整条语句不碰歌曲表(真机启动时主线程上约 1 s、读 5.8 万页;覆盖索引只读约 1,100 页)。
    /// 旧的 `song_source` 照旧留着(别的语句可能用它)。没有本地化比较,不进 `localizedIndexes`。
    static let sourceFlagsIndexName = "song_source_flags"
    static let sourceFlagsIndex = (
        name: sourceFlagsIndexName,
        sql: "CREATE INDEX IF NOT EXISTS song_source_flags ON song(sourceKey, flags)"
    )

    /// 按类别与库内行号顺序遍历少数类别(有声书、本机播客、环境音)的覆盖索引:不建它时 `WHERE s.kind = ? ORDER BY s.rowid`
    /// 若走 `song_sort_dateAdded` 会把该类全量取出再落盘建临时 B-tree 按行号重排。
    static let kindRowidIndexName = "song_kind_rowid"
    static let kindRowidIndex = (
        name: kindRowidIndexName,
        sql: "CREATE INDEX IF NOT EXISTS song_kind_rowid ON song(kind, rowid, sourceKey)"
    )

    static let albumTitleKeyIndexName = "album_titleKey"
    static let albumTitleKeyIndex = (
        name: albumTitleKeyIndexName,
        sql: "CREATE INDEX IF NOT EXISTS album_titleKey ON album(titleKey)"
    )

    static let artistNameKeyIndexName = "artist_nameKey"
    static let artistNameKeyIndex = (
        name: artistNameKeyIndexName,
        sql: "CREATE INDEX IF NOT EXISTS artist_nameKey ON artist(nameKey)"
    )

    /// album_owner 只含在曲目中也有署名的专辑。整名是已知曲目艺人时还要找其余专辑,
    /// 以及旧库里可能按「 • 」拆给这位艺人的少数专辑。
    static let bulletArtistTerm = "instr(artistName, ' • ') > 0"
    static let albumArtistIndex = (
        name: "album_artistRef", sql: "CREATE INDEX IF NOT EXISTS album_artistRef ON album(artistRef)"
    )
    static let bulletArtistIndex = (
        name: "album_bullet", sql: "CREATE INDEX IF NOT EXISTS album_bullet ON album(key) WHERE \(bulletArtistTerm)"
    )

    /// 用户手改标记(`flags & 32 != 0`)的部分覆盖索引:只收被手改过的极少数行,`userEditedSongIDs()` 直接走覆盖索引,
    /// 不扫整张歌曲表。没有本地化比较,不进 `localizedIndexes`。
    static let userEditedIndexName = "song_userEdited"
    static let userEditedIndex = (
        name: userEditedIndexName,
        sql: "CREATE INDEX IF NOT EXISTS song_userEdited ON song(id, flags) WHERE (flags & \(LibraryCatalogSongFlags.userEdited)) != 0"
    )

    /// 服务器记下了播放次数(`serverPlayCount > 0`)的部分索引:给 `serverCountedShuffleCandidates()` 按范围筛选并覆盖
    /// `sourceKey`、`kind`、`serverPlayCount` 与隐含的 `rowid`,避免整表扫描。没有本地化比较,不进 `localizedIndexes`。
    static let serverPlayCountIndexName = "song_serverPlayCount"
    static let serverPlayCountIndex = (
        name: serverPlayCountIndexName,
        sql: "CREATE INDEX IF NOT EXISTS song_serverPlayCount ON song(sourceKey, kind, serverPlayCount) WHERE serverPlayCount > 0"
    )

    /// 「普通的后台索引」:没有本地化比较,不验证、不隔离、不重验;旧目录打开时不建(要整表扫一遍),
    /// 记成待建,由 `LibraryCatalog.buildPendingSortIndexes` 在后台补;补建之前对应的查询照旧答,结果一样。
    static let plainBackgroundIndexes: [(name: String, sql: String)] = [
        musicVideoIndex, sourceFlagsIndex, kindRowidIndex, albumTitleKeyIndex, artistNameKeyIndex,
        albumArtistIndex, bulletArtistIndex, userEditedIndex, serverPlayCountIndex,
    ]
    static let plainBackgroundIndexNames: Set<String> = Set(plainBackgroundIndexes.map(\.name))

    /// 迁移时不建、迁移完后由 `LibraryCatalog.buildPendingSortIndexes` 在后台补的排序索引(只管迁移;
    /// 打开时因系统或语言变了拆掉的是更大的一组,见 `localizedIndexes`):头一列就是
    /// 本地化比较的文本,建一条要回调比较上百万次(10 万首每条约 0.7–0.9 s,50 万首约 4 s),没有不改
    /// 排序结果又更快的建法。标题那条前面有读音键,多数比较按字节就分出先后,留在迁移里建。
    /// 没建好之前这几种排序照样走同一句 ORDER BY,只是要整表排序(结果按修订号缓存)。
    static let backgroundSortIndexNames: Set<String> = ["song_sort_artist", "song_sort_album", "song_sort_fileName"]

    static var backgroundSortIndexes: [(name: String, sql: String)] {
        sortIndexes.filter { backgroundSortIndexNames.contains($0.name) }
    }

    /// 迁移(导入旧库)结束时一起建的延后索引:除了留到后台的那几条排序索引。
    static var migrationIndexes: [(name: String, sql: String)] {
        deferredIndexes.filter { !backgroundSortIndexNames.contains($0.name) }
    }

    /// 补建本地化索引的先后。头一列就是本地化文本的三条(艺人、专辑、文件名)。标题那条已改成二进制键索引,专辑墙与艺人列表
    /// 的 `album_title`、`artist_name` 也已换成键的索引(`LibraryCatalog+NameSortKeys.swift`),都不在这里:
    /// 旧的那两条只在没切换之前还在,换系统、换语言时拆掉、不再补建(补键切换之后墙走键的索引)。
    static let localizedIndexBuildOrder = [
        "song_sort_artist", "song_sort_album", "song_sort_fileName",
    ]

    /// 标题排序的二进制键索引(`sortIndexes` 的第一条)。没有本地化排序规则;缺的由后台补建(见 `buildPendingSortIndexes`)。
    /// 不登记进 `localizedIndexes`:换系统、换语言不用拆它,也没有验证、隔离、重验可言。
    static let keyedTitleIndexName = "song_k_title"

    /// 旧版的标题排序索引(`title COLLATE localized` 收尾)。新版不再建它;`song_k_title` 建好的同一个事务里拆掉,
    /// 打开时、身份变了时、写入失败自愈时碰到它也拆(它只拖慢写入,查询已经不用它)。
    static let legacyTitleIndexName = "song_sort_title"

    /// 凡是索引定义里用了本地化排序规则的索引(`localizedCompare` / `localizedStandardCompare`)。
    /// 系统或语言变了,它们里面的先后就是旧的:打开时统统拆掉(`LibraryCatalog.dropLocalizedIndexes`),后台按
    /// `localizedIndexes` 的顺序补建。新加这类索引必须登记在这里(有测试检查目录里没有登记之外的)。
    static var localizedIndexes: [(name: String, sql: String)] {
        localizedIndexBuildOrder.compactMap { name in sortIndexes.first { $0.name == name } }
    }

    static var localizedIndexNames: Set<String> { Set(localizedIndexBuildOrder) }

    /// 系统会随语言、系统版本改变先后的排序规则(GRDB 的名字)。
    static let systemDependentCollations = [
        localizedCollation, localizedStandardCollation, DatabaseCollation.localizedCaseInsensitiveCompare.name,
    ]

    /// `includingLocalizedIndexes: false`:本地化索引一条也不在这里建(打开时在主线程上,建一条要回调比较器上百万次),
    /// 缺的留给后台补(`LibraryCatalog.buildPendingSortIndexes`)。
    static func createDeferredIndexes(
        _ db: Database, includingBackgroundSortIndexes: Bool = true, includingLocalizedIndexes: Bool = true
    ) throws {
        var indexes = includingBackgroundSortIndexes ? deferredIndexes : migrationIndexes
        if !includingLocalizedIndexes {
            // 标题的二进制键索引也不在打开时建(主线程上整库排一遍),留给后台;普通的后台索引同理(整表扫一遍)。
            indexes.removeAll {
                localizedIndexNames.contains($0.name) || $0.name == keyedTitleIndexName
                    || plainBackgroundIndexNames.contains($0.name)
            }
        }
        for index in indexes {
            try LibraryCatalogWalks.createIndex(index.sql, in: db)
        }
    }

    static func dropDeferredIndexes(_ db: Database) throws {
        for index in deferredIndexes {
            try db.execute(sql: "DROP INDEX IF EXISTS \(index.name)")
        }
        // 旧版的标题索引批量写入时也不留着(它在每一行写入时都要回调本地化比较)。
        try db.execute(sql: "DROP INDEX IF EXISTS \(legacyTitleIndexName)")
    }

    /// 批量写入期间写连接的页缓存(KiB);写完恢复 `LibraryScale.connectionCacheKiB`。
    static let bulkLoadCacheKiB = 8_192
    /// 建索引、整表排序时排序器可用的辅助线程(`PRAGMA threads`)。
    static let sorterThreads = 3
}
