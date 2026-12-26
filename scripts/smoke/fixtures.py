"""Build small Swift fixtures from the current app sources without starting app services."""
import os
import plistlib
import re
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
KIT = ROOT / 'PrimuseKit/Sources/PrimuseKit'
ARTWORK = ROOT / 'Primuse/Views/Components/CachedArtworkView.swift'


def setting(name, default):
    return Path(os.environ.get(name) or default)


def block(source, marker):
    start = source.find(marker)
    if start < 0:
        raise ValueError(f'Missing Swift declaration {marker!r}')
    opening = source.index('{', start)
    depth = 1
    for pos in range(opening + 1, len(source)):
        depth += (source[pos] == '{') - (source[pos] == '}')
        if depth == 0:
            return source[start:pos + 1]
    raise ValueError(f'Unclosed Swift block {marker!r}')


def watch_connection(output):
    stores = ROOT / 'PrimuseWatch/Stores'
    source = (stores / 'WatchPlayerStore.swift').read_text()
    offline = (stores / 'WatchOfflinePlayer.swift').read_text()
    context = (stores / 'WatchPlayerStore+SpokenWordEffects.swift').read_text()
    # Keep the observable store and its real lifecycle, stopping at the system I/O boundary.
    fields = source[source.index('@MainActor\n@Observable'):source.index('    override init()')]
    methods = [
        'private var updatesPlaybackInterface:', 'var isOfflinePlayback:', 'var hasSong:',
        'private var desiredTickerInterval:', 'private func extrapolateCurrentTimeOnce(', 'private func refreshTicker(',
        'func setActive(', 'func returnToPhone(', 'private func setReachable(',
        'private func refreshConnectionPresentation(', 'fileprivate enum CoverUpdate:',
        'private func receivePhoneQueue(', 'private func presentPhoneQueue(',
        'func prepareToFinishConnectivityRefresh(', 'nonisolated private func receivePhoneState(',
        'nonisolated private static func decodeCoverUpdate(', 'nonisolated private func applyLibraryUserInfo(',
        'private func applyContext(', 'private func presentContext(',
        'private struct ComplicationKey:', 'static func isLight(',
    ]
    publish = block(source, 'private func publishComplicationIfNeeded(')
    parts = [
        block(context, 'struct DelayedWatchPlayback'), block(context, 'struct ContextSnapshot:'),
        block(offline, 'enum WatchPlaybackMode:'),
        block(offline, 'struct WatchLibrarySong:'),
        fields.replace(': NSObject, WCSessionDelegate', '')
              .replace('    private let session: WCSession?', '    private let session: WCSession? = WCSession()')
              .replace('    nonisolated let offlineStorage: WatchOfflineStorage?', ''),
        '}\nextension WatchPlayerStore {',
        *(block(source, marker) for marker in methods),
        block(source[source.rindex('nonisolated func session(', 0, source.index('didReceiveUserInfo userInfo:')):],
              'nonisolated func session('),
        publish[:publish.index('let previous = complicationTask')] + 'recordWrite(coverToWrite)\n}',
        '}',
    ]
    fixture = (HERE / 'WatchConnectionSmoke.swift').read_text()
    (output / 'WatchConnectionSmoke.swift').write_text(fixture.replace('/* PRODUCTION_STORE */', '\n'.join(parts)))


def album_artwork_layers(output):
    source = (ROOT / 'Primuse/Views/Components/StoredCoverArtView.swift').read_text()
    start = source.index('struct AlbumArtworkView: View {')
    end = source.index('/// Artist artwork keeps', start)
    fixture = (HERE / 'AlbumArtworkLayersSmoke.swift').read_text()
    memo = (ROOT / 'Primuse/Views/Components/ArtworkSongCatalogMemo.swift').read_text()
    view = '\n'.join([block(memo, 'struct ArtworkTileSongs:'),
                      block(memo, 'enum ArtworkTileSongChoice {'), source[start:end]])
    (output / 'AlbumArtworkLayersSmoke.swift').write_text(fixture.replace('/* PRODUCTION_VIEW */', view))


