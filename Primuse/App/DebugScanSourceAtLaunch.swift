#if DEBUG
import Foundation
import PrimuseKit

/// 调试构建:`PRIMUSE_DEBUG_SCAN_SOURCE=<源名称或 id 前缀>`,曲库可用之后对这个源做一次完整走查(与在来源页点「重新扫描」
/// 一样)。给真机上复现「大曲库扫描期间」的卡顿与内存用:启动时源的目录没变、自动扫描不走一遍的时候,也不用碰屏幕就能触发。
@MainActor
enum DebugScanSourceAtLaunch {
    static let environmentKey = "PRIMUSE_DEBUG_SCAN_SOURCE"
    /// 按 id 前缀找源时前缀至少这么长,免得一两个字符碰巧对上别的源。
    static let minimumIDPrefixLength = 6

    /// 名字完全相同的源优先;没有时取 id 以它开头的第一个源(前缀够长才算)。找不到为 nil。
    static func matchingSource(_ query: String, in sources: [MusicSource]) -> MusicSource? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let byName = sources.first(where: { $0.name == trimmed }) { return byName }
        guard trimmed.count >= minimumIDPrefixLength else { return nil }
        return sources.first { $0.id.hasPrefix(trimmed) }
    }

    static func runIfRequested() async {
        guard let query = ProcessInfo.processInfo.environment[environmentKey] else { return }
        let services = AppServices.shared
        for _ in 0..<120 where !services.musicLibrary.isUsable {
            try? await Task.sleep(for: .seconds(1))
        }
        guard services.musicLibrary.isUsable else {
            plog("🧪 Debug: scan source — the library did not become usable")
            return
        }
        guard let source = matchingSource(query, in: services.sourcesStore.sources) else {
            plog("🧪 Debug: scan source — no source matches")
            return
        }
        let started = services.scanService.scanSource(
            source, mode: .deep, sourceManager: services.sourceManager, library: services.musicLibrary,
            sourceStore: services.sourcesStore, scraperService: services.scraperService
        )
        plog("🧪 Debug: scan source=\(LogRedactionPolicy.digest(source.id)) mode=deep started=\(started)")
    }
}
#endif
