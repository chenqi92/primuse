import CryptoKit
import Foundation
import PrimuseKit

extension MetadataAssetStore {
    func publishUserLyricsSyncIfNeeded(forSongID songID: String) {
        guard publishesUserLyricsSync else { return }
        let state: UserLyricsDocumentState?
        if let exported = exportableUserLyricsState(forSongID: songID) {
            state = exported
        } else {
            state = .lifted(updatedAt: Date().timeIntervalSince1970)
        }
        Task { @MainActor in
            UserLyricsSyncStore.shared.recordLocalDocumentChange(songID: songID, state: state)
        }
    }

    /// 将 iCloud 同步收到的用户歌词修改落入本机缓存与选择记录（不再反向触发本地同步上报）。
    @discardableResult
    func applySyncedUserLyrics(_ document: UserLyricsDocumentState, forSongID songID: String) -> Bool {
        guard lyricsMutationReservations[songID] == nil else { return false }
        let updatedDate = Date(timeIntervalSince1970: document.updatedAt)

        switch document.kind {
        case .saved:
            guard let lines = document.decodedLines(),
                  !lines.isEmpty,
                  !LossyDecodedLyricsRepair.isDamaged(lines),
                  let encoded = try? encoder.encode(lines) else {
                return false
            }
            clearSourceLyricsAbsence(songID: songID)
            let fileURL = lyricsDirectoryURL.appendingPathComponent(hashedFileName(for: songID, pathExtension: "json"))
            let previousDocument = cachedLyrics(forSongID: songID)
            var sources = lyricsSourceCollection(forSongID: songID)
            sources.record(
                lines,
                replacing: previousDocument,
                handling: .remember,
                normalize: Self.normalizedCachedLyrics
            )
            _ = storeLyricsSourceCollection(sources, forSongID: songID)

            if var currentPrefs = lyricsVersionPreferences(forSongID: songID) {
                currentPrefs.cleared = false
                currentPrefs.selectedID = nil
                currentPrefs.selectedLines = []
                currentPrefs.removedDocuments.remove(LyricsVersionPreferences.documentKey(lines))
                try? setLyricsVersionPreferences(currentPrefs, forSongID: songID)
            }
            do {
                try encoded.write(to: fileURL, options: .atomic)
            } catch {
                return false
            }
            let normalizedFingerprint = cachedLyrics(forSongID: songID)
                .map { LyricsDocumentFingerprint(lines: $0).rawValue }
                ?? Self.lyricsFingerprint(lines)
            var choice = LyricsUserChoicePolicy.choice(
                afterUserWriteOf: normalizedFingerprint,
                sourceFingerprint: document.savedSourceFingerprint,
                replacing: nil,
                previous: userLyricsChoice(forSongID: songID)
            )
            choice.updatedAt = updatedDate
            storeUserLyricsChoice(choice, forSongID: songID)
            Self.postLyricsCached(songID: songID, lines: lines)
            Self.postLyricsDidChangeOnMain(songID: songID)
            return true

        case .cleared:
            _ = invalidateLyricsCache(forSongID: songID)
            if var version = lyricsVersionPreferences(forSongID: songID) {
                version.cleared = true
                version.selectedID = nil
                version.selectedLines = []
                try? setLyricsVersionPreferences(version, forSongID: songID)
            }
            var choice = LyricsUserChoicePolicy.choice(
                afterUserClear: userLyricsChoice(forSongID: songID)
            )
            choice.updatedAt = updatedDate
            storeUserLyricsChoice(choice, forSongID: songID)
            Self.postLyricsDidChangeOnMain(songID: songID)
            return true

        case .lifted:
            if var version = lyricsVersionPreferences(forSongID: songID), version.cleared {
                version.cleared = false
                try? setLyricsVersionPreferences(version, forSongID: songID)
            }
            if var choice = userLyricsChoice(forSongID: songID), choice.isCleared {
                choice.isCleared = false
                choice.updatedAt = updatedDate
                storeUserLyricsChoice(choice, forSongID: songID)
            }
            return true
        }
    }

    /// 导出当前歌曲由用户明确保存或清空的歌词状态（用于实时同步与旧版本升级补传）。
    func exportableUserLyricsState(forSongID songID: String) -> UserLyricsDocumentState? {
        let choice = userLyricsChoice(forSongID: songID)
        let versionPrefs = lyricsVersionPreferences(forSongID: songID)
        if choice?.isCleared == true || versionPrefs?.cleared == true {
            let stamp = choice?.updatedAt.timeIntervalSince1970 ?? Date().timeIntervalSince1970
            return .cleared(updatedAt: stamp)
        }
        guard let cached = cachedLyrics(forSongID: songID), !cached.isEmpty else {
            return nil
        }
        let isExplicitUserDocument = isUserPinned(forSongID: songID)
            || versionPrefs?.selectedID != nil
            || cached.first?.documentIsLocalOverride == true
        guard isExplicitUserDocument else { return nil }
        let stamp = choice?.updatedAt.timeIntervalSince1970
            ?? cachedFileModificationTime(forSongID: songID)
            ?? Date().timeIntervalSince1970
        return UserLyricsDocumentState.saved(
            lines: cached,
            savedSourceFingerprint: choice?.savedSourceFingerprint,
            updatedAt: stamp
        )
    }

    /// 扫描歌词缓存目录中可能带有用户修改记录的散列文件名前缀（64 位十六进制），不接触整库模型。
    nonisolated func candidateLegacyUserLyricsStems(limit: Int = 2_000) -> Set<String> {
        let fm = FileManager.default
        var stems: Set<String> = []

        if let names = try? fm.contentsOfDirectory(atPath: lyricsDirectoryURL.path) {
            for name in names where name.hasSuffix(".choice.json") {
                let stem = String(name.dropLast(".choice.json".count))
                if Self.isHexStem(stem) { stems.insert(stem) }
                if stems.count >= limit { return stems }
            }
            var inspectedJSON = 0
            for name in names where name.hasSuffix(".json")
                && !name.hasSuffix(".choice.json")
                && !name.hasSuffix(".sources.json")
                && !name.hasSuffix(".embedded.json") {
                let stem = String(name.dropLast(".json".count))
                guard Self.isHexStem(stem), !stems.contains(stem) else { continue }
                inspectedJSON += 1
                if inspectedJSON > limit { break }
                let url = lyricsDirectoryURL.appendingPathComponent(name)
                if let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                   let raw = String(data: data.prefix(512), encoding: .utf8),
                   raw.contains("\"documentIsLocalOverride\":true") {
                    stems.insert(stem)
                    if stems.count >= limit { return stems }
                }
            }
        }

        let choicesDir = lyricsDirectoryURL.deletingLastPathComponent()
            .appendingPathComponent("lyrics-choices", isDirectory: true)
        if let names = try? fm.contentsOfDirectory(atPath: choicesDir.path) {
            for name in names where name.hasSuffix(".json") {
                let stem = String(name.dropLast(".json".count))
                if Self.isHexStem(stem) { stems.insert(stem) }
                if stems.count >= limit { return stems }
            }
        }
        return stems
    }

    private func cachedFileModificationTime(forSongID songID: String) -> TimeInterval? {
        let url = lyricsDirectoryURL.appendingPathComponent(hashedFileName(for: songID, pathExtension: "json"))
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
    }

    private nonisolated static func isHexStem(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
    }

    private nonisolated static func postLyricsDidChangeOnMain(songID: String) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .primuseLyricsDidChange, object: songID)
        }
    }
}
