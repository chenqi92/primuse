import PrimuseKit
import XCTest
@testable import Primuse

/// 分享页「音频文件」(#605):哪些歌能把原文件交出去,交出去叫什么名字。
final class SongAudioFileSharePolicyTests: XCTestCase {
    private func song(
        path: String = "/Music/Album/01 Song.flac",
        format: AudioFormat = .flac,
        cueSheetPath: String? = nil,
        cueStartTime: TimeInterval? = nil
    ) -> Song {
        Song(id: "song", title: "Song", artistName: "Artist", duration: 200, fileFormat: format, filePath: path,
             sourceID: "source", cueSheetPath: cueSheetPath, cueStartTime: cueStartTime)
    }

    func testFileBackedSourcesCanHandOverTheOriginalFile() {
        for type in [MusicSourceType.local, .smb, .webdav, .jellyfin, .subsonic, .baiduPan, .audiobookshelf] {
            XCTAssertEqual(SongAudioFileSharePolicy.availability(for: song(), sourceType: type), .available, "\(type)")
        }
    }

    func testSongsWithoutAnOwnFileAreNotOffered() {
        XCTAssertEqual(SongAudioFileSharePolicy.availability(for: song(), sourceType: .appleMusic), .unavailable)
        XCTAssertEqual(SongAudioFileSharePolicy.availability(for: song(), sourceType: .appleMusicLibrary), .unavailable)
        XCTAssertEqual(SongAudioFileSharePolicy.availability(for: song(), sourceType: nil), .unavailable, "source gone")
        XCTAssertEqual(SongAudioFileSharePolicy.availability(for: song(), sourceType: .ugreen), .unavailable, "awaiting public API")
        XCTAssertEqual(
            SongAudioFileSharePolicy.availability(for: song(path: "/Radio/station.strm"), sourceType: .webdav),
            .unavailable,
            "a .strm file only points at a stream"
        )
    }

    func testTracksInsideAWholeAlbumFileArePointedToClipExport() {
        let cueTrack = song(path: "/Album/disc.flac", cueSheetPath: "/Album/disc.cue", cueStartTime: 180)
        XCTAssertEqual(SongAudioFileSharePolicy.availability(for: cueTrack, sourceType: .smb), .partOfImage)
    }

    func testExtensionPrefersTheSourceFileNameThenTheFetchedFileThenTheFormat() {
        XCTAssertEqual(
            SongAudioFileSharePolicy.fileExtension(sourcePath: "/Music/a.FLAC", fetchedFile: URL(fileURLWithPath: "/tmp/x.bin"), format: .flac),
            "flac"
        )
        // 媒体服务器的路径只是个编号:用取到的那份文件的扩展名。
        XCTAssertEqual(
            SongAudioFileSharePolicy.fileExtension(sourcePath: "item-42", fetchedFile: URL(fileURLWithPath: "/tmp/source-1.mp3"), format: .flac),
            "mp3"
        )
        // 都不像音频:按歌曲的格式,ALAC 写成 m4a。
        XCTAssertEqual(
            SongAudioFileSharePolicy.fileExtension(sourcePath: "item-42", fetchedFile: URL(fileURLWithPath: "/tmp/stream"), format: .alac),
            "m4a"
        )
        XCTAssertEqual(SongAudioFileSharePolicy.fileExtension(sourcePath: "item-42", fetchedFile: nil, format: .wav), "wav")
    }

    func testFileNameIsTitleAndArtistWithUnsafeCharactersReplaced() {
        XCTAssertEqual(
            SongAudioFileSharePolicy.fileName(
                title: "A/B", artist: "C", sourcePath: "/Music/x.flac", fetchedFile: nil, format: .flac
            ),
            "A B - C.flac"
        )
        XCTAssertEqual(
            SongAudioFileSharePolicy.fileName(title: "Song", artist: nil, sourcePath: "id-1", fetchedFile: nil, format: .mp3),
            "Song.mp3"
        )
    }
}
