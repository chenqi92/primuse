import Foundation

/// 特征表的各列逐首追加:装着歌曲模型时按 `musicSongs` 一首首喂(`init?(songs:)`),不在内存里时按曲库目录的
/// 库内顺序流式喂(`LibraryCatalog.discoveryFeatureColumns`)。两边走同一个 `append`,同样的歌按同样的先后
/// 喂进来,建出的表逐字节相同。
extension DiscoveryFeatureColumns {
    mutating func reserveCapacity(_ count: Int) {
        idOffsets.reserveCapacity(count + 1)
        titleOffsets.reserveCapacity(count + 1)
        dateAdded.reserveCapacity(count)
        duration.reserveCapacity(count)
        year.reserveCapacity(count)
        albumID.reserveCapacity(count)
        albumTitle.reserveCapacity(count)
        artistID.reserveCapacity(count)
        artistName.reserveCapacity(count)
        genre.reserveCapacity(count)
        folder.reserveCapacity(count)
        source.reserveCapacity(count)
        artistIdentity.reserveCapacity(count)
        albumIdentity.reserveCapacity(count)
        flags.reserveCapacity(count)
    }

    /// 列表里下一首(位置就是已有的条数)。
    public mutating func append(_ song: Song) {
        append(DiscoveryFeatureFields(song))
    }

    /// 同上,只给建表读的那几项(目录的投影)。id、标题的字节直接追加进字节块。
    mutating func append(_ song: DiscoveryFeatureFields) {
        let row = interner.row(song, position: count)
        idBytes.append(contentsOf: song.id.utf8)
        // 超过 4 GiB 时偏移会截断,但写的时候按字节块长度报错,截断的偏移不会写出去(与原来按长度检查相同)。
        idOffsets.append(UInt32(truncatingIfNeeded: idBytes.count))
        titleBytes.append(contentsOf: song.title.utf8)
        titleOffsets.append(UInt32(truncatingIfNeeded: titleBytes.count))
        dateAdded.append(song.dateAdded.timeIntervalSinceReferenceDate.bitPattern)
        duration.append(song.duration.bitPattern)
        year.append(Int64(song.year ?? 0))
        albumID.append(row.feature.albumID)
        albumTitle.append(row.feature.albumTitle)
        artistID.append(row.feature.artistID)
        artistName.append(row.feature.artistName)
        genre.append(row.feature.genre)
        folder.append(row.feature.folder)
        source.append(row.feature.source)
        artistIdentity.append(row.artistIdentity)
        albumIdentity.append(row.albumIdentity)
        var flags: UInt8 = 0
        if song.isPlayable { flags |= DiscoveryFeatureLayout.playableFlag }
        if song.coverArtFileName?.isEmpty == false { flags |= DiscoveryFeatureLayout.coverFlag }
        if song.year != nil { flags |= DiscoveryFeatureLayout.yearFlag }
        if song.artistName?.isEmpty == false { flags |= DiscoveryFeatureLayout.artistNameFlag }
        if song.albumTitle?.isEmpty == false { flags |= DiscoveryFeatureLayout.albumTitleFlag }
        if song.genre?.isEmpty == false { flags |= DiscoveryFeatureLayout.genreFlag }
        self.flags.append(flags)
    }

    /// 喂完:放掉建表时的查找缓存,留下文本键表与源键表。
    public mutating func finish() {
        interner.dropBuildCaches()
        textKeys = interner.textKeys
        sourceKeys = interner.sourceKeys
        interner = DiscoveryFeatureInterner()
    }
}

extension DiscoveryFeatureTable {
    /// 原样的艺人名非空(`song.artistName?.isEmpty == false`)。冷启动打分用;只有空白的写法这里算非空,键里是 `noKey`。
    public var hasArtistName: DiscoveryFlagColumn { detailColumn(DiscoveryFeatureLayout.artistNameFlag) }
    /// 原样的专辑名非空。
    public var hasAlbumTitle: DiscoveryFlagColumn { detailColumn(DiscoveryFeatureLayout.albumTitleFlag) }
    /// 原样的风格非空(整串,不是第一个风格)。
    public var hasGenre: DiscoveryFlagColumn { detailColumn(DiscoveryFeatureLayout.genreFlag) }

    private func detailColumn(_ mask: UInt8) -> DiscoveryFlagColumn {
        DiscoveryFlagColumn(base: hasCoverArt.base, mask: mask, count: count, owner: hasCoverArt.owner)
    }
}
