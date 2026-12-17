import Foundation

extension EmbeddedTagMetadataParser {
    /// MKV、WebM 标签里的流派,按偏移只读标签那一小段:标签可能在开头,也可能在几个 GB 的画面之后。
    /// 不是 Matroska、没写流派时为 nil。`head` 是文件开头已经读到的字节,`fetch` 按偏移和长度取别的部分。
    ///
    /// 下载工具把视频网站的分类写进这个字段(yt-dlp 下载的 MV 几乎都是「Music」):那不是流派,当没写。
    public static func matroskaGenre(
        head: Data, fileSize: Int64, fetch: @escaping EmbeddedMediaLyricReader.RangeFetch
    ) async throws -> String? {
        let genre = try await MatroskaLyricReader(head: head, fileSize: fileSize, fetch: fetch).genre()
        return GenreTagValues.joined(GenreTagValues.names(in: genre).filter { !videoCategories.contains($0.lowercased()) })
    }

    /// YouTube 的固定分类名。
    private static let videoCategories: Set<String> = [
        "music", "entertainment", "people & blogs", "film & animation", "howto & style", "news & politics", "nonprofits & activism",
        "science & technology", "travel & events", "autos & vehicles", "pets & animals", "gaming", "videoblogging", "short movies",
    ]
}
