import Foundation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private final class AppleCatalogSameOriginDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "itunes.apple.com" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

actor SongStreamingLinkResolver {
    static let shared = SongStreamingLinkResolver()

    private let session: URLSession
    private let quotaRegistry: RequestQuotaRegistry
    private var cache: BoundedAppleMusicLinkCache
    private var inFlight: [String: Task<AppleMusicTrackMatch?, Never>] = [:]

    init(
        session: URLSession? = nil,
        quotaRegistry: RequestQuotaRegistry = .shared,
        cacheCapacity: Int = 32
    ) {
        self.quotaRegistry = quotaRegistry
        self.cache = BoundedAppleMusicLinkCache(capacity: cacheCapacity)
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 10
            configuration.httpShouldSetCookies = false
            configuration.httpCookieAcceptPolicy = .never
            configuration.httpAdditionalHeaders = [
                "User-Agent": "Primuse/1.0",
                "Accept": "application/json"
            ]
            self.session = URLSession(
                configuration: configuration,
                delegate: AppleCatalogSameOriginDelegate(),
                delegateQueue: nil
            )
        }
    }

    func resolveAppleMusicMatch(
        title: String,
        artist: String?,
        album: String?,
        duration: TimeInterval?,
        preferredRegion: String? = Locale.current.region?.identifier
    ) async -> AppleMusicTrackMatch? {
        guard let key = SongStreamingLinkPolicy.cacheKey(
            title: title,
            artist: artist,
            album: album,
            duration: duration
        ) else {
            return nil
        }

        if let cached = cache.lookup(key) {
            switch cached {
            case .matched(let match):
                return match
            case .notFound:
                return nil
            }
        }

        if let existing = inFlight[key] {
            return await existing.value
        }

        guard let searchURL = SongStreamingLinkPolicy.appleCatalogSearchURL(
            title: title,
            artist: artist,
            preferredRegion: preferredRegion
        ), let quota = RequestQuota.appleCatalog(for: searchURL) else {
            return nil
        }

        if await quotaRegistry.isCoolingDown(for: quota) {
            return nil
        }

        let session = self.session
        let quotaRegistry = self.quotaRegistry
        let task = Task<AppleMusicTrackMatch?, Never> {
            do {
                let (data, _) = try await quotaRegistry.execute(
                    for: quota,
                    replay: .idempotent,
                    timeout: 12
                ) {
                    try await session.data(from: searchURL)
                }
                guard !Task.isCancelled else { return nil }
                let match = SongStreamingLinkPolicy.bestAppleMusicMatch(
                    from: data,
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration
                )
                await self.recordResolvedOutcome(
                    match.map(BoundedAppleMusicLinkCache.CachedOutcome.matched) ?? .notFound,
                    for: key
                )
                return match
            } catch {
                await self.clearInFlight(for: key)
                return nil
            }
        }

        inFlight[key] = task
        return await task.value
    }

    private func recordResolvedOutcome(
        _ outcome: BoundedAppleMusicLinkCache.CachedOutcome,
        for key: String
    ) {
        cache.store(outcome, for: key)
        inFlight[key] = nil
    }

    private func clearInFlight(for key: String) {
        inFlight[key] = nil
    }
}

enum SongStreamingShareVisibilityPolicy {
    @MainActor
    static func isSupported(song: Song, isMusic: Bool) -> Bool {
        guard isMusic, !song.isStreamDescriptor else { return false }
        return SongStreamingLinkPolicy.searchQuery(title: song.title, artist: song.artistName) != nil
    }
}

struct SongStreamingLinksShareSection: View {
    private struct LookupTrigger: Equatable {
        let songID: String
        let isExpanded: Bool
    }

    let song: Song

    @Environment(MusicLibrary.self) private var library
    @State private var isExpanded = false
    @State private var appleMusicMatch: AppleMusicTrackMatch?
    @State private var isResolvingAppleMusic = false
    @State private var copiedProvider: SongStreamingProvider?
    @State private var copyResetTask: Task<Void, Never>?