def album_browse_position(output):
    source_path = setting('BROWSE_SOURCE', ROOT / 'Primuse/Views/Library/AlbumGridView.swift')
    source = source_path.read_text()
    start = source.index('    @ViewBuilder\n    private var macGrid: some View {')
    end = source.index('\n    private var selectedAlbum:', start)
    actions_start = source.index('    private func openAlbum(_ album: Album)')
    actions_end = source.index('\n    private func albumsHeader(', actions_start)
    fixture = '''import SwiftUI

struct AlbumGridNavigationFixture: View {
    @State private var selectedAlbumID: String?
    let driver: AlbumBrowseDriver
    let grid: Bool
    private var selectedAlbum: Album? { selectedAlbumID.map { Album(id: $0) } }
    private var macAlbumOverview: some View { AlbumOverviewFixture(grid: grid, driver: driver) }
    var body: some View {
        macGrid
            .onAppear {
                driver.open = { openAlbum(Album(id: "opened-album")) }
                driver.close = closeAlbum
            }
    }
'''
    fixture += source[start:end] + '\n' + source[actions_start:actions_end] + '\n}\n'
    theme_path = ROOT / 'Primuse/Views/Mac/Theme/PrimuseTheme.swift'
    fixture += block(theme_path.read_text(), 'enum PMSpace') + '\n'
    fixture += block(source, 'struct MacAlbumGridMetrics') + '\n'
    (output / 'AlbumGridNavigationFixture.swift').write_text(fixture)
    motion = (source_path.parent.parent / 'Components/PMMotion.swift').read_text().replace('import PrimuseKit\n', '')
    (output / 'PMMotion.swift').write_text(motion)
    return [source_path, theme_path]


def album_layout(output):
    source = (ROOT / 'Primuse/Views/Library/AlbumGridView.swift').read_text()
    fixture = (HERE / 'AlbumLayoutSmoke.swift').read_text()
    fixture = fixture.replace('/* PRODUCTION_OVERVIEW */', block(source, 'private var macAlbumOverview:'))
    fixture = fixture.replace('/* PRODUCTION_BUTTONS */', '\n'.join([
        block(source, 'private var macAlbumStatusCard:'),
        '@ViewBuilder\n' + block(source, 'private func macAlbumCell('),
        block(source, 'private func macAlbumGridButton('),
        block(source, 'private func macAlbumListButton('),
        block(source, 'private func macAlbumTilePlaceholder('),
        block(source, 'private var macAlbumListRowPlaceholder:'),
    ]))
    fixture = fixture.replace('/* PRODUCTION_TILE */', block(source, 'private func macAlbumTile('))
    fixture = fixture.replace('/* PRODUCTION_ROW */', block(source, 'private func macAlbumListRow('))
    fixture = fixture.replace('/* PRODUCTION_METRICS */', block(source, 'struct MacAlbumGridMetrics') if 'struct MacAlbumGridMetrics' in source else '')
    theme = (ROOT / 'Primuse/Views/Mac/Theme/PrimuseTheme.swift').read_text()
    fixture = fixture.replace('/* PRODUCTION_SPACING */', block(theme, 'enum PMSpace'))
    (output / 'AlbumLayoutSmoke.swift').write_text(fixture)


def artwork_decode(output):
    source = (ARTWORK).read_text()
    parts = [block(source, 'private enum Bucket:'), block(source, 'private nonisolated static func bucket(for'), block(source, 'private nonisolated static func decode(')]
    parts += re.findall(r'    private nonisolated static let (?:thumb|card|full)MaxPixel: Int = \d+', source)
    fixture = (HERE / 'ArtworkDecodeSmoke.swift').read_text()
    fixture = fixture.replace('/* PRODUCTION_POLICY */', '\n'.join(parts))
    call = 'bucket(for: points, displayScale: scale)' if 'displayScale: CGFloat' in parts[1] else 'bucket(for: points)'
    fixture = fixture.replace('/* BUCKET_CALL */', call)
    animation_call = 'Self.bucket(for: size, displayScale: 2)' if 'displayScale: CGFloat' in parts[1] else 'Self.bucket(for: size)'
    animation_parts = parts[:2] + parts[3:] + ['private var bucket: Bucket { ' + animation_call + ' }', block(source, 'private var animationMaximumPixelSize:')]
    fixture = fixture.replace('/* PRODUCTION_ANIMATION_POLICY */', '\n'.join(animation_parts))
    fixture = fixture.replace('/* PRODUCTION_BUCKET */', parts[0].replace('private enum', 'enum'))
    fixture = fixture.replace('/* PRODUCTION_FALLBACK */', block(source, 'private func cachedLowerResolutionImage('))
    fixture = fixture.replace('/* PRODUCTION_INVALIDATION */', block(source, 'static func invalidateCache(for fileName:'))
    fixture = fixture.replace('/* PRODUCTION_SONG_INVALIDATION */', block(source, 'static func invalidateCache(forSongs'))
    (output / 'ArtworkDecodeSmoke.swift').write_text(fixture)


