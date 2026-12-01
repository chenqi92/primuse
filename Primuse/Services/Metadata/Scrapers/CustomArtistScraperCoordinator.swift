import Foundation
import PrimuseKit

struct CustomArtistFetchOutput: Sendable {
    var result: CustomArtistScrapeResult?
    var portraitSource: ScraperSourceConfig?
    var portraitURL: URL?
    var logoSource: ScraperSourceConfig?
    var logoURL: URL?

    var isEmpty: Bool {
        result == nil && portraitURL == nil && logoURL == nil
    }
}

/// Runs enabled user-imported custom scrapers declaring the `"artist"` capability
/// in the exact priority order configured in Scraping Settings.
actor CustomArtistScraperCoordinator {
    static let shared = CustomArtistScraperCoordinator()

    private let sourcesProvider: @MainActor @Sendable () -> [ScraperSourceConfig]
    private let configLookup: @Sendable (String) -> ScraperConfig?
    private let scraperBuilder: @Sendable (ScraperSourceConfig, ScraperConfig) -> ConfigurableScraper

    init(
        sourcesProvider: @escaping @MainActor @Sendable () -> [ScraperSourceConfig] = {
            ScraperSettings.load().enabledArtistSources
        },
        configLookup: @escaping @Sendable (String) -> ScraperConfig? = {
            ScraperConfigStore.shared.config(for: $0)
        },
        scraperBuilder: @escaping @Sendable (ScraperSourceConfig, ScraperConfig) -> ConfigurableScraper = {
            ConfigurableScraper(config: $1, cookie: ScraperSourceCookieStore.cookie(for: $0))
        }
    ) {
        self.sourcesProvider = sourcesProvider
        self.configLookup = configLookup
        self.scraperBuilder = scraperBuilder
    }

    func fetchArtist(
        name: String,
        mbid: String?,
        albums: [LibraryInsightSubject.AlbumReference],
        languageCode: String
    ) async -> CustomArtistFetchOutput {
        let sources = await MainActor.run { sourcesProvider() }
        guard !sources.isEmpty else { return CustomArtistFetchOutput() }

        var output = CustomArtistFetchOutput()
        var currentMBID = mbid

        for source in sources {
            guard !Task.isCancelled else { break }
            guard case .custom(let configID) = source.type,
                  let config = configLookup(configID),
                  config.isDeleted != true,
                  config.artist != nil else { continue }

            let scraper = scraperBuilder(source, config)
            if await scraper.isCoolingDown() { continue }

            guard let fetched = try? await scraper.fetchArtist(
                name: name,
                mbid: currentMBID,
                albums: albums,
                languageCode: languageCode
            ) else { continue }

            if currentMBID == nil, let discovered = fetched.musicBrainzID {
                currentMBID = discovered
            }

            if output.portraitURL == nil, let portrait = fetched.effectivePortraitURL {
                output.portraitURL = portrait
                output.portraitSource = source
            }
            if output.logoURL == nil, let logo = fetched.logoURL {
                output.logoURL = logo
                output.logoSource = source
            }

            output.result = Self.combine(existing: output.result, incoming: fetched)

            if output.portraitURL != nil,
               output.logoURL != nil,
               output.result?.biography != nil,
               output.result?.origin != nil {
                break
            }
        }
        return output
    }

    private static func combine(
        existing: CustomArtistScrapeResult?,
        incoming: CustomArtistScrapeResult
    ) -> CustomArtistScrapeResult {
        guard var base = existing else { return incoming }
        if base.name == nil { base.name = incoming.name }
        if base.musicBrainzID == nil { base.musicBrainzID = incoming.musicBrainzID }
        if base.portraitURL == nil { base.portraitURL = incoming.portraitURL }
        if base.backgroundURL == nil { base.backgroundURL = incoming.backgroundURL }
        if base.logoURL == nil { base.logoURL = incoming.logoURL }
        if base.biography == nil, let bio = incoming.biography {
            base.biography = bio
            base.sourceName = incoming.sourceName
        }
        if base.entityType == nil { base.entityType = incoming.entityType }
        if base.origin == nil { base.origin = incoming.origin }
        if base.countryCode == nil { base.countryCode = incoming.countryCode }
        if base.lifeSpan?.isEmpty != false { base.lifeSpan = incoming.lifeSpan }
        if base.members.isEmpty { base.members = incoming.members }
        if base.memberOf.isEmpty { base.memberOf = incoming.memberOf }
        if !incoming.links.isEmpty {
            var seen = Set(base.links.map(\.kind))
            for link in incoming.links where base.links.count < CustomArtistScrapePolicy.maximumLinks && seen.insert(link.kind).inserted {
                base.links.append(link)
            }
        }
        if base.similarArtistNames.isEmpty { base.similarArtistNames = incoming.similarArtistNames }
        return base
    }
}
