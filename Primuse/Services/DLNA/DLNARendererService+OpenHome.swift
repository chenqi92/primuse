import Foundation
import Network
import PrimuseKit
#if os(iOS)
import UIKit
#endif

extension DLNARendererService {
    // MARK: - Receiver Presentation State

    var activeReceivingSong: Song? {
        guard let song = player.currentSong, song.sourceID == "dlna", !player.isAtTrackEnd else {
            return nil
        }
        return song
    }

    var activeProtocolBadge: String? {
        guard activeReceivingSong != nil || currentTransportItem != nil else { return nil }
        return isOpenHomeSessionActive ? "OpenHome" : "UPnP"
    }

    var activeAudioSpecText: String? {
        guard let song = activeReceivingSong else { return nil }
        return DLNARendererTransportPolicy.audioSpecBadgeText(
            format: song.fileFormat,
            audioCodec: song.audioCodec ?? currentTransportItem?.audioCodec,
            sampleRate: song.sampleRate ?? currentTransportItem?.sampleRate,
            bitDepth: song.bitDepth ?? currentTransportItem?.bitDepth
        )
    }

    var openHomeQueueCount: Int {
        isOpenHomeSessionActive ? openHomePlaylist.entries.count : 0
    }

    var signalPathSnapshot: DLNAReceiverSignalPathSnapshot {
        player.makeDLNAReceiverSignalPathSnapshot(
            transportProtocol: activeProtocolBadge,
            fallbackMedia: currentTransportItem?.mediaItem
        )
    }

    func setTrebleRollOff(_ rollOff: DLNAReceiverTrebleRollOff) {
        player.applyDLNAReceiverTrebleRollOff(rollOff)
    }

    // MARK: - Playback, Header Probe, Prebuffering & Metadata Enrichment

    func playRemoteMediaItem(_ item: TransportItem) async throws -> Bool {
        let url = item.url
        let store = DLNARendererPrebufferStore.shared

        var enriched = item
        var playbackURL = url
        var knownSize: Int64 = 0

        if let cachedFileURL = store.localFileURL(forURI: item.uri) {
            enriched = item.merging(probed: store.cachedAudioInfo(forURI: item.uri))
            playbackURL = cachedFileURL
            knownSize = ((try? FileManager.default.attributesOfItem(atPath: cachedFileURL.path)[.size]) as? Int64) ?? 0
            logEvent(.control, "Playing prebuffered local file (\(knownSize / 1_024)KB) for \(enriched.title)")
        } else {
            let initialFormat = item.fileFormat ?? AudioFormat.from(fileExtension: url.pathExtension)
            let isHTTP = (url.scheme == "http" || url.scheme == "https")
            if isHTTP, let initialFormat, FileFormatRouter.requiresCompleteLocalFile(initialFormat),
               let prebuffered = try await store.prebufferCompleteFile(for: item.mediaItem) {
                guard !Task.isCancelled else { return false }
                enriched = item.merging(probed: prebuffered.audioInfo)
                playbackURL = prebuffered.fileURL
                knownSize = ((try? FileManager.default.attributesOfItem(atPath: prebuffered.fileURL.path)[.size]) as? Int64) ?? 0
                logEvent(.control, "Materialized complete local file (\(knownSize / 1_024)KB) for \(enriched.title)")
            } else {
                let probe = try await store.probeMedia(url: url)
                if !probe.detail.isEmpty {
                    logEvent(.control, "Media probe \(url.host ?? url.scheme ?? "?"): \(probe.detail)")
                }
                guard !Task.isCancelled else { return false }
                enriched = item.merging(probed: probe.audioInfo)
                if isHTTP,
                   let detectedFormat = enriched.fileFormat,
                   FileFormatRouter.requiresCompleteLocalFile(detectedFormat),
                   let prebuffered = try await store.prebufferCompleteFile(for: enriched.mediaItem) {
                    guard !Task.isCancelled else { return false }
                    enriched = enriched.merging(probed: prebuffered.audioInfo)
                    playbackURL = prebuffered.fileURL
                    knownSize = ((try? FileManager.default.attributesOfItem(atPath: prebuffered.fileURL.path)[.size]) as? Int64) ?? 0
                    logEvent(.control, "Materialized probed \(detectedFormat.rawValue) (\(knownSize / 1_024)KB) for \(enriched.title)")
                } else {
                    knownSize = probe.supportsRange ? probe.fileSize : 0
                }
            }
        }

        guard !Task.isCancelled else { return false }
        if currentTransportItem?.uri == item.uri {
            currentTransportItem = enriched
        }
        if isOpenHomeSessionActive, openHomePlaylist.currentTrackID != 0 {
            openHomePlaylist.updateMedia(enriched.mediaItem, forID: openHomePlaylist.currentTrackID)
        }

        let song = makeDLNASong(from: enriched, fileSize: knownSize)
        player.syncDLNAReceiverToneFilter(forDLNA: true)
        await player.playDLNARendererTrack(song, from: playbackURL)
        let started = player.currentSong?.id == song.id && (player.isPlaying || player.isLoading)
        if started {
            retainActivePrebufferedURIs()
            scheduleArtworkFallbackIfNeeded(for: song)
            scheduleNextTrackPrebuffer()
            scheduleDebugQATelemetrySnapshot(reason: "play-start", songID: song.id)
        }
        return started
    }

