import Foundation
import PrimuseKit
import SwiftUI

/// MV 页在歌曲模型不在内存里时的那份 MV(S5b,6c 单元 4 U8b):可见音乐里带 MV 的歌,库内顺序,从曲库目录读
/// (`musicVideoRowList`)—— 与 `musicVideoSongs` 同一些、同一先后。页面照原来的排序排、照原来的规则挑顶上那支,
/// 所以排出来的与模型在内存里时一样。一次至多物化 `LibraryScale.maxMaterializedRows` 支;更多时、目录读不了时
/// 答不了,页面替自己占用模型,与改之前一样等装回来。
enum MusicVideoCatalogSource {
    enum Answer: Equatable {
        case songs([Song])
        case cannotAnswer

        var songs: [Song]? {
            if case .songs(let songs) = self { return songs }
            return nil
        }
    }

    @MainActor
    static func read(in library: MusicLibrary) async -> Answer {
        guard let reader = library.readableCatalogReader else { return .cannotAnswer }
        do {
            let songs: [Song] = try await reader.read { catalog in
                let rows = try catalog.musicVideoRowList()
                let slice = ContiguousArray(rows.rowids.prefix(LibraryScale.maxMaterializedRows))
                return try catalog.songs(rowids: slice)
            }
            return .songs(songs)
        } catch {
            plog("🎬 MV page: catalog read failed (\(error))")
            return .cannotAnswer
        }
    }

    /// `read` 给的那些 MV 各自的曲风、地区,按歌曲 id。目录读不了时为 nil,页面上的筛选先不能点。
    @MainActor
    static func classifications(in library: MusicLibrary) async -> [String: MusicVideoClassification]? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            let started = Date()
            let (found, waited) = try await reader.read { catalog in
                let waited = Date().timeIntervalSince(started)
                return (try catalog.musicVideoClassifications(
                    rowids: catalog.musicVideoRowList().rowids.prefix(LibraryScale.maxMaterializedRows)
                ), waited)
            }
            // 只记各种依据认出了几支、认不出的卡在哪一步,看得出该补哪一样;不记歌名。
            func tally(_ kind: (MusicVideoClassification) -> String?) -> String {
                let counts = Dictionary(grouping: found.values.compactMap(kind), by: { $0 }).mapValues(\.count)
                return counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            }
            func milliseconds(_ interval: TimeInterval) -> Int { Int(interval * 1000) }
            plog("🎬 MV page: classified \(found.count) in \(milliseconds(Date().timeIntervalSince(started))) ms (waited \(milliseconds(waited))); "
                + "style \(tally { $0.styleEvidence?.rawValue ?? "none" }); region \(tally { $0.regionEvidence?.rawValue ?? "none" }); "
                + "no style because \(tally { $0.styleGap?.rawValue })")
            return found
        } catch {
            plog("🎬 MV page: classification failed (\(error))")
            return nil
        }
    }

    @MainActor
    static func songs(in library: MusicLibrary, catalog answer: Answer?) -> [Song] {
        answer?.songs ?? library.catalogMusicVideoSongs()
    }

    @MainActor
    static func isWaiting(in library: MusicLibrary, catalog answer: Answer?) -> Bool {
        answer == nil && library.isUsable && library.catalogHost != nil
    }

    @MainActor
    static func needsTheSongModel(in library: MusicLibrary, catalog answer: Answer?) -> Bool {
        false
    }
}

extension View {
    /// 把曲库目录里的 MV 读进 `answer`,目录有变化时重读。
    func musicVideoCatalogSource(_ answer: Binding<MusicVideoCatalogSource.Answer?>) -> some View {
        modifier(MusicVideoCatalogSourceModifier(answer: answer))
    }

    /// 把这些 MV 的曲风、地区算进 `classifications`,目录有变化时重算。
    func musicVideoClassifications(_ classifications: Binding<[String: MusicVideoClassification]?>) -> some View {
        modifier(MusicVideoClassificationModifier(classifications: classifications))
    }
}

/// 目录读得了没有、读到第几版了。
private struct MusicVideoCatalogKey: Equatable {
    let isUsable: Bool
    let catalog: [UInt64]?

    @MainActor
    init(_ library: MusicLibrary) {
        isUsable = library.isUsable
        if let revisions = library.catalogHost?.revisions, revisions.isReadable {
            catalog = [revisions.songs, revisions.membership, revisions.everything]
        } else {
            catalog = nil
        }
    }
}

private struct MusicVideoClassificationModifier: ViewModifier {
    @Binding var classifications: [String: MusicVideoClassification]?
    @Environment(MusicLibrary.self) private var library

    func body(content: Content) -> some View {
        let key = MusicVideoCatalogKey(library)
        return content.task(id: key) {
            guard key.isUsable, key.catalog != nil else { return }
            if classifications != nil {
                // 比列 MV 重:连着改目录的时候多等一会儿,停下来再算。
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
            }
            let next = await MusicVideoCatalogSource.classifications(in: library)
            guard !Task.isCancelled, let next, next != classifications else { return }
            classifications = next
        }
    }
}

private struct MusicVideoCatalogSourceModifier: ViewModifier {
    @Binding var answer: MusicVideoCatalogSource.Answer?
    @Environment(MusicLibrary.self) private var library

    func body(content: Content) -> some View {
        let key = MusicVideoCatalogKey(library)
        return content.task(id: key) {
            guard key.isUsable, key.catalog != nil else { return }
            if answer?.songs != nil {
                // 扫描、补读这类连着改目录的时候停一会儿再读。
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            let next = await MusicVideoCatalogSource.read(in: library)
            guard !Task.isCancelled, next != answer else { return }
            answer = next
        }
    }
}
