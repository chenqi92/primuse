import Foundation
import Testing
@testable import PrimuseKit

@Suite("Primuse LAN Multi-Protocol Service Discovery")
struct LANServiceDiscoveryTests {

    @Test("Subsonic ping envelope distinguishes Navidrome, Gonic, Airsonic, ZSpace, and generic Subsonic")
    func classifiesSubsonicFamilyImplementations() {
        let navidrome = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200,
            bodyPrefix: #"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"navidrome","serverVersion":"0.58.0","openSubsonic":true,"error":{"code":10,"message":"missing parameter: 'u'"}}}"#
        )
        #expect(LANHostServiceProber.classifySubsonicPingResponse(navidrome, port: 4040) == .navidrome)

        let gonic = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200,
            bodyPrefix: #"{"subsonic-response":{"status":"failed","version":"1.15.0","type":"gonic","serverVersion":"v0.19.0","openSubsonic":true}}"#
        )
        #expect(LANHostServiceProber.classifySubsonicPingResponse(gonic, port: 4747) == .gonic)

        let airsonic = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200,
            bodyPrefix: #"{"subsonic-response":{"status":"failed","version":"1.15.0","type":"airsonic-advanced"}}"#
        )
        #expect(LANHostServiceProber.classifySubsonicPingResponse(airsonic, port: 4040) == .airsonic)

        let zspacePortFallback = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200,
            bodyPrefix: #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":10}}}"#
        )
        #expect(LANHostServiceProber.classifySubsonicPingResponse(zspacePortFallback, port: 8025) == .zspace)
        #expect(LANHostServiceProber.classifySubsonicPingResponse(zspacePortFallback, port: 4040) == .subsonic)
    }

    @Test("Active NAS host prober discovers Navidrome, Audiobookshelf, Synology + Audio Station, Feiniu Music, Ting Reader, and OpenList")
    func probesActiveMusicAndAudiobookServices() async {
        let prober = LANHostServiceProber(loader: { probe in
            let url = probe.url.absoluteString
            if url.hasPrefix("http://192.168.1.30:4533/rest/ping.view") {
                return .init(
                    statusCode: 200,
                    bodyPrefix: #"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"navidrome","openSubsonic":true}}"#
                )
            }
            if url == "http://192.168.1.30:13378/status" {
                return .init(statusCode: 200, bodyPrefix: #"{"app":"audiobookshelf","isInit":true,"language":"zh-cn"}"#)
            }
            if url == "http://192.168.1.30:3000/api/stats" {
                return .init(statusCode: 200, bodyPrefix: #"{"total_books":42,"total_chapters":680,"total_duration":120400}"#)
            }
            if url == "http://192.168.1.30:5666/music/" {
                return .init(statusCode: 200, bodyPrefix: "<html><title>飞牛音乐</title><script src=\"/music/assets/index.js\"></script></html>")
            }
            if url == "http://192.168.1.30:5244/api/public/settings" {
                return .init(statusCode: 200, bodyPrefix: #"{"code":200,"data":{"allow_indexed":"false","site_title":"MusicVault","version":"v4.0"}}"#)
            }
            if url.hasPrefix("https://192.168.1.30:5001/webapi/query.cgi") {
                return .init(
                    statusCode: 200,
                    bodyPrefix: #"{"data":{"SYNO.API.Auth":{"maxVersion":7},"SYNO.AudioStation.Info":{"maxVersion":4}},"success":true}"#
                )
            }
            throw SourceServiceProbeFailure(.connectionFailed)
        })

        let discovered = await prober.probeActiveHost("192.168.1.30", preferredName: "StudioNAS")
        let types = Set(discovered.map(\.sourceType))
        #expect(types.contains(.navidrome))
        #expect(types.contains(.audiobookshelf))
        #expect(types.contains(.tingReader))
        #expect(types.contains(.fnMusic))
        #expect(types.contains(.openList))
        #expect(types.contains(.synology))
        #expect(types.contains(.synologyAudioStation))
    }

    @Test("Blank fnOS desktop without Feiniu Music installed is not misreported as fnMusic")
    func rejectsGenericFnOSWithoutMusicApp() {
        let genericDesktop = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200,
            bodyPrefix: "<html><head><title>fnOS</title></head><body>Desktop</body></html>"
        )
        #expect(LANHostServiceProber.matchesFeiniuMusicFrontend(genericDesktop) == false)

        let installedMusic = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200,
            bodyPrefix: "<html><head><title>飞牛音乐</title></head></html>"
        )
        #expect(LANHostServiceProber.matchesFeiniuMusicFrontend(installedMusic) == true)
    }

    @Test("Emby/Jellyfin UDP 7359, Plex GDM 32414, and SSDP MediaServer packet parsing")
    func parsesBroadcastAndMulticastAnnouncements() {
        let embyData = Data(#"{"Address":"http://192.168.1.90:8096","Id":"123456","Name":"Music Emby","EndpointAddress":"192.168.1.2:9999"}"#.utf8)
        let emby = LANDiscoveryPacketParser.parseMediaBrowserPacket(embyData, fromHost: "192.168.1.90", defaultFlavor: .emby)
        #expect(emby?.name == "Music Emby")
        #expect(emby?.port == 8096)

        let plexPacket = "HTTP/1.0 200 OK\r\nContent-Type: plex/media-server\r\nName: HiFiPlex\r\nPort: 32400\r\n\r\n"
        let plex = LANDiscoveryPacketParser.parsePlexGDMPacket(plexPacket, fromHost: "192.168.1.91")
        #expect(plex?.name == "HiFiPlex")
        #expect(plex?.host == "192.168.1.91")

        let exact = SourceAddressFormPolicy.exactAddress(
            host: "192.168.1.90/emby",
            port: 9443,
            useSsl: true,
            sourceType: .emby
        )
        #expect(exact == "https://192.168.1.90:9443/emby")
    }

    @Test("Subnet sweep discovers a bare Docker Navidrome host and skips already-probed hosts")
    func subnetSweepFindsBareDockerNavidrome() async {
        let prober = LANHostServiceProber(
            loader: { probe in
                if probe.url.host == "192.168.1.77", probe.url.port == 4533 {
                    return .init(
                        statusCode: 200,
                        bodyPrefix: #"{"subsonic-response":{"status":"failed","version":"1.16.1","type":"navidrome"}}"#
                    )
                }
                throw SourceServiceProbeFailure(.connectionFailed)
            },
            tcpProber: { host, port, _ in
                host == "192.168.1.77" && port == 4533
            }
        )

        let box = CollectedServicesBox()
        await prober.sweepSubnetHosts(
            ["192.168.1.10", "192.168.1.77", "192.168.1.78"],
            skipping: ["192.168.1.10"],
            ports: [4533, 13378]
        ) { found in
            await box.append(found)
        }

        let collected = await box.items
        #expect(collected.count == 1)
        #expect(collected.first?.sourceType == .navidrome)
        #expect(collected.first?.host == "192.168.1.77")
        #expect(collected.first?.port == 4533)
    }
}

private actor CollectedServicesBox {
    var items: [LANDiscoveredService] = []
    func append(_ batch: [LANDiscoveredService]) { items.append(contentsOf: batch) }
}