    func makeDLNASong(from item: TransportItem, fileSize: Int64) -> Song {
        let format = item.fileFormat ?? AudioFormat.from(fileExtension: item.url.pathExtension) ?? .mp3
        return Song(
            id: DLNARendererTransportPolicy.stableSongID(
                for: item.mediaItem,
                fallbackTitle: String(localized: "dlna_stream_title_fallback")
            ),
            title: item.title,
            albumTitle: item.album,
            artistName: item.artist,
            duration: item.duration ?? 0,
            fileFormat: format,
            filePath: item.uri,
            sourceID: "dlna",
            fileSize: fileSize,
            bitRate: item.bitRateKbps,
            sampleRate: item.sampleRate,
            bitDepth: item.bitDepth,
            coverArtFileName: item.artworkURI,
            audioCodec: item.audioCodec
        )
    }

    func expectedUpcomingItem() -> TransportItem? {
        if isOpenHomeSessionActive {
            return openHomePlaylist.peekSequentialNext.map { TransportItem($0.media) }
        }
        return nextTransportItem
    }

    func retainActivePrebufferedURIs() {
        var keep: Set<String> = []
        if let currentURI = currentTransportItem?.uri {
            keep.insert(currentURI)
        }
        if let activeURI = player.currentSong?.filePath, player.currentSong?.sourceID == "dlna" {
            keep.insert(activeURI)
        }
        if let upcomingURI = expectedUpcomingItem()?.uri {
            keep.insert(upcomingURI)
        }
        DLNARendererPrebufferStore.shared.retainOnly(uris: keep)
    }

    func scheduleNextTrackPrebuffer() {
        nextPrebufferTask?.cancel()
        nextPrebufferTask = nil

        guard let upcoming = expectedUpcomingItem() else {
            player.syncDLNARendererUpcomingQueue([])
            retainActivePrebufferedURIs()
            return
        }

        let store = DLNARendererPrebufferStore.shared
        if let localURL = store.localFileURL(forURI: upcoming.uri) {
            let enriched = upcoming.merging(probed: store.cachedAudioInfo(forURI: upcoming.uri))
            let size = ((try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size]) as? Int64) ?? 0
            player.syncDLNARendererUpcomingQueue([makeDLNASong(from: enriched, fileSize: size)])
            retainActivePrebufferedURIs()
            return
        }

        player.syncDLNARendererUpcomingQueue([])
        retainActivePrebufferedURIs()

