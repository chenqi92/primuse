import Foundation
import Testing
@testable import PrimuseKit

@Suite("Subsonic/Navidrome Linked Storage Path Mapping")
struct LinkedStoragePathMapperTests {
    @Test("Maps Navidrome Report Real Path onto POSIX and Windows UNC SMB share prefixes")
    func mapsNavidromeToSMBAndUNCPaths() {
        let navidromePath = "/music/2025/Tommee Profitt - Spiral.m4a"

        // POSIX share-relative storage prefix
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: navidromePath,
                serverPrefix: "/music",
                storagePrefix: "/Library"
            ) == "/Library/2025/Tommee Profitt - Spiral.m4a"
        )

        // Full Windows UNC share path pasted from NAS / Feishin setup (#649)
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: navidromePath,
                serverPrefix: "/music/",
                storagePrefix: #"\\192.168.1.200\Music\Library"#
            ) == "/Library/2025/Tommee Profitt - Spiral.m4a"
        )

        // Mapped Windows drive letter prefix
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: navidromePath,
                serverPrefix: "/music",
                storagePrefix: #"M:\Library"#
            ) == "/Library/2025/Tommee Profitt - Spiral.m4a"
        )

        // Empty storage prefix maps directly to share root
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: navidromePath,
                serverPrefix: "/music",
                storagePrefix: ""
            ) == "/2025/Tommee Profitt - Spiral.m4a"
        )
    }

    @Test("Rejects non-matching server prefix and path traversal attempts")
    func rejectsMismatchedPrefixAndTraversal() {
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: "/other/2025/song.flac",
                serverPrefix: "/music",
                storagePrefix: "/Library"
            ) == nil
        )
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: "/music/../secret/song.flac",
                serverPrefix: "/music",
                storagePrefix: "/Library"
            ) == nil
        )
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: "/music/2025/song.flac",
                serverPrefix: "/music",
                storagePrefix: "/Library/../etc"
            ) == nil
        )
        #expect(
            LinkedStoragePathMapper.map(
                serverPath: "",
                serverPrefix: "/music",
                storagePrefix: "/Library"
            ) == nil
        )
    }

    @Test("Config encodes and decodes cleanly")
    func configCodableRoundTrip() throws {
        let config = SubsonicLinkedStorageConfig(
            subsonicSourceID: "sub-1",
            storageSourceID: "smb-1",
            serverPrefix: "/music",
            storagePrefix: "/Library"
        )
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(SubsonicLinkedStorageConfig.self, from: data)
        #expect(decoded == config)
    }
}
