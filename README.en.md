<p align="right"><a href="README.md">中文</a> · <strong>English</strong></p>

# Primuse

Primuse is a music player for iPhone, iPad, Mac, and Apple TV that brings music from local files, NAS devices, music and media servers, cloud drives, and Apple Music into one library. Listen to albums, follow word-timed lyrics, or sing along; subscribe to podcasts, listen to audiobooks by chapter, and save internet radio stations. Away from home, Palveni Connect lets it reach the music servers in your home. Primuse does not provide music and does not host your files.

**[Palveni Knowledge Base · Primuse user guides](https://palveni.com/en/knowledge?product=primuse)**

Start with [connecting a source and playing your first track](https://palveni.com/en/knowledge/primuse-kb-end-to-end-workflow-zh-hans). For a specific task, see [connecting a cloud drive](https://palveni.com/en/knowledge/primuse-kb-connect-cloud-drives-zh-hans), [matching lyrics and artwork](https://palveni.com/en/knowledge/primuse-kb-metadata-artwork-scraping-zh-hans), [offline downloads](https://palveni.com/en/knowledge/primuse-offline), or [troubleshooting playback](https://palveni.com/en/knowledge/primuse-kb-troubleshoot-playback-zh-hans).

<p align="center">
  <a href="https://testflight.apple.com/join/AjbPukaF">
    <img src="https://img.shields.io/badge/TestFlight-Join_Beta-0D96F6?logo=apple&logoColor=white&style=for-the-badge" alt="Join the Primuse TestFlight beta"/>
  </a>
  <a href="https://apps.apple.com/us/app/%E7%8C%BF%E9%9F%B3/id6761675450">
    <img src="https://img.shields.io/badge/App_Store-Download-007AFF?logo=apple&logoColor=white&style=for-the-badge" alt="Download on the App Store"/>
  </a>
</p>

## Contents

- [Features at a Glance](#features-at-a-glance) · [Remote Access (Palveni Connect)](#remote-access-palveni-connect) · [Screenshots](#screenshots)
- [iPhone and iPad](#iphone-and-ipad) · [macOS Desktop App](#macos-desktop-app) · [Apple TV App](#apple-tv-app) · [Apple Watch, CarPlay, and System Integration](#apple-watch-carplay-and-system-integration)
- [Music Sources](#music-sources) · [Playback and Formats](#playback-and-formats) · [Lyrics and Metadata](#lyrics-and-metadata) · [Podcasts, Audiobooks, and Karaoke](#podcasts-audiobooks-and-karaoke) · [Discovery, Radio, and Personalization](#discovery-radio-and-personalization) · [Library and Sync](#library-and-sync)
- [Community](#community) · [English changelog](Docs/CHANGELOG.en.md) · [Chinese changelog](Docs/CHANGELOG.md)
- [Building from Source](#building-from-source) · [Custom Scraping Sources](#custom-scraping-sources) · [Project Structure](#project-structure) · [Architecture](#architecture) · [License](#license)

## Features at a Glance

- **One library, many sources** — local files, Synology and QNAP, SMB/WebDAV/SFTP/NFS and other protocols, servers such as Navidrome, Jellyfin, and Plex, more than ten cloud drives, and Apple Music. [Music sources](#music-sources)
- **Reach home from anywhere** — open the music servers in your home through Palveni Connect without opening router ports, with end-to-end encryption. [Remote access](#remote-access-palveni-connect)
- **Serious playback** — a native high-fidelity decoder plus an FFmpeg compatibility path for DSD, DTS, APE, CUE images, and more; gapless playback, smart crossfades, EQ and headphone calibration, and varispeed
- **Lyrics and tidy metadata** — word-timed lyrics, duets, multiple translations and transliterations, timing editors, and lyric posters; fill in tags, lyrics, and artwork from built-in sources or your own rules
- **More than music** — podcasts, audiobooks, internet radio, and karaoke each have their own shelves and players, with smart speed, transcripts, chapters, and scoring
- **Every Apple device** — iPhone, iPad, Mac, Apple TV, Apple Watch, CarPlay, widgets, Siri, and Shortcuts
- **Your data stays yours** — iCloud sync, LAN transfer, family sharing, and library backups
- **Large libraries** — libraries of more than a hundred thousand songs start, browse, and scan smoothly

## Remote Access (Palveni Connect)

[Palveni Connect](https://github.com/chenqi92/palveni-connect) lets Primuse open the Navidrome, Jellyfin, SMB, WebDAV, or other servers in your home when you are away, without opening ports on your router and without a public address.

- **One more route for a music source.** It comes after the source's own routes (local address → public address or vendor relay → extra addresses → Palveni Connect), so at home the source keeps using its local address and the tunnel opens only when none of the others can be reached. It cannot be pinned as the only route when you choose a route by hand. The source address does not change: Primuse opens a loopback port on the device (127.0.0.1), and the existing connection goes into the tunnel through that port.
- **What it covers.** Synology, QNAP, Ugreen, ZSpace, Feiniu Music, Synology Audio Station, Jellyfin, Emby, Plex, Subsonic, Navidrome, Airsonic, gonic, Daoliyu, Songloft, Audiobookshelf, and Ting Reader, plus WebDAV, SMB, SFTP, S3, and NFS (always NFSv4 through the tunnel; sources set to NFSv3 by hand are not supported). FTP, cloud drives, local files, and Apple Music do not go through the tunnel; cloud drives and Apple Music already work away from home.
- **On every device.** iPhone, iPad, Mac, and Apple TV each sign in on their own; a source's route bar shows whether the current connection is direct or through a relay.

### Three ways to use it

In every case your home runs a **home node** (`palveni-node`, published as amd64 and arm64 Docker images), usually on the NAS. It only forwards: it needs no public IP, opens no inbound port, and forwards only the services you list in its configuration. The difference is who runs the **control server** that handles sign-in and access grants:

| Option | Suits | What to do | AI install prompt |
|---|---|---|---|
| Use the default service | You do not want to run a server | The control server is `connect.palveni.com`, run by the author of Primuse. Sign in with Primuse AI in Primuse (the built-in AI must be turned on, agreed to, and available in your region; the first sign-in creates the account), then install the home node | [A](https://github.com/chenqi92/palveni-connect#a-home-node-connectpalvenicom) |
| Host your own control server | You want to own the accounts and relays | Deploy the control server on your own machine, change the server address in Primuse to it (HTTPS required), sign in with an account created on that server, then install the home node | [C](https://github.com/chenqi92/palveni-connect#c-control-server), then [B](https://github.com/chenqi92/palveni-connect#b-home-node-your-own-control-server) |
| Add edge relays | Your own control server, with devices in different places or networks | Deploy an edge relay on another server and join it with a one-time token from the control server. Every endpoint measures its latency to each relay and uses the nearest one | [D](https://github.com/chenqi92/palveni-connect#d-edge-relay) |

Steps for the default service:

1. Open Palveni Connect on the Music Sources page (on iPhone and iPad, the **Remote Access** section at the bottom of Music Sources; on Mac, the Palveni Connect card at the bottom of Music Sources › **Manage…**; on Apple TV, the right-hand column of Music Sources) and choose **Sign In with Primuse AI**.
2. Under **Add a Node**, create a one-time enrollment key, or wait until the node starts and enter the code it shows.
3. Run the home node on the NAS and list the services to expose in `node.toml`. You can hand prompt A to an AI assistant that can run commands on the NAS; it asks for the service addresses and the enrollment method before changing anything.
4. Edit the music source and pick the node's service in its **Palveni Connect** section.

An account that signs in with a username and password can also link Primuse AI, so signing in with Primuse AI on another device opens the same account. For details, see [Deploying](https://github.com/chenqi92/palveni-connect#deploying) and [Install with an AI assistant](https://github.com/chenqi92/palveni-connect#install-with-an-ai-assistant) in the Palveni Connect README.

### How a connection is made

1. Primuse asks the control server for access to one service on a node and receives a signed grant that is valid for 10 minutes.
2. Primuse reaches the home node through a relay and sets up an end-to-end encrypted QUIC connection; inside it, both sides exchange their addresses.
3. Both sides then try to establish a direct connection. As soon as one works, the connection switches to it and the relay drops out.
4. When the network does not allow a direct connection (for example, both sides behind strict NAT), the connection stays on the relay.

There are two kinds of relay:

- **Signal relay**: always available and limited to 8 KiB/s per connection, enough to set up connections but not to carry music.
- **Data relay**: fast enough for media, off by default, enabled per account by the operator, and limited per connection (50 Mbit/s by default). Palveni Connect on the Music Sources page shows whether your account includes the data relay. Without it, music travels only over a direct connection; when the account has no data relay and a direct connection cannot be established on a network, Primuse remembers that, does not open a tunnel to that node for 10 minutes, and moves straight to the source's other routes. Changing networks, or tapping **Refresh** in Palveni Connect, retries right away.

Idle tunnels close by themselves: a tunnel with no connection for a few minutes is closed, and tunnels are also put away when Primuse is in the background and is not playing or scanning. The next use reopens them in about a second. When Primuse returns to the foreground, it reopens in the background the tunnels it used on the current network, so playback does not wait for the connection.

### Data and security

- **Content is end-to-end encrypted.** The tunnel is encrypted between Primuse and the home node. The control server and the relays see only ciphertext and hold no key that could open it.
- **The server does not know where your home is.** The control server stores neither the network addresses of home nodes nor the addresses and passwords of your services; service addresses live only in the node's own configuration.
- **Your music services still ask you to sign in.** The tunnel only provides reachability. Navidrome, SMB, WebDAV, and the others keep using their own accounts and passwords, which are used only between your devices and the services at home and are never handed to the control server. When a service uses HTTPS, its certificate is still checked against the service's own host name through the tunnel.
- **Accounts are isolated.** A node belongs to one account. Others reach it only through a share you create, limited to the shared services and its expiry.
- **Device identity stays on the device.** Each device signs in on its own, and its device key stays in that device's keychain and never syncs to other devices.

| The control server stores | It does not store |
|---|---|
| Usernames and password hashes | Anything carried by a tunnel |
| Names, platforms, and public keys of app devices and home nodes | Addresses and passwords of the services at home |
| Node names, and the ids, names, and kinds of their services | Network addresses of home nodes, public or local |
| Shares, audit entries, and when devices were last seen | Node lock keys and device certificates |

While a connection is open, the control server and relays see the address it comes from. They use it in memory for rate limits and do not store it, and logs at the default level name devices and nodes by key, never by IP address.

The control server signs access grants, so the operator, or anyone who breaks into the control server, could in principle sign a grant for a device of their own and reach a node that is not locked; a locked node accepts only devices whose certificate its owner signed. Even then they cannot read anyone else's tunnels, and your services still require their own passwords. The node lock is optional in Palveni Connect; once a node is locked, the control server can no longer grant access to it. Primuse cannot issue these certificates yet, so do not lock a node that Primuse uses for now. If you prefer not to rely on any operator, host your own control server. See [What the server can see](https://github.com/chenqi92/palveni-connect#what-the-server-can-see) and [Security model](https://github.com/chenqi92/palveni-connect#security-model).

## Screenshots

<p align="center">
  <img src="Docs/screenshots/ios/en-US/01-home.jpg" width="160" alt="Primuse across Apple devices"/>
  <img src="Docs/screenshots/ios/en-US/02-appearance.jpg" width="160" alt="Local, NAS, and cloud sources"/>
  <img src="Docs/screenshots/ios/en-US/03-songs.jpg" width="160" alt="Radio folders and tags"/>
  <img src="Docs/screenshots/ios/en-US/04-albums.jpg" width="160" alt="CarPlay, Apple Watch, and Siri"/>
  <img src="Docs/screenshots/ios/en-US/05-playlists.jpg" width="160" alt="Immersive landscape player"/>
</p>
<p align="center">
  <img src="Docs/screenshots/ios/en-US/06-search.jpg" width="160" alt="Lyric and tag editing"/>
  <img src="Docs/screenshots/ios/en-US/07-now-playing.jpg" width="160" alt="Device transfer and iCloud sync"/>
  <img src="Docs/screenshots/ios/en-US/08-lyrics.jpg" width="160" alt="Lyric poster sharing"/>
  <img src="Docs/screenshots/ios/en-US/09-sources.jpg" width="160" alt="Smart recommendations and scene-based discovery"/>
  <img src="Docs/screenshots/ios/en-US/10-equalizer.jpg" width="160" alt="Equalizer and audio effects"/>
</p>

## iPhone and iPad

- **Adaptive native UI** — tab-based navigation on iPhone with compact layouts for landscape, split-screen, and foldable cover displays; iPad adds a split-view library, a two-column player, multiple windows, and hardware keyboard shortcuts (hold ⌘ to see them all)
- **A player you can arrange** — switch between artwork, lyrics, the queue, and full-screen scenes (including Watercolor Storybook and Watercolor Theater); place buttons where you like, use the soft-light card artwork style, mark likes with a heart or a star, and add a combined like/dislike button
- **Complete mobile library** — import songs from the Files app, connect remote sources, scan folders, and search or manage playlists and saved stations across local, NAS, server, and cloud content
- **Background and system control** — background audio, Lock Screen and Control Center controls, and headset/Bluetooth buttons; turn on App Volume to let the player's volume slider go lower than the system volume, and on iPhone turn on Music Haptics to feel the beat and bass

## macOS Desktop App

The Mac client uses a native desktop layout and shares its library, music sources, playlists, and iCloud data with iPhone, iPad, and Apple TV.

<table>
  <tr>
    <td align="center"><img src="Docs/screenshots/macos/en-US/01-home.jpg" width="420" alt="macOS library"/><br/>Desktop Library and Playback</td>
    <td align="center"><img src="Docs/screenshots/macos/en-US/02-sources.jpg" width="420" alt="macOS Sources"/><br/>Source Management</td>
  </tr>
  <tr>
    <td align="center"><img src="Docs/screenshots/macos/en-US/03-songs.jpg" width="420" alt="macOS radio library"/><br/>Radio Folders and Tags</td>
    <td align="center"><img src="Docs/screenshots/macos/en-US/04-now-playing.jpg" width="420" alt="macOS desktop playback tools"/><br/>Mini Player, Menu Bar, and Desktop Lyrics</td>
  </tr>
  <tr>
    <td align="center"><img src="Docs/screenshots/macos/en-US/05-mini-player.jpg" width="420" alt="macOS immersive player"/><br/>Full-Screen Artwork, Lyrics, and Immersive Scenes</td>
    <td align="center"><img src="Docs/screenshots/macos/en-US/06-desktop-lyrics.jpg" width="420" alt="macOS lyric editor"/><br/>Lyric Editing and Word Timing</td>
  </tr>
  <tr>
    <td align="center" colspan="2"><img src="Docs/screenshots/macos/en-US/07-menu-bar.jpg" width="860" alt="macOS device transfer and iCloud sync"/><br/>Device Transfer and iCloud Sync</td>
  </tr>
</table>

### macOS-Specific Features

- **Native desktop UI** — a custom title bar, collapsible sidebar, bottom playback bar, and native tables built for large libraries; mouse side buttons, trackpad swipes, and ⌘[ / ⌘] go back and forward
- **Multiple selection** — ⌘-click, ⇧-click, or ⌘A songs in playlists, albums, artists, genres, search, and folders, then act on all of them from the context menu
- **Mini player and menu bar player** — move between a floating panel, menu bar popover, and the main window while keeping lyrics and the queue close at hand
- **Desktop lyrics** — a standalone floating lyrics window with two-line, single-line, vertical, locked, and click-through layouts
- **Keyboard shortcuts** — customizable in-app shortcuts, plus optional system-wide global shortcuts that control playback while Primuse is in the background; none are assigned by default and no Accessibility permission is needed
- **Apple Music / iTunes library import** — read accessible songs and playlists from the Music app on the Mac; readable local non-DRM files can play directly
- **Professional output control** — choose an audio output device, use application-level volume, and switch between high-fidelity and effects processing paths
- **Full library tooling** — smart playlists, duplicate cleanup, tag editing, playlist import/export, and a dedicated batch scraping window; local folders (external drives included) follow file changes and recover when a drive reconnects
- **Desktop widgets and multiple displays** — Now Playing, lyrics, statistics, and other widgets, plus large artwork and lyrics on an external display
- **DLNA casting and appearance** — discover local renderers and cast to them; light and dark modes, themes, artwork-derived colors, and alternate app icons that follow the system icon style

## Apple TV App

The Apple TV client can browse the full library, connect to multiple source types, and receive library data, credentials, and playback configuration from an iPhone over iCloud or the local network.

<table>
  <tr>
    <td align="center"><img src="Docs/screenshots/tv/en-US/01-home.jpg" width="420" alt="Apple TV Home"/><br/>Your Music on Apple TV</td>
    <td align="center"><img src="Docs/screenshots/tv/en-US/02-library.jpg" width="420" alt="Apple TV music sources"/><br/>Direct Sources and QR Transfer</td>
  </tr>
  <tr>
    <td align="center"><img src="Docs/screenshots/tv/en-US/03-playlists.jpg" width="420" alt="Apple TV radio"/><br/>Saved Radio Stations</td>
    <td align="center"><img src="Docs/screenshots/tv/en-US/04-search.jpg" width="420" alt="Apple TV synchronized lyrics"/><br/>Artwork and Synchronized Lyrics</td>
  </tr>
  <tr>
    <td align="center" colspan="2"><img src="Docs/screenshots/tv/en-US/05-now-playing.jpg" width="860" alt="Apple TV immersive player"/><br/>Full-Screen Artwork and Immersive Scenes</td>
  </tr>
</table>

### Apple TV-Specific Features

- **Whole-library browsing** — browse albums, artists, songs, playlists, and radio, with Play All and Shuffle All; the artist page section order is shared with iPhone and Mac
- **Remote and keyboard** — Siri Remote controls, an optional triple click for the previous track, and Bluetooth keyboard shortcuts
- **Direct sources** — Apple TV connects to NAS devices, media servers, and cloud drives itself, and can sign in to Palveni Connect; music stored on an iPhone and NFSv4 sources can play through the iPhone's Apple TV Relay on the same Wi-Fi
- **QR-code configuration transfer** — Apple TV displays a one-time QR code so an iPhone can send a library snapshot, music sources, and encrypted credentials over the LAN, without requiring both devices to use the same Apple ID
- **Synchronized lyrics** — load lyrics from the local cache, source sidecars, or a server, including line/word progress and translations
- **Podcasts, books, and karaoke** — select an episode, resume a book, or open the karaoke stage from the full-screen player and pair an iPhone microphone
- **Top Shelf and languages** — publish recent items and albums on the tvOS Home screen with deep links back into them; 16 interface languages, including English, Simplified Chinese, and Traditional Chinese

> tvOS also includes the FFmpeg compatibility path for formats such as WMA, DTS, and TrueHD that the system decoder does not support natively. Playback paths depend on the source type, available credentials, and relay settings.

## Apple Watch, CarPlay, and System Integration

- **Apple Watch** — control playback on iPhone, select a track, or seek from your wrist, or transfer selected songs for offline playback; on supported models, double tap plays or pauses; complications show the current playback state
- **CarPlay** — browse recents, playlists (in the order chosen on the phone), albums, audiobooks, and podcast smart playlists; tap the audio info to see the quality, pick a bit rate, or go to the album or artist; show a quality badge or the audio specs in the corner, and customize the buttons at the bottom of the player
- **Home Screen widgets** — Now Playing, Quick Access, Lyrics, Listening Statistics, Music Sources, Year in Review, and a Favorites widget that opens albums, artists, playlists, and audiobooks in your favorites order
- **Control Center widgets** — play/pause, shuffle, previous, and next controls on iOS
- **Siri and Shortcuts** — playback, shuffle, and track navigation; spoken-word pause shortening and voice enhancement, and podcast smart playlists, are also available in Shortcuts
- **Spotlight** — index songs, albums, and artists so system search can open them directly
- **System playback experience** — Lock Screen and Control Center media controls (including shuffle, repeat, and spoken-word speed), headset/Bluetooth controls, AirPlay, external displays, and media keys

## Music Sources

| Category | Sources |
|----------|---------|
| Local and Apple Music | Files imported on iPhone or iPad, local folders and the Music library on Mac, the Apple Music library and catalog |
| NAS and file protocols | Synology DSM, QNAP, SMB/CIFS, WebDAV, FTP/FTPS, SFTP, NFS, S3, UPnP/DLNA |
| Music servers | Subsonic / OpenSubsonic, Navidrome, Airsonic, Gonic, ZSpace Music, Feiniu Music, DaoLiYu, Songloft, Synology Audio Station |
| Media and spoken-word servers | Jellyfin, Emby, Plex, Audiobookshelf, Ting Reader |
| Cloud drives | 115, 123 Cloud Drive, Baidu Netdisk, Aliyun Drive, Guangya Cloud, Google Drive, OneDrive, Dropbox, Drime, InfiniCLOUD, pCloud |

Scan selected folders on a file source, incrementally or in full, or browse the catalog on a music server. With server search turned on, a search also queries your servers live, and songs that are not yet in your library can play right away. Choose the music-service connector for ZSpace Music, Feiniu Music, or Synology Audio Station, and choose SMB or WebDAV to browse shared folders on the same NAS. Enable sources and configure sync per device to give your phone and TV different libraries. [Guide to source types and connections](https://palveni.com/en/knowledge/primuse-supported-source-types)

**Routes and connections.** A source can have several routes: local, public, a vendor service (Synology QuickConnect IDs and Feiniu FN IDs can be entered directly), and other addresses. Routes can be renamed, chosen automatically, or switched with a tap; [Palveni Connect](#remote-access-palveni-connect) is the last route. Before connecting to a media server over a local address, Primuse checks that it is the same server as before and does not send credentials otherwise. Navidrome and other Subsonic-style servers accept custom HTTP headers for access gateways that require them. Supported servers offer a separate transcoding quality for cellular playback, and transcoded streams start playing while they download. Passwords and OAuth credentials are stored in Keychain.

**Caching, offline listening, and write-back.** Primuse clears playback cache according to the size limit you set; choose an offline download to keep a track for a trip, even after clearing the cache. Offline Mode can be turned on for everything or for one source, playing only downloaded, cached, or local audio. Folders in iCloud Drive and other file providers can be downloaded and kept downloaded. Writable file sources can store lyrics and artwork next to the audio, and Synology and SFTP sources can rename files. The system player handles tracks from the Apple Music catalog. [Offline downloads and caching](https://palveni.com/en/knowledge/primuse-offline)

## Playback and Formats

- **Dual decoding paths** — a native high-fidelity engine handles common formats, while the FFmpeg compatibility path on iPhone, iPad, Mac, and Apple TV covers formats that system decoders do not handle reliably
- **Broad format support** — MP3, AAC/M4A, ALAC, FLAC, WAV/AIFF, APE, WavPack, OGG/Opus, WMA, TTA, TAK, Musepack, Shorten, Speex, QOA, DSF/DFF, AC-3, E-AC-3, MLP/TrueHD, and more
- **Full-album files and disc images** — play individual CUE tracks with their titles, boundaries, and ReplayGain; Primuse also reads SACD ISO, DVD-Audio images, and audio files inside data ISOs
- **DTS and DSD** — `.dts` / DTS-HD and DTS-CD inside WAV containers; DSD plays in Automatic, PCM, or DoP mode
- **Gapless and crossfade** — gapless playback, 1–12 second crossfades, silence skipping, and next-track prewarming; smart crossfades adapt to how one song ends and the next begins, consecutive album tracks can stay gapless, and you can save a fixed transition (mix point, length, and fade shape) between two songs
- **Playback controls** — ReplayGain, playback speed, varispeed (speed and pitch together, with Slowed and Nightcore presets and semitone alignment), sample-rate matching, and the sleep timer; A–B repeat for a passage and medley mode for excerpts from several tracks
- **Shuffle and queue** — shuffle can favor frequently or rarely played songs and artists while avoiding runs of the same artist and recent repeats; the queue can keep its original order; start a song radio from the player, using the server's similar-songs API where available
- **Equalizer and headphone calibration** — adjust the EQ, apply an AutoEQ headphone profile, and select presets by output device; compression, limiting, and reverb are also available. [Audio effects and output guide](https://palveni.com/en/knowledge/primuse-kb-audio-effects-and-output-zh-hans)
- **Music videos and multiple audio tracks** — discover same-name MP4/M4V/MOV sidecars, play music videos embedded in a song, switch to other audio tracks in the file such as an instrumental, and play a video without a matching audio file as a standalone music video
- **Mixed-source queues** — local, NAS, cloud, server, and Apple Music tracks stay in one queue, with Primuse handling transitions across sources

## Lyrics and Metadata

- **Embedded data and sidecars** — read audio tags, embedded artwork, same-name/folder artwork, ID3 SYLT synchronized lyrics, `.lrc` / `.elrc` / `.lys` / `.yrc` / `.qrc` / `.vtt` / `.srt` / TTML lyrics, and same-name music videos
- **Line- and word-synchronized lyrics** — standard LRC, enhanced word timing, `offset`, duets, harmony lines, translations, and romanization, with tap to seek, automatic follow after manual browsing, and display across iOS, macOS, tvOS, and Watch; when lyrics carry several languages or translations, switch per song and toggle translation and transliteration separately
- **Translation and lyric recognition** — use system translation or a downloaded offline model and cache results by language; lyric recognition runs on the device with a choice of sung language, and its result opens directly as editable LRC
- **Lyric editing and sharing** — time lines or words, change single words, and edit TTML source; the timing panel has a ruler, Tap to Sync, and Auto Align to the vocals; save as a new version, manage embedded lyric versions one by one, and save to a lyric file or audio tags; select lines to create a poster, video, or Live Photo
- **Scraping** — built-in iTunes Search, MusicBrainz, LRCLIB, and the AMLL word-timed lyrics database; the results page queries several sources at once and shows results as they arrive, lets you pick field by field, writes in the background, and reports artwork, lyrics, and tags separately; batch scraping has progress, cancellation, and failure details
- **Tags** — edit tags and embedded pictures one by one; when a source cannot be written, edits are kept on the device; when a file changed elsewhere, Primuse rereads it first and lets you resolve conflicts; local files changed by other apps refresh automatically
- **Custom sources** — import declarative JSON rules from a file or URL to add tags, lyrics, or artwork to existing songs. [Configuration example](#custom-scraping-sources)

## Podcasts, Audiobooks, and Karaoke

- **Podcasts** — RSS subscriptions, OPML import and export, and offline episode downloads; smart playlists collect episodes by rules and work in CarPlay and Shortcuts; search a timed transcript to jump to a passage, and generate transcripts with an on-device recognizer or an online service that asks for confirmation before uploading audio
- **Audiobooks** — add books from files, Audiobookshelf, or Ting Reader; the bookshelf groups chapters by book and supports M4B, resume across chapters, bookmarks, chapter repeat, and a sleep timer (resuming steps back a little, and Shake to Extend adds time); Audiobookshelf transcripts with matching names load automatically, transcripts can be imported for all chapters at once, and listening progress syncs with Audiobookshelf and Ting Reader
- **Spoken-word audio** — up to 3x speed, three levels of pause shortening that keep pitch and pace, and Enhance Voices, set per show or per book; podcast intros and outros can be skipped by rule
- **Karaoke** — reduce vocals, play accompaniment, change key, or loop a line for practice; enable a microphone for scoring and recording; an iPhone can serve as the microphone for Apple TV. Optional on-device AI vocal separation requires compatible hardware, OS version 26.4 or later, and a separate model download. Karaoke is unavailable for Apple Music tracks handled by the system player

## Discovery, Radio, and Personalization

- **Home** — browse music, radio, and spoken-word content, with a cover wall and other top styles, recently added songs, music video picks, scene-based picks, listening charts, and recent listening
- **Recommendations** — set the direction and scenes for smart recommendations directly, and save recommended songs as a new playlist or add them to an existing one; optional AI services provide semantic music search, playlist assistance, lyric translation, and spoken-word transcription, and can generate editable chapters for podcasts and audiobooks that have transcripts
- **Song comments** — add your own comment API service to read song comments in the player on iPhone, iPad, Mac, and Apple TV; with Ratings & Comments on, you can also write your own comments and lyric comments
- **Internet radio** — add stations manually, import M3U/PLS lists, or subscribe to a list URL, then organize them with folders, tags, and custom ordering; station logos and live program metadata are discovered automatically, with SVG logos and server-synced stations supported
- **Editable layouts** — rearrange sections, item counts, and layouts on Home, in search results, on artist pages, and in CarPlay, then save custom presets
- **Personal appearance** — light and dark modes, artwork-derived colors, themes, adaptive app icons, and a consistent motion system; choose a font for lyrics and transcripts or import your own font files

## Library and Sync

- **Unified library** — browse by song, album, artist, genre, folder, and source, with multi-disc albums, ratings and reviews, Pinyin, full-text lyric, and compound-condition search; albums and artists sort by pronunciation, with CJK and Latin names interleaved
- **Playlists** — regular or smart playlists, M3U8 and Primuse JSON import and export, or a pasted playlist link from a supported service, matched to your library by title and artist with manual fixes for missing tracks; Subsonic playlists can be reordered and written back to the server
- **Queue bookmarks and library backups** — save the current queue and resume with its order and position; restore ratings, comments, liked tracks, and playlists from a library backup after a rebuild or on a new device; ratings, comments, and likes can also be written to `album.nfo` in the album folder and read back on the next scan
- **Maintenance tools** — duplicate detection with a preview for each copy, read-only source protection, Recently Deleted recovery, tag editing, and per-source rescanning
- **History and listening statistics** — recent tracks, play counts, listening-time trends, and your year in review; statistics combine on-device history with server statistics and count each listen once
- **Scrobbling** — Last.fm and ListenBrainz (including a self-hosted compatible server), with retry for failed submissions
- **CloudKit sync** — independently sync playlists, smart playlists, music sources, cloud accounts, scraper settings, play history, listening statistics, and preferences
- **LAN transfer and web management** — send selected tracks or offline cache between nearby devices and manage transfer files in a browser
- **Family sharing** — share regular playlists, smart playlists, and family music sources through CloudKit while keeping personal favorites private
- **Apple Music** — sync your library and playlists, add tracks through the system picker, and search the Apple Music catalog; show actual Lossless, Hi-Res Lossless, and Dolby Atmos availability, and rematch tracks when the storefront changes

## Community

[Join our Telegram group](https://t.me/+YrgCCwzHfXNlOWZl) to share your experience, report issues, and suggest improvements.

[Submit an icon or vote in the Primuse icon contest](https://palveni.com/en/funbox/primuse-icon-vote)

## Building from Source

Use these steps to build from source on a Mac. For a ready-to-use installation, follow the App Store link at the top.

### Requirements

| Component | System or toolchain |
|-----------|---------------------|
| Development tools | Xcode on macOS with Swift 6. Version 1.13.1 (137) was archived with Xcode 27.2 |
| iPhone / iPad | iOS / iPadOS 18.0+ |
| Mac app | macOS 15.0+, Apple silicon |
| Apple TV | tvOS 17.0+ |
| Apple Watch | watchOS 10.0+ |

### 1. Clone and open the project

```bash
git clone git@github.com:chenqi92/primuse.git
cd primuse
open Primuse.xcodeproj
```

Xcode resolves the Swift Package Manager dependencies on first open; the Palveni Connect package downloads the XCFramework attached to its release. The FFmpeg XCFrameworks are already included in the repository.

### 2. Configure code signing

1. Select the **Primuse** project in Xcode.
2. Set your Apple Developer Team on the app and extension targets you intend to build.
3. The iOS app, widgets, activity extension, Watch app, Watch widgets, macOS app, tvOS app, and Top Shelf extension use different bundle and entitlement combinations; keeping automatic signing enabled is recommended.
4. To use the DLNA Renderer on a physical device, enable Multicast Networking for the App ID in the Apple Developer portal and make sure the provisioning profile contains `com.apple.developer.networking.multicast`.

The Xcode project is generated from `project.yml` by XcodeGen 2.46.0; do not edit `Primuse.xcodeproj` by hand. To change the team, edit `DEVELOPMENT_TEAM` in `project.yml` and regenerate (`xcodegen generate --spec project.yml`).

### 3. Configure local secrets (optional)

```bash
cp Config/Secrets.local.xcconfig.example Config/Secrets.local.xcconfig
```

Add cloud-drive OAuth and Last.fm values as needed. `Config/Secrets.local.xcconfig` is ignored by Git. If an integrated OAuth credential is not configured, that service may require the developer's own client configuration.

### 4. Build and test

```bash
# Generic iOS Simulator build
xcodebuild -project Primuse.xcodeproj \
  -scheme Primuse \
  -destination 'generic/platform=iOS Simulator' \
  build

# Apple TV Simulator build (the tvOS Simulator slice of Palveni Connect is arm64 only, so use an Apple silicon Mac)
xcodebuild -project Primuse.xcodeproj \
  -scheme PrimuseTV \
  -destination 'generic/platform=tvOS Simulator' \
  build

# PrimuseKit tests
swift test --package-path PrimuseKit
```

### 5. Development helper and pre-commit checks

```bash
# Pick a build, install, or launch action interactively
scripts/primuse-dev.sh

# List available iPhones and iPads; overwrite-install while retaining app data
scripts/primuse-dev.sh devices
scripts/primuse-dev.sh ios-overwrite

# Install on an iOS simulator or Apple TV; build and launch the Mac app
scripts/primuse-dev.sh sim
scripts/primuse-dev.sh tv
scripts/primuse-dev.sh mac
```

Before a physical-device build, run `scripts/check-apple-signing.sh` to check the signing identity, private-key access, and `codesign` authorization.

Before committing, run the architecture gate with `python3 -I scripts/gate/gate.py`, and install the commit and push hooks with `sh scripts/install-git-hooks.sh`. The rules and their reasons are in [AGENTS.md](AGENTS.md) and [Docs/ARCHITECTURE.md](Docs/ARCHITECTURE.md) (both in Chinese).

## Custom Scraping Sources

A scraping source supplies tags, lyrics, or still and animated artwork for tracks in your library. Open **Import Scraping Source** in Settings. Select a UTF-8 JSON file, paste JSON, or enter an HTTPS manifest URL. Review the domains, request methods, and permissions before importing. URL imports can opt in to automatic updates. Updates that add capabilities or change request origins require review.

This example maps a metadata service that returns a `results` array. Replace the example domain with your service and adjust the paths to match its response.

```json
{
  "id": "my-catalog",
  "name": "My Catalog",
  "version": 1,
  "capabilities": ["metadata"],
  "search": {
    "url": "https://catalog.example.org/search",
    "method": "GET",
    "params": { "q": "{{query}}", "limit": "{{limit}}" },
    "rule": {
      "format": "json",
      "path": "results",
      "array": true,
      "fields": {
        "id": { "path": "track_id" },
        "title": { "path": "name" },
        "artist": { "path": "artist" }
      }
    }
  }
}
```

Primuse supplies `{{query}}` and `{{limit}}`. The `rule.path` selects the result array. The `fields` map each record to the `id`, `title`, and `artist` that Primuse displays. The importer uses declarative rules. It can migrate recognized legacy patterns. Other JavaScript parsers must be rewritten as data rules. [Rule definitions](PrimuseKit/Sources/PrimuseKit/Metadata/Scraping/ScraperJSONRule.swift)

## Project Structure

```text
primuse/
├── Primuse/                        # Shared iOS, iPadOS, and macOS application code
│   ├── App/                        # App entry, dependency wiring, CarPlay, external display, keyboard commands
│   ├── Services/
│   │   ├── AI/                     # Optional intelligence providers, semantic search, and transcription
│   │   ├── AppleMusic/             # MusicKit catalog, library, and mixed queues
│   │   ├── Audio/                  # Playback, native/FFmpeg decoding, caching, and effects
│   │   ├── Cloud/                  # CloudKit, family sharing, snapshots, and credential sync
│   │   ├── Comments/               # User-configured comment services
│   │   ├── DLNA/                   # UPnP/AV Renderer and casting
│   │   ├── Library/                # Library, scanning, Spotlight, and maintenance
│   │   ├── Lyrics/                 # Lyric translation, desktop lyrics, and timing alignment
│   │   ├── Metadata/               # Tags, sidecars, and scrapers
│   │   ├── PalveniConnect/         # Remote access: account, tunnel endpoints, and routes
│   │   ├── Playlist/               # Playlist import, matching, and server sync
│   │   ├── Podcast/                # Subscriptions, episodes, and offline downloads
│   │   ├── Radio/                  # Internet radio, subscriptions, logos, and live metadata
│   │   ├── Relay/                  # iPhone-to-Apple TV LAN relay
│   │   ├── Scrobble/               # Last.fm and ListenBrainz
│   │   ├── Sources/                # NAS, protocol, server, and cloud connectors
│   │   ├── Transfer/               # LAN device transfer and browser file management
│   │   └── Watch/                  # WatchConnectivity bridge
│   ├── Views/                      # iOS and macOS interfaces
│   └── Resources/                  # 16 localizations, assets, and privacy manifests
├── PrimuseKit/                     # Models, policies, library catalog, and stream resolvers shared across platforms
│   ├── Sources/PrimuseKit/         # One folder per domain: Audio, Catalog, Lyrics, Sources, Streaming, and more
│   └── Tests/PrimuseKitTests/      # Mirrors the source folders
├── PrimuseTV/                      # Apple TV app
├── PrimuseTopShelf/                # tvOS Top Shelf extension
├── PrimuseWatch/                   # Apple Watch app
├── PrimuseWatchShared/             # Models shared by the Watch app and complications
├── PrimuseWatchWidgets/            # Watch complications
├── PrimuseWidgetExtension/         # iOS/macOS widgets and Control Center widgets
├── PrimuseKaraokeModelDownloader/  # System extension for on-demand model downloads
├── PrimuseTests/ PrimuseMacTests/ PrimuseTVTests/ CarPlayEditorUITests/
├── ShareRelay/                     # Self-hostable relay service for song share links
├── Frameworks/FFmpeg/              # iOS/macOS/tvOS FFmpeg XCFrameworks
├── Vendor/LibNFS/                  # Vendored libnfs source
├── Config/                         # Entitlements, xcconfig, and Info configuration
├── scripts/                        # Build, install, signing, FFmpeg, and screenshot tools, plus the architecture gate (gate/)
└── project.yml                     # XcodeGen project definition and unified version source
```

## Dependencies

| Package or framework | Purpose |
|----------------------|---------|
| [SFBAudioEngine](https://github.com/sbooth/SFBAudioEngine) | High-fidelity audio decoding and DSD support |
| FFmpeg 8.1 (bundled dynamic XCFrameworks) | DTS/DTS-CD, multichannel downmix, and compatibility decoding |
| [GRDB.swift](https://github.com/groue/GRDB.swift) | SQLite library persistence |
| [Palveni Connect](https://github.com/chenqi92/palveni-connect) 0.2.2 | Remote access tunnels (iOS, macOS, tvOS) |
| [AMSMB2](https://github.com/amosavian/AMSMB2) | SMB/CIFS client |
| [Citadel](https://github.com/orlandos-nl/Citadel) | SSH/SFTP client |
| [libnfs](https://github.com/sahlberg/libnfs) 8.0.0 (vendored source, `Vendor/LibNFS`) | NFS client |
| [swift-crypto](https://github.com/apple/swift-crypto) | Cryptographic and signing operations |
| [swift-nio](https://github.com/apple/swift-nio) | Asynchronous networking infrastructure |
| [SwiftDraw](https://github.com/swhitty/SwiftDraw) | SVG station-logo and vector-image rendering |

The FTP/FTPS and WebDAV clients are built into the project and do not depend on third-party packages.

System frameworks include MusicKit, CloudKit, AVFoundation, MediaPlayer, CarPlay, WidgetKit, WatchConnectivity, App Intents, Core Spotlight, Translation, and Network.framework.

## Architecture

### Audio pipeline

```text
Local / NAS / protocol / media server / cloud drive
  → SourceManager / StreamResolver / Range Fetcher
  → CUE Segment and cache/prewarm policies
  → NativeAudioDecoder (SFBAudioEngine) or FFmpegAudioDecoder
  → AVAudioConverter
  → AVAudioEngine (Player → Mixer → EQ / Dynamics / Reverb → Output)

Apple Music
  → MusicKit ApplicationMusicPlayer
  → Primuse mixed-queue and system Now Playing coordination
```

### Library, metadata, and lyrics

```text
Source scan
  → file tags + sidecars + CUE expansion
  → MetadataBackfillService
  → LibraryCatalog (SQLite, the single source of truth for the library; memory holds only bounded windows)
  → MetadataAssetStore (artwork and lyrics)

Manual / automatic / batch scrape
  → ScraperManager
  → built-in scraper or declarative JSON rules
  → title/artist/album/duration candidate ranking
  → local cache, or SidecarWriteService for supported writable sources
```

### Connection routes

```text
Music source routes (tried in order)
  local address → public address or vendor service → other addresses → Palveni Connect

Palveni Connect route
  → PalveniConnectEndpointPool: one loopback port per node and service
  → existing connectors connect to 127.0.0.1:port (HTTPS checked against the service's own host name)
  → QUIC tunnel (direct first, relayed when necessary) → home node → service at home
```

### Cross-device data

```text
iPhone / iPad / Mac
  ↔ CloudKit: playlists, sources, settings, history, statistics, library snapshots
  ↔ iCloud Keychain / encrypted credential bundle
  ↔ Apple TV: CloudKit sync or QR-code LAN transfer
  ↔ Apple Watch: WatchConnectivity playback controls and offline file transfers
```

### CI/CD

A change to the version or build number in `project.yml`, or a manual run, triggers the GitHub Actions release workflow. It prepares the Chinese and English changelogs and can create or update the GitHub Release. [Release workflow](.github/workflows/release.yml)

## Notes

Primuse does not provide music or cloud storage. You use your own files, servers, and third-party accounts. Availability depends on each provider, region, account permissions, and API status. Follow the terms of your content sources and all applicable laws.

## License

Copyright (c) 2026 Welape

Except where a separate license notice applies, Primuse is licensed under the **GNU Affero General Public License, version 3 only (`AGPL-3.0-only`)**. See [LICENSE](LICENSE) for the full terms. This software comes without any warranty, including the implied warranties of merchantability or fitness for a particular purpose.

Third-party dependencies and assets with separate license notices remain under their respective licenses. Code previously released under MIT retains its original license; the historical notice below does not grant MIT licensing for subsequent additions or modifications.

<details>
<summary>Historical MIT copyright and permission notice</summary>

```text
MIT License

Copyright (c) 2026 Welape

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

</details>
