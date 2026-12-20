import SwiftUI
import PrimuseKit

/// Open-licensed Commons portrait inside the artist profile card, always paired with its attribution.
/// Callers render it only once the cached image of this exact portrait has loaded, so the credit is never shown
/// without the photo and the photo never without the credit. It does not replace user or source artist artwork.
struct ArtistCommonsPortraitView: View {
    let portrait: ArtistCommonsPortrait
    let image: ArtistCommonsPortraitImage
    let side: CGFloat
    let font: Font
    let color: Color

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(decorative: image.cgImage, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: side * 0.14, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: String(format: String(localized: "artist_profile_portrait_credit_format"), portrait.author))
                    .lineLimit(2)
                sourceLine
            }
            .font(font)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("artistProfile.portrait")
    }

    @ViewBuilder
    private var sourceLine: some View {
        #if os(tvOS)
        Text(verbatim: "\(portrait.licenseName) \u{00B7} Wikimedia Commons")
            .lineLimit(1)
        #else
        HStack(spacing: 4) {
            if let licenseURL = portrait.licenseURL {
                Link(destination: licenseURL) {
                    Text(verbatim: portrait.licenseName).underline()
                }
            } else {
                Text(verbatim: portrait.licenseName)
            }
            Text(verbatim: "\u{00B7}")
            Link(destination: portrait.descriptionURL) {
                Text(verbatim: "Wikimedia Commons").underline()
            }
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        #endif
    }
}

/// Reloads the cached portrait whenever the record's portrait or refresh time changes.
struct ArtistCommonsPortraitTaskKey: Equatable {
    let portrait: ArtistCommonsPortrait?
    let updatedAt: Date?

    init(record: ArtistMetadataRecord?) {
        portrait = record?.portrait
        updatedAt = record?.updatedAt
    }
}

extension ArtistCommonsPortraitView {
    /// Local cache only; opening an artist page never downloads a portrait.
    static func cachedImage(for key: ArtistCommonsPortraitTaskKey) async -> ArtistCommonsPortraitImage? {
        guard let portrait = key.portrait else { return nil }
        return await ArtistCommonsPortraitLoader.shared.cachedImage(for: portrait)
    }

    /// The image belongs to the portrait currently on the record, so a stale image is never credited to another file.
    static func displayable(
        _ portrait: ArtistCommonsPortrait?,
        image: ArtistCommonsPortraitImage?
    ) -> (portrait: ArtistCommonsPortrait, image: ArtistCommonsPortraitImage)? {
        guard let portrait, let image, image.sourceURL == portrait.imageURL else { return nil }
        return (portrait, image)
    }
}
