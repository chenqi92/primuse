import Foundation

/// 专辑页按 Apple Music 目录或服务器补全整张专辑时,资料库外补上的那几首要和资料库里同专辑的歌画成一个样子。
public enum AlbumCompletionDisplayPolicy {
    /// 补上的那一首行上画谁的封面。
    ///
    /// 资料库里这张专辑有歌时借它挑出来的那首(`libraryArtworkSong`,和专辑页头图、底色是同一首):
    /// 补上的和旁边资料库那几首是同一张图,也不用每一首再向服务器取一次。
    /// 借的那首没有封面引用、补上的这首自己有时用自己的;两边都没有时仍借资料库那首,
    /// 它的封面可能是读文件得到的内嵌图,资料库那几首行上画的就是它。
    /// 资料库里一首都没有(按目录现拼的专辑)时画它自己的。
    public static func artworkSong(for track: Song, libraryArtworkSong: Song?) -> Song {
        guard let libraryArtworkSong else { return track }
        if hasCoverReference(libraryArtworkSong) || !hasCoverReference(track) {
            return libraryArtworkSong
        }
        return track
    }

    private static func hasCoverReference(_ song: Song) -> Bool {
        song.coverArtFileName?.isEmpty == false
    }
}