    private var artistName: String? {
        let resolved = library.artistDisplayName(for: song) ?? song.artistName
        let trimmed = resolved?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private var isVisible: Bool {
        SongStreamingShareVisibilityPolicy.isSupported(
            song: song,
            isMusic: SpokenWordStore.shared.isMusic(song)
        )
    }

    var body: some View {
        if isVisible {
            Section {
                DisclosureGroup(isExpanded: $isExpanded) {
                    ForEach(SongStreamingProvider.allCases) { provider in
                        if let url = resolvedURL(for: provider) {
                            providerRow(provider: provider, url: url)
                        }
                    }
                } label: {
                    Label("share_streaming_links_action", systemImage: "music.note.list")
                }
            } header: {
                Text("share_streaming_links_section")
            }
            .task(id: LookupTrigger(songID: song.id, isExpanded: isExpanded)) {
                await resolveAppleMusicIfNeeded()
            }
            .onDisappear {
                copyResetTask?.cancel()
            }
        }
    }

    @ViewBuilder
    private func providerRow(provider: SongStreamingProvider, url: URL) -> some View {
        let isCopied = copiedProvider == provider
        HStack(spacing: 12) {
            Link(destination: url) {
                Text(providerTitle(provider))
                    .lineLimit(1)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            if provider == .appleMusic, isResolvingAppleMusic {
                ProgressView()
                    .controlSize(.small)
            }
            Spacer(minLength: 8)
            Button {
                copyToPasteboard(url: url, provider: provider)
            } label: {
                Label(
                    isCopied ? "share_link_copied" : "share_copy_link",
                    systemImage: isCopied ? "checkmark" : "doc.on.doc"
                )
                .labelStyle(.iconOnly)
                .foregroundStyle(isCopied ? .green : .accentColor)
                .frame(minWidth: 28, minHeight: 28)
            }
            .buttonStyle(.borderless)

            ShareLink(item: url, subject: Text(verbatim: song.title)) {
                Label("server_share_system_share", systemImage: "square.and.arrow.up")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 28, minHeight: 28)
            }
            .buttonStyle(.borderless)
        }
    }

    private func resolvedURL(for provider: SongStreamingProvider) -> URL? {
        if provider == .appleMusic, let direct = appleMusicMatch?.url {
            return direct
        }
        #if os(iOS)
        let useSpotifyAppSearch = true
        #else
        let useSpotifyAppSearch = false
        #endif
        return SongStreamingLinkPolicy.searchURL(
            for: provider,
            title: song.title,
            artist: artistName,
            useSpotifyAppSearch: useSpotifyAppSearch
        )
    }

    private func providerTitle(_ provider: SongStreamingProvider) -> LocalizedStringKey {
        switch provider {
        case .appleMusic:
            "playlist_import_platform_apple_music"
        case .youtubeMusic:
            "share_platform_youtube_music"
        case .spotify:
            "playlist_import_platform_spotify"
        case .deezer:
            "playlist_import_platform_deezer"
        case .netease:
            "playlist_import_platform_netease"
        case .qqMusic:
            "playlist_import_platform_qqmusic"
        }
    }

    @MainActor
    private func resolveAppleMusicIfNeeded() async {
        guard isExpanded else { return }
        if appleMusicMatch != nil { return }
        isResolvingAppleMusic = true
        defer { isResolvingAppleMusic = false }

        let match = await SongStreamingLinkResolver.shared.resolveAppleMusicMatch(
            title: song.title,
            artist: artistName,
            album: song.albumTitle,
            duration: song.duration > 0 ? song.duration : nil
        )
        guard !Task.isCancelled else { return }
        appleMusicMatch = match
    }

    private func copyToPasteboard(url: URL, provider: SongStreamingProvider) {
        #if os(iOS)
        UIPasteboard.general.string = url.absoluteString
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        #endif

        copiedProvider = provider
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            if copiedProvider == provider {
                copiedProvider = nil
            }
        }
    }
}
