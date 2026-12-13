#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// 曲库里有没有可见的有声内容、有没有可见的本机播客单集(`TVStore.hasSpokenWordSongs`、`hasLocalPodcastSongs`):
/// 顶栏(侧栏)的「有声」页签在不在、第一次有本机播客时把播客页亮出来一次、播客页的空态都看它们。
///
/// 以前 `TVRoot` 每求值一次都在主线程上问一遍目录(各 49–84 ms,冷启动那一连串重画里一遍遍地问)。现在照
/// `TVHomeLibrarySummary` 的样子:按目录修订在主线程外把两项一起读好,body 只读答案;目录变了先给上一份,新的落地
/// 再换;同一时刻只有一份在读。读的还是以前同步读的那个目录句柄(`caughtUpCatalog`,曲库还在发布时也有)。
/// 这次启动一份都还没读到时用上次记下的那一份(按曲库所在的目录记,换了曲库不拿来用):顶栏不会先少一页、读到了再
/// 多出来。一份都没记过(装好后头一次、换了曲库)时当作没有,与目录还没跟上时一样,读到了才出现。
@MainActor
@Observable
final class TVLibraryContentPresence {
    private(set) var answer: Answer?
    @ObservationIgnored private var requested: Token?
    /// 这一版目录上没读出来:不在每次重画时反复重读,目录一变再读。
    @ObservationIgnored private var failed: Token?
    /// 上次记下的那一份(第一次用到时从 UserDefaults 取),与读到新的一份以后记下的。
    @ObservationIgnored private var remembered: Remembered?
    @ObservationIgnored private var loadedRemembered = false
    /// 这个曲库记在哪个键下(`libraryKey(_:)`,一个 `TVStore` 只有一个曲库,算一次)。
    @ObservationIgnored private var libraryKeyCache: (library: ObjectIdentifier, key: String)?

    init() {}
}

extension TVLibraryContentPresence {
    struct Flags: Equatable, Sendable {
        var hasSpokenWord: Bool
        var hasLocalPodcasts: Bool

        static let empty = Flags(hasSpokenWord: false, hasLocalPodcasts: false)

        /// 以前在主线程上问的那两句(`LibraryCatalog.containsSongs`),一次读完。
        nonisolated static func read(_ catalog: LibraryCatalog) throws -> Flags {
            Flags(
                hasSpokenWord: try catalog.containsSongs(LibrarySongScope(kinds: [.spokenWord])),
                hasLocalPodcasts: try catalog.containsSongs(LibrarySongScope(kinds: [.podcast]))
            )
        }
    }

    struct Token: Equatable, Sendable {
        let host: ObjectIdentifier
        let songs: UInt64
    }

    struct Answer: Equatable, Sendable {
        let token: Token
        let flags: Flags
    }

    /// 记下的那一份:哪个曲库(`libraryKey(_:)`)、两项各是什么。
    struct Remembered: Equatable {
        let library: String
        let flags: Flags
    }

    static let defaultsKey = "tv.libraryContentPresence.v1"

    /// body 里调用:这一版目录的答案,或新的一版还在读时的上一份;这次启动一份都还没读到时是上次记下的那一份,
    /// 也没有就当作没有。对不上当前这一版目录时在主线程外读,读完 `answer` 一变,读了它的视图重画。
    func flags(library: MusicLibrary, defaults: UserDefaults) -> Flags {
        let last = answer
        guard let host = library.catalogHost else {
            return last?.flags ?? remembered(library: library, defaults: defaults)?.flags ?? .empty
        }
        let token = Token(host: ObjectIdentifier(host), songs: host.revisions.songs)
        // 换了一个曲库(不会发生在同一个 `TVStore` 上)时不拿别的曲库的答案。
        let usable = last?.token.host == token.host ? last : nil
        if let usable, usable.token == token { return usable.flags }
        if failed != token, requested == nil, host.mirror.caughtUpCatalog != nil {
            requested = token
            Task { [weak self] in
                await self?.read(library: library, host: host, defaults: defaults, startingAt: token)
            }
        }
        return usable?.flags ?? remembered(library: library, defaults: defaults)?.flags ?? .empty
    }

    private func read(library: MusicLibrary, host: LibraryCatalogHost, defaults: UserDefaults, startingAt first: Token) async {
        var token = first
        defer { requested = nil }
        while true {
            guard let catalog = host.mirror.caughtUpCatalog else { return }
            let flags: Flags?
            do {
                flags = try await Task.detached(priority: .userInitiated) { try Flags.read(catalog) }.value
            } catch {
                plog("TV library content presence read failed (\(error))")
                flags = nil
            }
            guard let flags else {
                failed = token
                return
            }
            if answer?.token.host != token.host || (answer?.token.songs ?? 0) < token.songs {
                answer = Answer(token: token, flags: flags)
                remember(flags, library: library, defaults: defaults)
            }
            guard Self.currentToken(host) != token else { return }
            await Self.settle(host)
            token = Self.currentToken(host)
            requested = token
        }
    }

    private static func currentToken(_ host: LibraryCatalogHost) -> Token {
        Token(host: ObjectIdentifier(host), songs: host.revisions.songs)
    }

    /// 目录又变了:等它停下 300 毫秒再读(扫描入库时一批一变),一直在变时至多等 3 秒。
    private static func settle(_ host: LibraryCatalogHost) async {
        for _ in 0..<10 {
            let seen = host.revisions.songs
            try? await Task.sleep(for: .milliseconds(300))
            if host.revisions.songs == seen { return }
        }
    }

    // MARK: 上次记下的那一份

    /// 曲库所在的目录,去掉主目录那一截(App 更新后主目录的路径会变,目录在里面的位置不变):换了曲库,记下的不拿来用。
    nonisolated static func libraryKey(storageDirectory: URL, home: String = NSHomeDirectory()) -> String {
        let directory = storageDirectory.standardizedFileURL.path
        let base = URL(fileURLWithPath: home, isDirectory: true).standardizedFileURL.path
        guard directory.hasPrefix(base + "/") else { return directory }
        return String(directory.dropFirst(base.count + 1))
    }

    private func libraryKey(_ library: MusicLibrary) -> String {
        let id = ObjectIdentifier(library)
        if let cached = libraryKeyCache, cached.library == id { return cached.key }
        let key = Self.libraryKey(storageDirectory: library.snapshotURL.deletingLastPathComponent())
        libraryKeyCache = (id, key)
        return key
    }

    private func remembered(library: MusicLibrary, defaults: UserDefaults) -> Remembered? {
        if !loadedRemembered {
            loadedRemembered = true
            let stored = defaults.dictionary(forKey: Self.defaultsKey)
            if let key = stored?["library"] as? String, let spokenWord = stored?["spokenWord"] as? Bool,
               let podcasts = stored?["localPodcasts"] as? Bool {
                remembered = Remembered(library: key, flags: Flags(hasSpokenWord: spokenWord, hasLocalPodcasts: podcasts))
            }
        }
        guard let remembered, remembered.library == libraryKey(library) else { return nil }
        return remembered
    }

    /// 读到的那一份记下来,下次启动第一份读到之前用;与记着的一样就不写。
    private func remember(_ flags: Flags, library: MusicLibrary, defaults: UserDefaults) {
        let entry = Remembered(library: libraryKey(library), flags: flags)
        loadedRemembered = true
        guard remembered != entry else { return }
        remembered = entry
        defaults.set(
            ["library": entry.library, "spokenWord": flags.hasSpokenWord, "localPodcasts": flags.hasLocalPodcasts],
            forKey: Self.defaultsKey
        )
    }
}
#endif