def artwork_layout(output):
    source_path = setting('ARTWORK_SOURCE', ARTWORK)
    player_path = setting('ARTWORK_PLAYER_SOURCE', ROOT / 'Primuse/Views/NowPlaying/LyricsArtworkFlight.swift')
    source = source_path.read_text()
    body_start = source.index('    var body: some View {')
    body_end = source.index('        .if(reportsArtworkImage)', body_start)
    content_start = source.index('    @ViewBuilder\n    private var coverContent: some View {')
    content_end = source.index('\n    /// body 拆出来', content_start)
    whole_start = source.index('    @ViewBuilder\n    private func wholeArtwork(')
    whole_end = source.index('\n    private func appleMusicArtworkView(', whole_start)
    conditional_start = source.index('extension View {')
    conditional_end = source.index('\n/// Keeps rapid list scrolling', conditional_start)

    fixture = '''import SwiftUI
import AppKit

typealias PlatformImage = NSImage
extension Image {
    init(platformImage: NSImage) { self.init(nsImage: platformImage) }
}

struct CachedArtworkLayoutFixture<Content: View>: View {
    var size: CGFloat? = nil
    var fillsProposedSize = false
    var fitsWholeArtwork = false
    var cornerRadius: CGFloat = 14
    let coverLayer: Content
'''
    fixture += source[body_start:body_end] + '    }\n'
    fixture += source[content_start:content_end] + '\n}\n'
    fixture += '''
struct WholeArtworkFixture: View {
    let image: PlatformImage
    var size: CGFloat? = 120
    var wholeArtworkFrameAspectRatio: CGFloat? = 0.75
    var body: some View { wholeArtwork(image) }
'''
    fixture += source[whole_start:whole_end] + '\n}\n'
    fixture += source[conditional_start:conditional_end]
    (output / 'CachedArtworkLayoutFixture.swift').write_text(fixture)

    player = player_path.read_text()
    shadow_path = player_path.with_name('LyricsCoverShadowSprite.swift')
    soft_path = player_path.with_name('ArtworkCardSoftLook.swift')
    soft = soft_path.read_text()
    viewport_path = source_path.with_name('UncroppedArtwork.swift')
    viewport = viewport_path.read_text()
    focus = (KIT / 'Artwork/LockScreenMotionArtworkPolicy.swift').read_text()
    framing = (KIT / 'Artwork/FullScreenArtworkFraming.swift').read_text()
    fixture = '\n'.join([
        shadow_path.read_text(),
        viewport[viewport.index('private struct ArtworkContentViewportKey:'):viewport.index('/// Keep rectangular covers intact')],
        block(focus, 'public struct LockScreenWallpaperFocus:'),
        'enum FullScreenArtworkFraming {\n' + block(framing, 'public static func window(') + '\n}',
        block(soft, 'struct ArtworkCardSoftFlight:'),
        block(soft, 'struct ArtworkCardRim:'),
        block(soft, 'struct ArtworkCardSheen:'),
        block(soft, 'struct ArtworkCardFloat:'),
        block(player, 'struct LyricsArtworkFlight:'),
        block(player, 'private struct LyricsArtworkClipShape:'),
    ])
    fixture += '''
@MainActor
func warmArtworkShadow(side: CGFloat, cornerRadius: CGFloat) {
    _ = LyricsCoverShadowSpriteCache.image(
        side: side, cornerRadius: cornerRadius,
        shadow: .init(opacity: 1, radius: 20 * side / 320, y: 8 * side / 320), scale: 2
    )
}
'''
    (output / 'LyricsArtworkFlightFixture.swift').write_text(fixture)
    return [source_path, player_path, shadow_path, soft_path, viewport_path]


def artwork_lifetime(output):
    source = (ARTWORK).read_text()
    fixture = (HERE / 'ArtworkLifetimeSmoke.swift').read_text()
    fixture = fixture.replace('/* PRODUCTION_DISAPPEAR */', block(source, '.onDisappear {'))
    visibility = '.onScrollVisibilityChange(threshold:'
    fixture = fixture.replace('/* PRODUCTION_VISIBILITY */', block(source, visibility) if visibility in source else '')
    if 'private var decodedArtworkState' in source:
        state = '@State private var decodedArtworkState = DecodedArtworkState()\n'
        if 'private var decodedArtworkRevision' in source:
            state += '@State private var decodedArtworkRevision = 0\n'
        holder = 'final class DecodedArtworkState'
        owner = source if holder in source else ARTWORK.with_name('RenderingVisibility.swift').read_text()
        observable = re.search(r'@Observable\s+(?:fileprivate )?final class DecodedArtworkState', owner)
        state += block(source, 'private var image:') + ('\n@MainActor @Observable\n' if observable else '\n@MainActor\n')
        state += block(owner, holder)
        if holder + ': ReleaseAfterLayout' in owner:
            state += '\n@MainActor\n' + block(owner, 'class ReleaseAfterLayout')
    else:
        state = '@State private var image: PlatformImage?'
    fixture = fixture.replace('/* PRODUCTION_IMAGE_STATE */', state)
    fixture = fixture.replace('/* PRODUCTION_DISPLAYED_IMAGE */', block(source, 'private var displayedImage:'))
    helper = 'private func releaseStaticArtwork()'
    fixture = fixture.replace('/* PRODUCTION_RELEASE */', block(source, helper) if helper in source else '')
    (output / 'ArtworkLifetimeSmoke.swift').write_text(fixture)


