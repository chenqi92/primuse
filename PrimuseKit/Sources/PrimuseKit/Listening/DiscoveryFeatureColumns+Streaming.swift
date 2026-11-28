import Foundation

/// 特征表的各列逐首追加:装着歌曲模型时按 `musicSongs` 一首首喂(`init?(songs:)`),不在内存里时按曲库目录的
/// 库内顺序流式喂(`LibraryCatalog.discoveryFeatureColumns`)。两边走同一个 `append`,同样的歌按同样的先后
/// 喂进来,建出的表逐字节相同。
extension DiscoveryFeatureColumns {
    mutating func reserveCapacity(_ count: Int) {
        ids.reserveCapacity(count)
        titles.reserveCapacity(count)
        dateAdded.reserveCapacity(count)
        playable.reserveCapacity(count)
        hasCoverArt.reserveCapacity(count)
        albumID.reserveCapacity(count)
        albumTitle.reserveCapacity(count)
        artistID.reserveCapacity(count)
        artistName.reserveCapacity(count)
        genre.reserveCapacity(count)
        folder.reserveCapacity(count)
        source.reserveCapacity(count)
        year.reserveCapacity(count)
        duration.reserveCapacity(count)
        artistIdentity.reserveCapacity(count)
        albumIdentity.reserveCapacity(count)
        detailFlags.reserveCapacity(count)
    }

    /// 列表里下一首(位置就是已有的条数)。
    public mutating func append(_ song: Song) {
        let row = interner.row(song, position: ids.count)
        ids.append(song.id)
        titles.append(song.title)
        dateAdded.append(song.dateAdded)
        playable.append(song.isPlayable)
        hasCoverArt.append(song.coverArtFileName?.isEmpty == false)
        albumID.append(row.feature.albumID)
        albumTitle.append(row.feature.albumTitle)
        artistID.append(row.feature.artistID)
        artistName.append(row.feature.artistName)
        genre.append(row.feature.genre)
        folder.append(row.feature.folder)
        source.append(row.feature.source)
        year.append(song.year)
        duration.append(song.duration)
        artistIdentity.append(row.artistIdentity)
        albumIdentity.append(row.albumIdentity)
        var flags: UInt8 = 0
        if song.artistName?.isEmpty == false { flags |= DiscoveryFeatureLayout.artistNameFlag }
        if song.albumTitle?.isEmpty == false { flags |= DiscoveryFeatureLayout.albumTitleFlag }
        if song.genre?.isEmpty == false { flags |= DiscoveryFeatureLayout.genreFlag }
        detailFlags.append(flags)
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
