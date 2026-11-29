#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit

@MainActor
enum WiFiTransferReceivedSongs {
    nonisolated static func lyricsStem(ofPath path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().path
    }

    static func songIDs(withLyricsStems stems: Set<String>, sourceID: String, library: MusicLibrary) async -> [String]? {
        guard !stems.isEmpty else { return [] }
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.read { catalog in
                try catalog.songIDs(sourceID: sourceID, wherePath: { stems.contains(lyricsStem(ofPath: $0)) })
            }
        } catch {
            plog("📡 Wi-Fi transfer lyrics lookup from the catalog failed: \(error)")
            return nil
        }
    }

    static func songIDs(sourceID: String, filePath: String, library: MusicLibrary) async -> [String]? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.songIDs(sourceID: sourceID, filePath: filePath)
        } catch {
            plog("📡 Wi-Fi transfer path lookup from the catalog failed: \(error)")
            return nil
        }
    }
}
#endif