def audiobook_layout(output):
    source_path = setting('BOOK_LAYOUT_SOURCE', ROOT / 'Primuse/Views/NowPlaying/AudiobookPlayerDesign.swift')
    source = source_path.read_text()
    start = source.index('struct AudiobookHeroRowLayout: Layout {')
    end = source.index('// MARK: - Chapter column', start)
    (output / 'Layout.swift').write_text('import SwiftUI\n' + source[start:end])


def circular_widget(output):
    source = (ROOT / 'PrimuseWidgetExtension/NowPlayingWidget.swift').read_text()
    fixture = (HERE / 'CircularWidgetSmoke.swift').read_text()
    (output / 'CircularWidgetSmoke.swift').write_text('\n'.join([
        fixture, block(source, 'struct PlaybackProgress {'),
        block(source, 'private struct AccessoryCircularNowPlaying:'),
    ]))


def scroll_view_style(output):
    source = (ROOT / 'Primuse/Views/Mac/Theme/PrimuseTheme.swift').read_text()
    start = source.index('@MainActor\nfinal class PMScrollViewStyle')
    end = source.index('// MARK: - Force-hide NSScrollView scrollers', start)
    (output / 'PMScrollViewStyle.swift').write_text('import AppKit\n' + source[start:end])


def spotlight_index(output):
    source_path = setting('SPOTLIGHT_SOURCE', ROOT / 'Primuse/Services/Library/SpotlightIndexService.swift')
    status = ROOT / 'Primuse/Services/Library/SpotlightIndexStatus.swift'
    changes = ROOT / 'Primuse/Services/Library/SpotlightIndexService+Changes.swift'
    service = '\n'.join(p.read_text().replace('import PrimuseKit\n', '') for p in (status, source_path, changes))
    service = service.replace('com.welape.yuanyin', 'org.primuse.tests.spotlight-index-smoke')
    app = (ROOT / 'Primuse/App/PrimuseApp.swift').read_text()
    anchor = ('PlaybackActivityObserver(player: playerService)' if 'PlaybackActivityObserver(player: playerService)' in app
              else '.onChange(of: playerService.isPlaybackActive)')
    observer = app.index(anchor)
    pause = app.index('} else {', observer)
    start = app.index('{', pause) + 1
    end = start
    balance = 1
    while balance:
        balance += (app[end] == '{') - (app[end] == '}')
        end += 1
    pause_body = app[start:end - 1]
    fixture = (HERE / 'SpotlightIndexSmoke.swift').read_text()
    fixture = fixture.replace('/* PRODUCTION_PLAYBACK_PAUSE */', pause_body)
    (output / 'SpotlightIndexSmoke.swift').write_text(service + '\n' + fixture)
    info = {
        'CFBundleIdentifier': 'org.primuse.tests.spotlight-index-smoke',
        'CFBundleExecutable': 'SpotlightIndexSmoke',
        'CFBundleName': 'SpotlightIndexSmoke',
        'CFBundlePackageType': 'APPL',
        'CFBundleVersion': '1',
        'LSUIElement': True,
    }
    with (output / 'SpotlightIndexSmoke.app/Contents/Info.plist').open('wb') as stream:
        plistlib.dump(info, stream)


def window_chrome(output):
    source = (ROOT / 'Primuse/App/PrimuseApp.swift').read_text()
    start = source.index('    @SceneBuilder\n    private func macAwareMainGroup')
    end = source.index('    private func injectServices', start)
    fixture = (HERE / 'WindowChromeSmoke.swift').read_text()
    (output / 'WindowChromeSmoke.swift').write_text(
        fixture.replace('    // PRODUCTION_MAIN_WINDOW_SCENE', source[start:end].rstrip())
    )