        let media = upcoming.mediaItem
        nextPrebufferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard let prebuffered = try await store.prebufferCompleteFile(for: media),
                      !Task.isCancelled else { return }
                guard self.expectedUpcomingItem()?.uri == media.uri else { return }
                let enriched = TransportItem(media.merging(probed: prebuffered.audioInfo))
                if !self.isOpenHomeSessionActive, self.nextTransportItem?.uri == media.uri {
                    self.nextTransportItem = enriched
                } else if self.isOpenHomeSessionActive,
                          let nextEntry = self.openHomePlaylist.peekSequentialNext,
                          nextEntry.media.uri == media.uri {
                    self.openHomePlaylist.updateMedia(enriched.mediaItem, forID: nextEntry.id)
                }
                let size = ((try? FileManager.default.attributesOfItem(atPath: prebuffered.fileURL.path)[.size]) as? Int64) ?? 0
                let nextSong = self.makeDLNASong(from: enriched, fileSize: size)
                self.player.syncDLNARendererUpcomingQueue([nextSong])
                self.retainActivePrebufferedURIs()
                self.logEvent(.control, "Prebuffered upcoming track → \(enriched.title) (\(size / 1_024)KB)")
            } catch {
                guard !Task.isCancelled else { return }
                self.logEvent(.control, "Upcoming prebuffer skipped for \(media.title): \(error.localizedDescription)")
            }
        }
    }

    func scheduleArtworkFallbackIfNeeded(for song: Song) {
        artworkFallbackTask?.cancel()
        artworkFallbackTask = nil
        guard song.sourceID == "dlna", song.coverArtFileName == nil else { return }

        let songID = song.id, title = song.title, artist = song.artistName, album = song.albumTitle
        let duration = song.duration > 0 ? song.duration : nil
        artworkFallbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await NetworkMonitor.shared.waitForInitialPath()
            let isGlobalOffline = OfflineModeState.decode(UserDefaults.standard.data(forKey: OfflineModeState.storageKey)).isGlobalOffline
            guard !Task.isCancelled, AutomaticOnlineArtworkGate.allowsAutomaticFetch(
                settings: ScraperSettings.load(), isGlobalOfflineMode: isGlobalOffline,
                allowsAutomaticInternetRequests: NetworkMonitor.shared.allowsAutomaticInternetRequests
            ) else { return }
            guard let data = await MetadataService().fetchOnlineCoverData(
                title: title, artist: artist, album: album, duration: duration
            ), !Task.isCancelled else { return }
            guard let reference = await MetadataAssetStore.shared.storeAttributedCover(
                data, songID: songID, origin: .scraped
            ), !Task.isCancelled else { return }
            self.player.applyDLNAResolvedArtwork(reference, toSongID: songID)
        }
    }

    func handleSeamlessGaplessAdvanceIfNeeded() {
        if let active = player.currentSong, active.sourceID != "dlna" {
            player.syncDLNAReceiverToneFilter(forDLNA: false)
            return
        }
        guard transportPlaybackTask == nil,
              let activeSong = player.currentSong,
              activeSong.sourceID == "dlna",
              !player.isAtTrackEnd else { return }

        let store = DLNARendererPrebufferStore.shared
        if isOpenHomeSessionActive {
            guard currentTransportItem?.uri != activeSong.filePath,
                  openHomePlaylist.syncCurrentTrackIfAdvanced(toURI: activeSong.filePath),
                  let currentEntry = openHomePlaylist.currentEntry else { return }
            let enriched = TransportItem(currentEntry.media.merging(probed: store.cachedAudioInfo(forURI: currentEntry.media.uri)))
            openHomePlaylist.updateMedia(enriched.mediaItem, forID: currentEntry.id)
            currentTransportItem = enriched
            statusText = String(format: String(localized: "dlna_status_playing_format"), enriched.title)
            logEvent(.control, "OpenHome: gapless transition → \(enriched.title)")
            retainActivePrebufferedURIs()
            scheduleArtworkFallbackIfNeeded(for: activeSong)
            scheduleNextTrackPrebuffer()
            scheduleDebugQATelemetrySnapshot(reason: "openhome-gapless", songID: activeSong.id)
        } else if let next = nextTransportItem, activeSong.filePath == next.uri {
            let enriched = next.merging(probed: store.cachedAudioInfo(forURI: next.uri))
            currentTransportItem = enriched
            nextTransportItem = nil
            statusText = String(format: String(localized: "dlna_status_playing_format"), enriched.title)
            logEvent(.control, "AVTransport: gapless transition → \(enriched.title)")
            retainActivePrebufferedURIs()
            scheduleArtworkFallbackIfNeeded(for: activeSong)
            scheduleDebugQATelemetrySnapshot(reason: "upnp-gapless", songID: activeSong.id)
        }
    }

    // MARK: - OpenHome GENA Event Payloads

    func makeOpenHomeEventBody(for service: String) -> String? {
        switch service {
        case "OHProduct":
            return DLNAOpenHomeProtocol.propertysetXML([
                ("ManufacturerName", "Primuse"),
                ("ManufacturerInfo", "Primuse Audio"),
                ("ManufacturerUrl", ""),
                ("ManufacturerImageUri", ""),
                ("ModelName", "Primuse Receiver"),
                ("ModelInfo", "UPnP / OpenHome Audio Renderer"),
                ("ModelUrl", ""),
                ("ModelImageUri", ""),
                ("ProductRoom", friendlyName),
                ("ProductName", "Primuse"),
                ("ProductInfo", friendlyName),
                ("ProductUrl", ""),
                ("ProductImageUri", ""),
                ("Standby", "false"),
                ("SourceCount", "1"),
                ("SourceXml", DLNAOpenHomeProtocol.sourceListXML()),
                ("SourceIndex", "0"),
                ("Attributes", "Info Time Volume"),
            ])
        case "OHPlaylist":
            let state = DLNAOpenHomeProtocol.playlistTransportState(fromUPnPState: transportState)
            return DLNAOpenHomeProtocol.propertysetXML([
                ("TransportState", state),
                ("Repeat", openHomePlaylist.isRepeatEnabled ? "true" : "false"),
                ("Shuffle", openHomePlaylist.isShuffleEnabled ? "true" : "false"),
                ("Id", String(openHomePlaylist.currentTrackID)),
                ("IdArray", openHomePlaylist.idArrayBase64),
                ("TracksMax", String(openHomePlaylist.tracksMax)),
                ("ProtocolInfo", sinkProtocolInfo),
            ])
        case "OHTime":
            let dur = resolvedOpenHomeDurationSeconds()
            let secs = max(0, player.currentTime.rounded(.down).finiteInt())
            return DLNAOpenHomeProtocol.propertysetXML([
                ("TrackCount", String(openHomePlaylist.trackCount)),
                ("Duration", String(dur)),
                ("Seconds", String(secs)),
            ])
        case "OHInfo":
            let details = currentOpenHomeAudioDetails()
            return DLNAOpenHomeProtocol.propertysetXML([
                ("TrackCount", String(openHomePlaylist.trackCount)),
                ("DetailsCount", String(openHomePlaylist.detailsCount)),
                ("MetatextCount", String(openHomePlaylist.metatextCount)),
                ("Uri", details.uri),
                ("Metadata", details.metadata),
                ("Duration", String(details.duration)),
                ("BitRate", String(details.bitRateBps)),
                ("BitDepth", String(details.bitDepth)),
                ("SampleRate", String(details.sampleRate)),
                ("Lossless", details.lossless ? "true" : "false"),
                ("CodecName", details.codecName),
                ("Metatext", ""),
            ])
        case "OHVolume":
            return DLNAOpenHomeProtocol.propertysetXML([
                ("Volume", String(renderingVolumePercent)),
                ("Mute", rendererMuted ? "true" : "false"),
                ("Balance", "0"),
                ("Fade", "0"),
                ("VolumeLimit", "100"),
                ("VolumeMax", "100"),
                ("VolumeUnity", "80"),
                ("VolumeSteps", "100"),
                ("VolumeMilliDbPerStep", "1024"),
                ("BalanceMax", "0"),
                ("FadeMax", "0"),
            ])
        default:
            return nil
        }
    }

    // MARK: - OpenHome SOAP Handlers

    func handleOpenHomeProductAction(raw: String, connection: NWConnection, controllerID: String) async {
        let (action, body) = parseOpenHomeSOAPEnvelope(raw: raw)
        logEvent(.control, "OpenHome Product: \(action)")
        let ns = DLNAOpenHomeProtocol.productType

        switch action {
        case "Manufacturer":
            let resp = """
            <Name>Primuse</Name>
            <Info>Primuse Audio</Info>
            <Url></Url>
            <ImageUri></ImageUri>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "Model":
            let resp = """
            <Name>Primuse Receiver</Name>
            <Info>UPnP / OpenHome Audio Renderer</Info>
            <Url></Url>
            <ImageUri></ImageUri>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "Product":
            let escapedRoom = xmlEscape(friendlyName)
            let resp = """
            <Room>\(escapedRoom)</Room>
            <Name>Primuse</Name>
            <Info>\(escapedRoom)</Info>
            <Url></Url>
            <ImageUri></ImageUri>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "Standby":
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>false</Value>", on: connection)
        case "SetStandby":
            let requested = parseOpenHomeBool(extract(tag: "Value", from: body))
            if requested {
                transportPlaybackTask?.cancel(); transportPlaybackTask = nil
                player.stop()
                markController(controllerID, isCasting: false)
                statusText = String(localized: "dlna_status_listening")
                notifyAllSubscribers()
            }
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)
        case "SourceCount":
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>1</Value>", on: connection)
        case "SourceXml":
            let xml = xmlEscape(DLNAOpenHomeProtocol.sourceListXML())
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>\(xml)</Value>", on: connection)
        case "SourceIndex":
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>0</Value>", on: connection)
        case "SetSourceIndex":
            isOpenHomeSessionActive = true
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)
        case "Source":
            let index = Int(extract(tag: "Index", from: body) ?? "0") ?? 0
            guard index == 0 else {
                await sendSOAPError(code: 800, description: "SourceNotFound", on: connection)
                return
            }
            let resp = """
            <SystemName>Playlist</SystemName>
            <Type>Playlist</Type>
            <Name>Playlist</Name>
            <Visible>true</Visible>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "Attributes":
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>Info Time Volume</Value>", on: connection)
        default:
            await sendSOAPError(code: 401, description: "Invalid Action", on: connection)
        }
    }

    func handleOpenHomePlaylistAction(raw: String, connection: NWConnection, controllerID: String) async {
        let (action, body) = parseOpenHomeSOAPEnvelope(raw: raw)
        logEvent(.control, "OpenHome Playlist: \(action)")
        let ns = DLNAOpenHomeProtocol.playlistType

        switch action {
        case "Play":
            isOpenHomeSessionActive = true
            nextTransportItem = nil
            markController(controllerID, isCasting: true)
            if let entry = openHomePlaylist.selectFirstIfNeeded() {
                let isLoadingSameURI = transportPlaybackTask != nil && currentTransportItem?.uri == entry.media.uri
                let isLoadedInPlayer = player.currentSong?.sourceID == "dlna"
                    && player.currentSong?.filePath == entry.media.uri
                    && !player.isAtTrackEnd
                if isLoadingSameURI {
                    // In-flight probe/load for the same OpenHome track; keep running.
                } else if isLoadedInPlayer {
                    if !player.isPlaying, !player.isLoading {
                        player.resume()
                    }
                } else {
                    playTransportItem(TransportItem(entry.media))
                }
            }
            notifyAllSubscribers()
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "Pause":
            if player.isPlaying { player.togglePlayPause() }
            notifyAllSubscribers()
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "Stop":
            transportPlaybackTask?.cancel(); transportPlaybackTask = nil
            player.stop()
            markController(controllerID, isCasting: false)
            statusText = String(localized: "dlna_status_listening")
            notifyAllSubscribers()
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "Next":
            isOpenHomeSessionActive = true
            if let nextEntry = openHomePlaylist.advanceToNext() {
                markController(controllerID, isCasting: true)
                playTransportItem(TransportItem(nextEntry.media))
            }
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "Previous":
            isOpenHomeSessionActive = true
            if let prevEntry = openHomePlaylist.retreatToPrevious() {
                markController(controllerID, isCasting: true)
                playTransportItem(TransportItem(prevEntry.media))
            }
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "SetRepeat":
            openHomePlaylist.isRepeatEnabled = parseOpenHomeBool(extract(tag: "Value", from: body))
            if isOpenHomeSessionActive { scheduleNextTrackPrebuffer() }
            notifyAllSubscribers()
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "Repeat":
            let val = openHomePlaylist.isRepeatEnabled ? "true" : "false"
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>\(val)</Value>", on: connection)

        case "SetShuffle":
            openHomePlaylist.isShuffleEnabled = parseOpenHomeBool(extract(tag: "Value", from: body))
            if isOpenHomeSessionActive { scheduleNextTrackPrebuffer() }
            notifyAllSubscribers()
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "Shuffle":
            let val = openHomePlaylist.isShuffleEnabled ? "true" : "false"
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>\(val)</Value>", on: connection)

        case "SeekSecondAbsolute":
            if let val = extract(tag: "Value", from: body), let seconds = Double(val).flatMap(DLNADIDLLiteBuilder.seekTime), seconds >= 0 {
                player.seek(to: seconds)
            }
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "SeekSecondRelative":
            if let val = extract(tag: "Value", from: body), let delta = Double(val).flatMap(DLNADIDLLiteBuilder.seekTime) {
                let target = max(0, player.currentTime + delta)
                player.seek(to: target)
            }
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "SeekId":
            guard let idRaw = extract(tag: "Value", from: body),
                  let id = UInt32(idRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let entry = openHomePlaylist.selectTrack(id: id) else {
                await sendSOAPError(code: 800, description: "TrackNotFound", on: connection)
                return
            }
            isOpenHomeSessionActive = true
            markController(controllerID, isCasting: true)
            playTransportItem(TransportItem(entry.media))
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "SeekIndex":
            guard let idxRaw = extract(tag: "Value", from: body),
                  let idx = Int(idxRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let entry = openHomePlaylist.selectTrack(index: idx) else {
                await sendSOAPError(code: 800, description: "TrackNotFound", on: connection)
                return
            }
            isOpenHomeSessionActive = true
            markController(controllerID, isCasting: true)
            playTransportItem(TransportItem(entry.media))
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "TransportState":
            let state = DLNAOpenHomeProtocol.playlistTransportState(fromUPnPState: transportState)
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>\(state)</Value>", on: connection)

        case "Id":
            let id = openHomePlaylist.currentTrackID
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>\(id)</Value>", on: connection)

        case "Read":
            guard let idRaw = extract(tag: "Id", from: body),
                  let id = UInt32(idRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let entry = openHomePlaylist.entry(id: id) else {
                await sendSOAPError(code: 800, description: "TrackNotFound", on: connection)
                return
            }
            let resp = """
            <Uri>\(xmlEscape(entry.media.uri))</Uri>
            <Metadata>\(xmlEscape(DLNAOpenHomeProtocol.didlMetadata(for: entry.media)))</Metadata>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)

        case "ReadList":
            let idList = extract(tag: "IdList", from: body) ?? ""
            let trackList = DLNAOpenHomeProtocol.buildTrackListXML(idListRaw: idList, playlist: openHomePlaylist)
            await sendOpenHomeSOAP(
                action: action,
                namespace: ns,
                body: "<TrackList>\(xmlEscape(trackList))</TrackList>",
                on: connection
            )

        case "Insert":
            let afterID = UInt32((extract(tag: "AfterId", from: body) ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            switch parseURIRequest(uriTag: "Uri", metadataTag: "Metadata", from: body) {
            case .load(let media):
                isOpenHomeSessionActive = true
                do {
                    let newID = try openHomePlaylist.insert(afterID: afterID, media: media)
                    if openHomePlaylist.entries.count == 1 {
                        currentTransportItem = TransportItem(media)
                    } else {
                        scheduleNextTrackPrebuffer()
                    }
                    notifyAllSubscribers()
                    await sendOpenHomeSOAP(action: action, namespace: ns, body: "<NewId>\(newID)</NewId>", on: connection)
                } catch DLNAOpenHomePlaylistModel.InsertError.afterIdNotFound {
                    await sendSOAPError(code: 800, description: "TrackNotFound", on: connection)
                } catch {
                    await sendSOAPError(code: 801, description: "PlaylistFull", on: connection)
                }
            case .clear, .invalid:
                await sendSOAPError(code: 714, description: "Illegal MIME-Type", on: connection)
            }

        case "DeleteId":
            let id = UInt32((extract(tag: "Value", from: body) ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let wasPlayingDeleted = isOpenHomeSessionActive && openHomePlaylist.currentTrackID == id
            if openHomePlaylist.delete(id: id) {
                if wasPlayingDeleted {
                    if let replacement = openHomePlaylist.currentEntry, player.isPlaying || player.isLoading {
                        playTransportItem(TransportItem(replacement.media))
                    } else {
                        transportPlaybackTask?.cancel(); transportPlaybackTask = nil
                        player.stop()
                        currentTransportItem = openHomePlaylist.currentEntry.map { TransportItem($0.media) }
                        statusText = String(localized: "dlna_status_listening")
                    }
                } else if isOpenHomeSessionActive {
                    scheduleNextTrackPrebuffer()
                }
                notifyAllSubscribers()
            }
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "DeleteAll":
            let hadActiveRemoteSession = isOpenHomeSessionActive
                || currentTransportItem != nil
                || nextTransportItem != nil
                || player.currentSong?.sourceID == "dlna"
            openHomePlaylist.deleteAll()
            isOpenHomeSessionActive = true
            nextTransportItem = nil
            if hadActiveRemoteSession {
                transportPlaybackTask?.cancel(); transportPlaybackTask = nil
                nextPrebufferTask?.cancel(); nextPrebufferTask = nil
                currentTransportItem = nil
                if player.currentSong?.sourceID == "dlna" {
                    player.stop()
                }
                DLNARendererPrebufferStore.shared.clearAll()
                statusText = String(localized: "dlna_status_listening")
            }
            notifyAllSubscribers()
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)

        case "TracksMax":
            await sendOpenHomeSOAP(
                action: action,
                namespace: ns,
                body: "<Value>\(openHomePlaylist.tracksMax)</Value>",
                on: connection
            )

        case "IdArray":
            let resp = """
            <Token>\(openHomePlaylist.token)</Token>
            <Array>\(openHomePlaylist.idArrayBase64)</Array>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)

        case "IdArrayChanged":
            let clientToken = UInt32((extract(tag: "Token", from: body) ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let changed = (clientToken != openHomePlaylist.token) ? "true" : "false"
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>\(changed)</Value>", on: connection)

        case "ProtocolInfo":
            await sendOpenHomeSOAP(
                action: action,
                namespace: ns,
                body: "<Value>\(xmlEscape(sinkProtocolInfo))</Value>",
                on: connection
            )

        default:
            await sendSOAPError(code: 401, description: "Invalid Action", on: connection)
        }
    }

    func handleOpenHomeTimeAction(raw: String, connection: NWConnection) async {
        let (action, _) = parseOpenHomeSOAPEnvelope(raw: raw)
        guard action == "Time" else {
            await sendSOAPError(code: 401, description: "Invalid Action", on: connection)
            return
        }
        let dur = resolvedOpenHomeDurationSeconds()
        let secs = max(0, player.currentTime.rounded(.down).finiteInt())
        let resp = """
        <TrackCount>\(openHomePlaylist.trackCount)</TrackCount>
        <Duration>\(dur)</Duration>
        <Seconds>\(secs)</Seconds>
        """
        await sendOpenHomeSOAP(action: action, namespace: DLNAOpenHomeProtocol.timeType, body: resp, on: connection)
    }

    func handleOpenHomeInfoAction(raw: String, connection: NWConnection) async {
        let (action, _) = parseOpenHomeSOAPEnvelope(raw: raw)
        let ns = DLNAOpenHomeProtocol.infoType
        let details = currentOpenHomeAudioDetails()

        switch action {
        case "Counters":
            let resp = """
            <TrackCount>\(openHomePlaylist.trackCount)</TrackCount>
            <DetailsCount>\(openHomePlaylist.detailsCount)</DetailsCount>
            <MetatextCount>\(openHomePlaylist.metatextCount)</MetatextCount>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "Track":
            let resp = """
            <Uri>\(xmlEscape(details.uri))</Uri>
            <Metadata>\(xmlEscape(details.metadata))</Metadata>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "Details":
            let resp = """
            <Duration>\(details.duration)</Duration>
            <BitRate>\(details.bitRateBps)</BitRate>
            <BitDepth>\(details.bitDepth)</BitDepth>
            <SampleRate>\(details.sampleRate)</SampleRate>
            <Lossless>\(details.lossless ? "true" : "false")</Lossless>
            <CodecName>\(xmlEscape(details.codecName))</CodecName>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "Metatext":
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value></Value>", on: connection)
        default:
            await sendSOAPError(code: 401, description: "Invalid Action", on: connection)
        }
    }

    func handleOpenHomeVolumeAction(raw: String, connection: NWConnection) async {
        let (action, body) = parseOpenHomeSOAPEnvelope(raw: raw)
        let ns = DLNAOpenHomeProtocol.volumeType

        switch action {
        case "Characteristics":
            let resp = """
            <VolumeMax>100</VolumeMax>
            <VolumeUnity>80</VolumeUnity>
            <VolumeSteps>100</VolumeSteps>
            <VolumeMilliDbPerStep>1024</VolumeMilliDbPerStep>
            <BalanceMax>0</BalanceMax>
            <FadeMax>0</FadeMax>
            """
            await sendOpenHomeSOAP(action: action, namespace: ns, body: resp, on: connection)
        case "SetVolume":
            if let str = extract(tag: "Value", from: body),
               let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
                setRenderingVolumePercent(val)
            }
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)
        case "VolumeInc":
            setRenderingVolumePercent(renderingVolumePercent + 2)
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)
        case "VolumeDec":
            setRenderingVolumePercent(renderingVolumePercent - 2)
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)
        case "Volume":
            await sendOpenHomeSOAP(
                action: action,
                namespace: ns,
                body: "<Value>\(renderingVolumePercent)</Value>",
                on: connection
            )
        case "SetMute":
            let muted = parseOpenHomeBool(extract(tag: "Value", from: body))
            setRenderingMuted(muted)
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "", on: connection)
        case "Mute":
            let muted = rendererMuted ? "true" : "false"
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>\(muted)</Value>", on: connection)
        case "VolumeLimit":
            await sendOpenHomeSOAP(action: action, namespace: ns, body: "<Value>100</Value>", on: connection)
        default:
            await sendSOAPError(code: 401, description: "Invalid Action", on: connection)
        }
    }

    // MARK: - OpenHome Helpers

    private struct OpenHomeAudioDetails {
        let uri: String
        let metadata: String
        let duration: Int
        let bitRateBps: Int
        let bitDepth: Int
        let sampleRate: Int
        let lossless: Bool
        let codecName: String
    }

    private func resolvedOpenHomeDurationSeconds() -> Int {
        let activeMedia = isOpenHomeSessionActive ? openHomePlaylist.currentEntry?.media : currentTransportItem?.mediaItem
        let seconds = DLNARendererTransportPolicy.effectiveDuration(
            playerDuration: player.duration,
            itemDuration: activeMedia?.duration ?? currentTransportItem?.duration
        )
        return max(0, seconds.rounded().finiteInt())
    }

    private func currentOpenHomeAudioDetails() -> OpenHomeAudioDetails {
        let song = activeReceivingSong
        let media = (isOpenHomeSessionActive ? openHomePlaylist.currentEntry?.media : nil) ?? currentTransportItem?.mediaItem
        let uri = media?.uri ?? song?.filePath ?? ""
        let metadata = media.map(DLNAOpenHomeProtocol.didlMetadata(for:)) ?? didl(for: currentTransportItem)
        let duration = resolvedOpenHomeDurationSeconds()
        let codecFormat = song?.audioCodec ?? media?.audioCodec ?? song?.fileFormat ?? media?.fileFormat
        let sampleRate = song?.sampleRate ?? media?.sampleRate ?? 0
        let bitDepth = song?.bitDepth ?? media?.bitDepth ?? 0
        let bitRateKbps = song?.bitRate ?? media?.bitRateKbps ?? 0
        let lossless = codecFormat?.isLossless ?? false
        let codecName = codecFormat?.displayName ?? ""
        return OpenHomeAudioDetails(
            uri: uri,
            metadata: metadata,
            duration: duration,
            bitRateBps: max(0, bitRateKbps * 1_000),
            bitDepth: max(0, bitDepth),
            sampleRate: max(0, sampleRate),
            lossless: lossless,
            codecName: codecName
        )
    }

    private func parseOpenHomeSOAPEnvelope(raw: String) -> (action: String, body: String) {
        let soapActionLine = headerValue("soapaction", in: raw) ?? ""
        let action = soapActionLine.split(separator: "#").last.map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"\r\n ")) ?? ""
        let body = raw.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
        return (action, body)
    }

    private func parseOpenHomeBool(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return trimmed == "1" || trimmed == "true" || trimmed == "yes"
    }

    private func sendOpenHomeSOAP(action: String, namespace: String, body: String, on connection: NWConnection) async {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:\(action)Response xmlns:u="\(namespace)">
        \(body)
        </u:\(action)Response>
        </s:Body>
        </s:Envelope>
        """
        await sendXML(xml, on: connection)
    }

    // MARK: - DEBUG Live Device QA Automation

    func installDebugQAAutomationIfRequested() {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["PRIMUSE_DEBUG_DLNA_QA"], !mode.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runDebugQAAutomation(mode: mode, env: env)
        }
        #endif
    }

    func scheduleDebugQATelemetrySnapshot(reason: String, songID: String) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_DLNA_QA"] == "run" else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self else { return }
            await self.emitDebugQATelemetry(reason: reason, takeScreenshot: true)
            // Follow-up check after online lyrics/cover scrape settles
            try? await Task.sleep(for: .seconds(4.5))
            guard self.player.currentSong?.id == songID else { return }
            await self.emitDebugQATelemetry(reason: "\(reason)-enriched", takeScreenshot: true)
        }
        #endif
    }

    #if DEBUG
    private struct DebugQASavedPrefs: Codable {
        let rendererEnabled: Bool
        let trebleRollOff: String?
        let outputModeRaw: String
        let matchSampleRate: Bool
    }

    private static var debugQASavedPrefsURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dlna-qa-saved-prefs.json")
    }

    private func runDebugQAAutomation(mode: String, env: [String: String]) async {
        let defaults = UserDefaults.standard
        let backupURL = Self.debugQASavedPrefsURL

        if mode == "restore" {
            stop()
            player.stop()
            let tmpDir = FileManager.default.temporaryDirectory
            if let items = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                for url in items where url.lastPathComponent.hasPrefix("dlna-qa-") && url.pathExtension == "png" {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            if let data = try? Data(contentsOf: backupURL),
               let saved = try? JSONDecoder().decode(DebugQASavedPrefs.self, from: data) {
                defaults.set(saved.rendererEnabled, forKey: "dlna.rendererEnabled")
                if let roll = saved.trebleRollOff {
                    defaults.set(roll, forKey: DLNAReceiverTrebleRollOff.storageKey)
                } else {
                    defaults.removeObject(forKey: DLNAReceiverTrebleRollOff.storageKey)
                }
                if let outMode = AudioOutputMode(rawValue: saved.outputModeRaw) {
                    player.playbackSettings.outputMode = outMode
                }
                player.playbackSettings.matchOutputSampleRate = saved.matchSampleRate
                try? FileManager.default.removeItem(at: backupURL)
                plog("[DLNA-QA] restored prefs enabled=\(saved.rendererEnabled) rollOff=\(saved.trebleRollOff ?? "nil") outputMode=\(saved.outputModeRaw)")
            } else {
                plog("[DLNA-QA] restore requested (no backup file found)")
            }
            return
        }

        guard mode == "run" else { return }
        if !FileManager.default.fileExists(atPath: backupURL.path) {
            let snapshot = DebugQASavedPrefs(
                rendererEnabled: defaults.bool(forKey: "dlna.rendererEnabled"),
                trebleRollOff: defaults.string(forKey: DLNAReceiverTrebleRollOff.storageKey),
                outputModeRaw: player.playbackSettings.outputMode.rawValue,
                matchSampleRate: player.playbackSettings.matchOutputSampleRate
            )
            if let encoded = try? JSONEncoder().encode(snapshot) {
                try? encoded.write(to: backupURL, options: .atomic)
            }
        }

        if let rawOut = env["PRIMUSE_DEBUG_DLNA_OUTPUT_MODE"],
           let outMode = AudioOutputMode(rawValue: rawOut) {
            player.playbackSettings.outputMode = outMode
        }
        if let rawRoll = env["PRIMUSE_DEBUG_DLNA_ROLLOFF"],
           let roll = DLNAReceiverTrebleRollOff(rawValue: rawRoll) {
            setTrebleRollOff(roll)
        }
        defaults.set(true, forKey: "dlna.rendererEnabled")
        if !isRunning { start() }

        for _ in 0..<40 {
            if let loc = httpLocation() {
                plog("[DLNA-QA] ready location=\(loc) name='\(friendlyName)' uuid=\(deviceUUID) outputMode=\(player.playbackSettings.outputMode.rawValue) rollOff=\(AudioPlayerService.persistedDLNAReceiverTrebleRollOff().rawValue)")
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        try? await Task.sleep(for: .seconds(5.5))
        await emitDebugQATelemetry(reason: "idle-settings", takeScreenshot: true)
    }

    private func emitDebugQATelemetry(reason: String, takeScreenshot: Bool) async {
        let snap = signalPathSnapshot
        let activeSong = player.currentSong
        var cachedLyricsCount = 0
        if let songID = activeSong?.id {
            cachedLyricsCount = await MetadataAssetStore.shared.cachedLyrics(forSongID: songID)?.count ?? 0
        }
        plog(
            "[DLNA-QA] telemetry reason=\(reason) song='\(activeSong?.title ?? "-")' sourceID='\(activeSong?.sourceID ?? "-")' "
                + "playing=\(player.isPlaying) time=\(String(format: "%.1f", player.currentTime))/\(String(format: "%.1f", player.duration)) "
                + "proto=\(snap.transportProtocol ?? "-") queue=\(openHomeQueueCount) spec='\(snap.sourceSpecText ?? "-")' "
                + "stage='\(String(describing: snap.processing))' bitPerfect=\(snap.isBitPerfect) "
                + "directToneActive=\(player.audioEngine.appliedDirectToneActive) directRollOff=\(player.audioEngine.directTrebleRollOff.rawValue) "
                + "hwRate=\(snap.hardwareSampleRateHz ?? 0) matched=\(snap.isSampleRateMatched) device='\(snap.outputDeviceName ?? "system")' "
                + "cachedLyrics=\(cachedLyricsCount) cover='\(activeSong?.coverArtFileName ?? "-")'"
        )
        #if os(iOS)
        guard takeScreenshot else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first else {
            return
        }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        if let png = image.pngData() {
            let safeTag = reason.replacingOccurrences(of: "/", with: "-")
            let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("dlna-qa-\(safeTag).png")
            try? png.write(to: outURL, options: .atomic)
            plog("[DLNA-QA] screenshot reason=\(safeTag) bytes=\(png.count) path=\(outURL.lastPathComponent)")
        }
        #endif
    }
    #endif
}
