import Foundation
import Testing
@testable import PrimuseKit

struct EQPresetLibraryTests {
    private let speaker = EQOutputDevice(id: EQOutputDevice.builtInID, name: "iPhone", kind: .builtInSpeaker)
    private let buds = EQOutputDevice(id: "AA:BB-tacl", name: "Buds", kind: .bluetooth)
    private let dac = EQOutputDevice(id: "usb:dac", name: "DAC", kind: .usb)
    private let curve: [Float] = [1, 2, 3, 4, 5, 4, 3, 2, 1, 0]

    @Test func playerSymbolFollowsTheOutputDevice() {
        func symbol(_ name: String, _ kind: EQOutputDevice.Kind) -> String? {
            EQOutputDevice(id: name, name: name, kind: kind).playerSymbolName
        }
        #expect(speaker.playerSymbolName == nil)
        #expect(symbol("陈琦的AirPods Pro", .bluetooth) == "airpodspro")
        #expect(symbol("AirPods Max", .bluetooth) == "airpodsmax")
        #expect(symbol("Pax的 AirPods 4", .bluetooth) == "airpods.gen4")
        #expect(symbol("AirPods (4th generation)", .bluetooth) == "airpods.gen4")
        #expect(symbol("AirPods 3", .bluetooth) == "airpods.gen3")
        #expect(symbol("AirPods (3rd generation)", .bluetooth) == "airpods.gen3")
        #expect(symbol("Someone’s AirPods", .bluetooth) == "airpods")
        #expect(symbol("Beats Studio Pro", .bluetooth) == "beats.headphones")
        #expect(symbol("WH-1000XM5", .bluetooth) == "headphones")
        #expect(symbol("JBL Flip 6 Speaker", .bluetooth) == "hifispeaker")
        #expect(symbol("客厅音箱", .bluetooth) == "hifispeaker")
        #expect(symbol("书房音响", .bluetooth) == "hifispeaker")
        #expect(symbol("Headphones", .headphones) == "headphones")
        #expect(symbol("客厅 HomePod mini", .airPlay) == "homepodmini")
        #expect(symbol("HomePod", .airPlay) == "homepod")
        #expect(symbol("Living Room Apple TV", .airPlay) == "appletv")
        #expect(symbol("音响", .airPlay) == "hifispeaker")
        #expect(symbol("客厅回音壁", .airPlay) == "hifispeaker")
        #expect(symbol("Sonos Soundbar", .airPlay) == "hifispeaker")
        #expect(symbol("客厅", .airPlay) == "airplayaudio")
        #expect(symbol("Sound Move-6997", .airPlay) == "hifispeaker")
        #expect(symbol("Xiaomi SOUND Move_A30B", .airPlay) == "hifispeaker")
        #expect(symbol("Sound Movement", .airPlay) == "airplayaudio")
        #expect(symbol("Sound Move TV", .airPlay) == "airplayaudio")
        #expect(symbol("Sound Move-6997", .bluetooth) == "headphones")
        #expect(symbol("CarPlay", .carAudio) == "car")
        #expect(symbol("TV", .hdmi) == "tv")
        #expect(dac.playerSymbolName == "cable.connector")
    }

    @MainActor
    @Test func thirdPartyEarbudsUseUnrestrictedEarbudsSymbolAndRespectPreference() {
        func symbol(
            _ name: String,
            _ kind: EQOutputDevice.Kind = .bluetooth,
            preference: EQOutputDevice.BluetoothGlyphPreference = .automatic
        ) -> String? {
            EQOutputDevice(id: name, name: name, kind: kind).playerSymbolName(bluetoothPreference: preference)
        }
        // 第三方真无线耳机只返回无限制通用符号 earbuds，绝不冒用受限的 airpods 符号。
        for name in ["Airplus4", "Galaxy Buds2 Pro", "Sony WF-1000XM5", "HUAWEI FreeBuds Pro", "无线耳塞"] {
            #expect(symbol(name) == "earbuds", "\(name)")
        }
        // 用户显式指定蓝牙图标偏好时对通用蓝牙耳机生效，但不改写苹果/Beats/音箱。
        #expect(symbol("WH-1000XM5", preference: .earbuds) == "earbuds")
        #expect(symbol("Airplus4", preference: .headphones) == "headphones")
        #expect(symbol("AirPods Pro", preference: .headphones) == "airpodspro")
        #expect(symbol("JBL Flip 6 Speaker", preference: .earbuds) == "hifispeaker")
        #expect(EQOutputDevice.BluetoothGlyphPreference.resolved(rawValue: "unknown") == .automatic)
    }

    @MainActor
    @Test func speakerPreferenceDrawsGenericBluetoothDevicesAsSpeakers() {
        func symbol(_ name: String, _ kind: EQOutputDevice.Kind = .bluetooth) -> String? {
            EQOutputDevice(id: name, name: name, kind: kind).playerSymbolName(bluetoothPreference: .speaker)
        }
        // 名字认不出是音箱的普通蓝牙设备（这次反馈里的「IN 糖 6」）也画成音箱。
        for name in ["IN糖6(63:EF)", "WH-1000XM5", "Galaxy Buds2 Pro", "JBL Flip 6 Speaker"] {
            #expect(symbol(name) == "hifispeaker", "\(name)")
        }
        // 受限品牌符号、有线耳机、隔空播放不受这项影响。
        #expect(symbol("AirPods Pro") == "airpodspro")
        #expect(symbol("Beats Studio Pro") == "beats.headphones")
        #expect(symbol("Headphones", .headphones) == "headphones")
        #expect(symbol("HomePod", .airPlay) == "homepod")
        #expect(EQOutputDevice.BluetoothGlyphPreference.resolved(rawValue: "speaker") == .speaker)
        #expect(EQOutputDevice.BluetoothGlyphPreference.allCases.map(\.rawValue) == ["automatic", "earbuds", "headphones", "speaker"])
        #expect(EQOutputDevice.BluetoothGlyphPreference.speaker.previewSymbolName == "hifispeaker")
        #expect(EQOutputDevice.BluetoothGlyphPreference.earbuds.previewSymbolName == "earbuds")
        #expect(EQOutputDevice.BluetoothGlyphPreference.automatic.previewSymbolName == "headphones")
    }

    @MainActor
    @Test func bluetoothGlyphFollowsUIDAcrossRenamesAndRestartsWithoutChangingAudioOrGlobalPreference() throws {
        let suite = "BluetoothGlyphs.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = EQOutputDevice(id: "uid-A", name: "Living Room", kind: .bluetooth)
        let second = EQOutputDevice(id: "uid-B", name: first.name, kind: .bluetooth)
        let glyphs = BluetoothOutputGlyphs(defaults: defaults)

        glyphs.updateOutput(first, portUID: first.id)
        #expect(first.playerSymbolName(bluetoothPreference: .earbuds, deviceGlyphs: glyphs) == "earbuds")
        glyphs.select(.speaker, for: first)
        #expect(first.playerSymbolName(bluetoothPreference: .earbuds, deviceGlyphs: glyphs) == "hifispeaker")
        #expect(first.playerSymbolName == "headphones")
        let saved = try #require(defaults.persistentDomain(forName: suite))
        #expect(saved.count == 1)
        #expect(saved.values.first as? String == "speaker")
        #expect(!saved.keys.contains { $0.contains(first.name) || $0.contains(first.id) })

        glyphs.updateOutput(nil, portUID: nil)
        glyphs.updateOutput(second, portUID: second.id)
        #expect(second.playerSymbolName(bluetoothPreference: .earbuds, deviceGlyphs: glyphs) == "earbuds")
        glyphs.select(.headphones, for: second)
        glyphs.select(.earbuds, for: first)
        #expect(second.playerSymbolName(bluetoothPreference: .speaker, deviceGlyphs: glyphs) == "headphones")

        let reopened = BluetoothOutputGlyphs(defaults: defaults)
        let renamed = EQOutputDevice(id: first.id, name: "Office", kind: .bluetooth)
        reopened.updateOutput(renamed, portUID: renamed.id)
        #expect(reopened.selection(for: renamed) == .speaker)
        reopened.select(.automatic, for: renamed)
        #expect(renamed.playerSymbolName(bluetoothPreference: .earbuds, deviceGlyphs: reopened) == "earbuds")
        #expect(defaults.persistentDomain(forName: suite)?.count == 1)
        reopened.updateOutput(second, portUID: second.id)
        #expect(reopened.selection(for: second) == .headphones)
        reopened.updateOutput(first, portUID: first.id)
        #expect(reopened.selection(for: first) == .automatic)
    }

    @MainActor
    @Test func bluetoothGlyphRequiresOneReliableUnrecognizedBluetoothOutput() throws {
        let suite = "BluetoothGlyphs.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let glyphs = BluetoothOutputGlyphs(defaults: defaults)
        let fallback = EQOutputDevice(id: "BluetoothA2DPOutput|Room", name: "Room", kind: .bluetooth)
        let device = EQOutputDevice(id: "port-01", name: "Room", kind: .bluetooth)
        for uid: String? in [nil, "", "  ", "another-uid"] {
            glyphs.updateOutput(fallback, portUID: uid)
            #expect(glyphs.selection(for: fallback) == nil)
            glyphs.select(.speaker, for: fallback)
        }
        let nameOnly = EQOutputDevice(id: "Room", name: "Room", kind: .bluetooth)
        glyphs.updateOutput(nameOnly, portUID: nameOnly.id)
        #expect(glyphs.selection(for: nameOnly) == nil)
        #expect(defaults.persistentDomain(forName: suite)?.isEmpty != false)

        glyphs.updateOutput(device, portUID: device.id)
        glyphs.select(.earbuds, for: device)
        glyphs.updateOutput(device, portUID: nil)
        #expect(glyphs.selection(for: device) == nil)
        #expect(device.playerSymbolName(bluetoothPreference: .speaker, deviceGlyphs: glyphs) == "hifispeaker")
        for kind: EQOutputDevice.Kind in [.airPlay, .carAudio, .headphones, .builtInSpeaker, .usb, .hdmi, .other] {
            let other = EQOutputDevice(id: device.id, name: device.name, kind: kind)
            glyphs.updateOutput(other, portUID: other.id)
            #expect(glyphs.selection(for: other) == nil)
            #expect(other.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == other.playerSymbolName)
        }
        for name in ["AirPods Pro", "Beats Studio", "Room Speaker", "Galaxy Buds2"] {
            let known = EQOutputDevice(id: device.id, name: name, kind: .bluetooth)
            glyphs.updateOutput(known, portUID: known.id)
            #expect(glyphs.selection(for: known) == nil)
            #expect(known.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == known.playerSymbolName)
            glyphs.select(.speaker, for: known)
        }
        glyphs.updateOutput(device, portUID: device.id)
        #expect(glyphs.selection(for: device) == .earbuds)
    }

    @Test func airPlayBonjourTXTRecordsResolveFirstPartyStereoPairsSpeakersAndTVs() throws {
        // 真实局域网样例：按房间命名的双 HomePod 第 2 代立体声对
        let livingRoomHomePods = try #require(EQOutputDevice.airPlayEndpoint(
            serviceType: "_airplay._tcp.",
            serviceName: "客厅",
            txt: [
                "deviceid": "7A:D0:89:0B:2F:DC",
                "gid": "8A87EC95-960C-46D3-AABC-2966A25816B1+7E31FC98-35BD-4B02-990B-58ACA8DEBEC4",
                "model": "AudioAccessory6,1",
                "psi": "78D0890B-2FDC-4DDF-910E-A2C4FCD7FF0B",
                "features": "0x4A7FCA00,0x3C354BD0"
            ]
        ))
        #expect(livingRoomHomePods.symbol == "homepod.2")

        // 单台 HomePod 与 HomePod mini（单台 / 立体声对）
        #expect(EQOutputDevice.airPlayBonjourSymbol(model: "AudioAccessory1,1", features: "0x4A7FCA00,0x3C354BD0") == "homepod")
        #expect(EQOutputDevice.airPlayBonjourSymbol(model: "AudioAccessory5,1", features: "0x4A7FCA00,0x3C354BD0") == "homepodmini")
        #expect(EQOutputDevice.airPlayBonjourSymbol(model: "AudioAccessory5,1", features: "0x4A7FCA00", groupID: "A+B") == "homepodmini.2")

        // 第三方纯音频回音壁（SONY HT-A5000：Bit 0 视频与 Bit 7 屏幕镜像均为 0）
        #expect(EQOutputDevice.airPlayBonjourSymbol(
            model: nil, features: "0x81", serviceName: "Sound Move-6997"
        ) == "hifispeaker")
        #expect(EQOutputDevice.airPlayBonjourSymbol(
            model: "AppleTV14,1", features: "0x81", serviceName: "Sound Move-6997"
        ) == "appletv")

        let sonySoundbar = try #require(EQOutputDevice.airPlayEndpoint(
            serviceType: "_airplay._tcp",
            serviceName: "餐厅",
            txt: [
                "deviceid": "38:7C:76:5E:11:26",
                "features": "0x445F8A00,0x1C340",
                "model": "HT-A5000",
                "manufacturer": "SONY"
            ]
        ))
        #expect(sonySoundbar.symbol == "hifispeaker")

        // 纯 `_raop._tcp` 老款隔空播放音箱
        let raopSpeaker = try #require(EQOutputDevice.airPlayEndpoint(
            serviceType: "_raop._tcp.",
            serviceName: "387C765E1126@书房",
            txt: [
                "am": "HT-A5000",
                "ft": "0x445F8A00,0x1C340"
            ]
        ))
        #expect(raopSpeaker.serviceName == "书房")
        #expect(raopSpeaker.symbol == "hifispeaker")

        // Apple TV、Mac 与支持视频/投屏的第三方电视
        #expect(EQOutputDevice.airPlayBonjourSymbol(model: "AppleTV14,1", features: "0x4A7FDFD5,0x3C177FDE") == "appletv")
        #expect(EQOutputDevice.airPlayBonjourSymbol(model: "Mac14,3", features: "0x4A7FCFD5,0x38174FDE", serviceName: "Mac mini") == "desktopcomputer")
        #expect(EQOutputDevice.airPlayBonjourSymbol(model: "Mac14,9", features: "0x4A7FCFD5,0x38174FDE", serviceName: "我的MacBook Pro") == "laptopcomputer")
        #expect(EQOutputDevice.airPlayBonjourSymbol(model: "XR-75X91L", features: "0x4A7FDFD5,0x3C177FDE", serviceName: "主卧") == "tv")

        // UID 中的硬件标识优先于同名服务，避免多房间同名设备混淆
        let duplicateTV = EQOutputDevice.AirPlayBonjourEndpoint(
            serviceName: "客厅",
            identifiers: ["9edcc01036c7"],
            symbol: "tv",
            isAirPlay2Service: true
        )
        let routeByMAC = EQOutputDevice(id: "7A:D0:89:0B:2F:DC-airplay", name: "客厅", kind: .airPlay)
        #expect(routeByMAC.matchingAirPlayBonjourSymbol(
            in: [duplicateTV, livingRoomHomePods],
            portUID: routeByMAC.id
        ) == "homepod.2")

        // UID 无硬件号时回退按实例名匹配；_airplay._tcp 优先于同设备的 _raop._tcp
        let livingRoomRAOP = try #require(EQOutputDevice.airPlayEndpoint(
            serviceType: "_raop._tcp",
            serviceName: "7AD0890B2FDC@客厅",
            txt: ["am": "AudioAccessory6,1", "ft": "0x4A7FCA00,0x3C354BD0"]
        ))
        #expect(livingRoomRAOP.symbol == "homepod")
        let routeByName = EQOutputDevice(id: "opaque-route-id", name: "客厅", kind: .airPlay)
        #expect(routeByName.matchingAirPlayBonjourSymbol(
            in: [livingRoomRAOP, livingRoomHomePods],
            portUID: routeByName.id
        ) == "homepod.2")
    }

    @Test func currentOutputFollowsTheOnlyAirPlayReceiverDuringRouteChanges() {
        let move = EQOutputDevice(id: "receiver", name: "Sound Move-6997", kind: .airPlay)
        let tv = EQOutputDevice(id: "screen", name: "Apple TV", kind: .airPlay)
        let snapshots = [[speaker], [speaker, move], [move], [speaker, tv], [speaker], []]
        #expect(snapshots.map { EQOutputDevice.currentRouteOutput($0)?.playerSymbolName }
            == [nil, "hifispeaker", "hifispeaker", "appletv", nil, nil])
        #expect(EQOutputDevice.currentRouteOutput([speaker, move, tv]) == speaker)
        #expect(EQOutputDevice.currentRouteOutput([speaker, buds, move]) == speaker)
        #expect(EQOutputDevice.currentRouteOutput([dac, move]) == dac)
        // 端口标识取自同一个端口，所以排第几也要对。
        #expect((snapshots + [[speaker, move, tv], [speaker, buds, move], [move, speaker], [dac, move]])
            .map(EQOutputDevice.currentRouteOutputIndex) == [0, 1, 0, 1, 0, nil, 0, 0, 0, 0])
    }

    @Test func genericAirPlayPortsUseOnlyPositiveSpeakerEvidence() throws {
        let selected = EQOutputDevice.airPlayRouteName("AirPlay", dataSource: "Sound Move‑6997")
        #expect(EQOutputDevice(id: "port", name: selected, kind: .airPlay).playerSymbolName == "hifispeaker")
        #expect(EQOutputDevice.airPlayRouteName("Apple TV", dataSource: selected) == "Apple TV")
        let localized = EQOutputDevice.airPlayRouteName("隔空播放", dataSource: "小米 Sound Move-6997")
        #expect(EQOutputDevice(id: "port", name: localized, kind: .airPlay).playerSymbolName == "hifispeaker")
        #expect(EQOutputDevice(id: "AirPlay:Sound Move-6997", name: "AirPlay", kind: .airPlay).playerSymbolName == "hifispeaker")
        #expect(EQOutputDevice(id: "AirPlay", name: "AirPlay", kind: .airPlay).playerSymbolName == "airplayaudio")
        #expect(EQOutputDevice(id: "room", name: "Sound Move-6997 + TV", kind: .airPlay).playerSymbolName == "airplayaudio")

        let device = EQOutputDevice(id: "38:7C:76:5E:11:26-airplay", name: "AirPlay", kind: .airPlay)
        let raop = try #require(EQOutputDevice.airPlayEndpoint(
            serviceType: "_raop._tcp", serviceName: "387C765E1126@Sound Move-6997", txt: [:]
        ))
        #expect(device.matchingAirPlayBonjourSymbol(in: [raop], portUID: device.id) == "hifispeaker")
        #expect(device.matchingAirPlayBonjourSymbol(in: [raop], portUID: "unrelated") == nil)
        #expect(EQOutputDevice.airPlayBonjourSymbol(
            model: "Xiaomi Sound Move", features: "0x81", serviceName: "Room"
        ) == "hifispeaker")
    }

    @MainActor
    @Test func lateBonjourResultCannotReplaceCurrentSpeakerOrUserChoice() throws {
        let suite = "AirPlayGlyphs.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let glyphs = BluetoothOutputGlyphs(defaults: defaults)
        let old = EQOutputDevice(id: "first", name: "Room", kind: .airPlay)
        let move = EQOutputDevice(id: "second", name: "Sound Move-6997", kind: .airPlay)
        glyphs.updateOutput(old, portUID: old.id)
        glyphs.updateOutput(move, portUID: move.id)
        glyphs.recordAirPlayBonjourSymbol("tv", for: move, portUID: move.id)
        #expect(move.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == "hifispeaker")
        glyphs.selectAirPlay(.tv, for: move)
        glyphs.recordAirPlayBonjourSymbol("homepod", for: old, portUID: old.id)
        #expect(glyphs.airPlaySelection(for: move) == .tv)
        #expect(move.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == "tv")
        glyphs.updateOutput(nil, portUID: nil)
        glyphs.recordAirPlayBonjourSymbol("homepod", for: move, portUID: move.id)
        #expect(glyphs.airPlayBonjourSymbol(for: move) == nil)
    }

    @MainActor
    @Test func airPlayGlyphsPersistBonjourModelsAndAllowManualGenericOverrideForUnidentifiedTargets() throws {
        let suite = "AirPlayGlyphs.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let glyphs = BluetoothOutputGlyphs(defaults: defaults)
        let unknownSpeaker = EQOutputDevice(id: "38:7C:76:5E:11:26-airplay", name: "书房", kind: .airPlay)

        // 未获本地网络授权或尚未扫到 Bonjour 时，允许用户手动指定为音箱或电视并按 UID 持久化
        glyphs.updateOutput(unknownSpeaker, portUID: unknownSpeaker.id)
        #expect(glyphs.airPlaySelection(for: unknownSpeaker) == .automatic)
        #expect(unknownSpeaker.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == "airplayaudio")
        glyphs.selectAirPlay(.speaker, for: unknownSpeaker)
        #expect(unknownSpeaker.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == "hifispeaker")

        // 重启后恢复手动选择；切换回自动则跟随 Bonjour 识别并缓存的硬件图标
        let reopened = BluetoothOutputGlyphs(defaults: defaults)
        reopened.updateOutput(unknownSpeaker, portUID: unknownSpeaker.id)
        #expect(reopened.airPlaySelection(for: unknownSpeaker) == .speaker)
        reopened.recordAirPlayBonjourSymbol("hifispeaker", for: unknownSpeaker, portUID: unknownSpeaker.id)
        reopened.selectAirPlay(.tv, for: unknownSpeaker)
        #expect(unknownSpeaker.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: reopened) == "tv")
        reopened.selectAirPlay(.automatic, for: unknownSpeaker)
        #expect(unknownSpeaker.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: reopened) == "hifispeaker")

        // 一旦 Bonjour 确认为 Apple 第一方 HomePod，自动锁定专属品牌图标并收起手动通用选择器，且跨重启直接命中缓存
        let homePodRoom = EQOutputDevice(id: "7A:D0:89:0B:2F:DC-airplay", name: "客厅", kind: .airPlay)
        reopened.updateOutput(homePodRoom, portUID: homePodRoom.id)
        #expect(reopened.airPlaySelection(for: homePodRoom) == .automatic)
        reopened.recordAirPlayBonjourSymbol("homepod.2", for: homePodRoom, portUID: homePodRoom.id)
        #expect(reopened.airPlaySelection(for: homePodRoom) == nil)
        #expect(homePodRoom.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: reopened) == "homepod.2")

        let coldStart = BluetoothOutputGlyphs(defaults: defaults)
        coldStart.updateOutput(homePodRoom, portUID: homePodRoom.id)
        #expect(coldStart.airPlaySelection(for: homePodRoom) == nil)
        #expect(homePodRoom.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: coldStart) == "homepod.2")
    }

    /// 端口标识每次连接都不同的音箱:重开后按名字找回选过的图标;没在播放时设置里也还能改。
    @MainActor
    @Test func anAirPlayIconSurvivesANewPortIDAndAnIdleSession() throws {
        let suite = "AirPlayGlyphs.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = EQOutputDevice(id: "route-1", name: "AirPlay", kind: .airPlay)
        let glyphs = BluetoothOutputGlyphs(defaults: defaults)
        #expect(glyphs.lastAirPlaySelection() == nil, "Nothing was ever chosen")
        glyphs.updateOutput(first, portUID: first.id)
        glyphs.selectAirPlay(.speaker, for: first)

        let reopened = BluetoothOutputGlyphs(defaults: defaults)
        #expect(reopened.lastAirPlaySelection()?.selection == .speaker, "Before anything plays")
        let second = EQOutputDevice(id: "route-2", name: "AirPlay", kind: .airPlay)
        reopened.updateOutput(second, portUID: second.id)
        #expect(reopened.airPlaySelection(for: second) == .speaker)
        #expect(second.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: reopened) == "hifispeaker")
        #expect(reopened.lastAirPlaySelection() == nil, "The connected device has its own row")

        reopened.selectAirPlay(.automatic, for: second)
        let third = BluetoothOutputGlyphs(defaults: defaults)
        third.updateOutput(second, portUID: second.id)
        #expect(third.airPlaySelection(for: second) == .automatic, "Following the default sticks")
        third.updateOutput(nil, portUID: nil)
        third.selectLastAirPlay(.tv)
        #expect(third.lastAirPlaySelection()?.selection == .tv)
        third.updateOutput(second, portUID: second.id)
        #expect(third.airPlaySelection(for: second) == .tv)

        let bedroom = EQOutputDevice(id: "route-3", name: "Bedroom", kind: .airPlay)
        third.updateOutput(bedroom, portUID: bedroom.id)
        #expect(third.airPlaySelection(for: bedroom) == .automatic, "Another speaker keeps its own choice")
    }

    /// 每条用例一份独立的设置；`relaunched()` 相当于杀掉 App 重开。
    @MainActor
    private struct GlyphSession {
        let suite = "OutputGlyphs.\(UUID())"
        let defaults: UserDefaults
        var glyphs: BluetoothOutputGlyphs

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            glyphs = BluetoothOutputGlyphs(defaults: defaults)
        }

        mutating func relaunch() { glyphs = BluetoothOutputGlyphs(defaults: defaults) }
        func setDefault(_ choice: EQOutputDevice.AirPlayGlyphPreference) {
            defaults.set(choice.rawValue, forKey: EQOutputDevice.AirPlayGlyphPreference.storageKey)
        }
        func symbol(_ device: EQOutputDevice) -> String? {
            device.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs)
        }
        func connect(_ device: EQOutputDevice) { glyphs.updateOutput(device, portUID: device.id) }
        func disconnect() { glyphs.updateOutput(nil, portUID: nil) }
        func finish() { defaults.removePersistentDomain(forName: suite) }
    }

    /// 从没连过隔空播放设备、App 刚装好时，全局默认也读得到、设得上，连上音箱就生效。
    @MainActor
    @Test func theAirPlayDefaultWorksWithoutAnyHistory() throws {
        var session = try GlyphSession()
        defer { session.finish() }
        #expect(session.glyphs.airPlayDefault == .automatic)
        #expect(session.glyphs.adjustableAirPlay == nil)
        #expect(session.glyphs.adjustableAirPods == nil)
        #expect(session.defaults.persistentDomain(forName: session.suite)?.isEmpty != false, "Reading never writes")

        session.setDefault(.speaker)
        #expect(session.glyphs.airPlayDefault == .speaker, "No relaunch needed")
        session.relaunch()
        let room = EQOutputDevice(id: "route-1", name: "书房", kind: .airPlay)
        #expect(session.symbol(room) == "hifispeaker", "Even before the route monitor reports it")
        session.connect(room)
        #expect(session.symbol(room) == "hifispeaker")
        #expect(room.playerSymbolName(bluetoothPreference: .automatic, airPlayPreference: .tv, deviceGlyphs: session.glyphs) == "tv",
                "A view passes the value it observes")
        session.glyphs.recordAirPlayBonjourSymbol("tv", for: room, portUID: room.id)
        #expect(session.symbol(room) == "hifispeaker", "A misread model cannot override the choice")
        session.setDefault(.automatic)
        #expect(session.symbol(room) == "tv")
        #expect(EQOutputDevice.AirPlayGlyphPreference.storageKey == "playerAirPlayOutputGlyph")
    }

    @MainActor
    @Test func theAirPlayDefaultNeverReplacesAppleHardwareOrOtherOutputs() throws {
        let session = try GlyphSession()
        defer { session.finish() }
        session.setDefault(.tv)
        for (name, symbol) in [("客厅 HomePod", "homepod"), ("HomePod mini", "homepodmini"), ("Living Room Apple TV", "appletv"),
                               ("我的MacBook Pro", "laptopcomputer"), ("书房的 Mac mini", "desktopcomputer"), ("iMac", "desktopcomputer")] {
            let device = EQOutputDevice(id: "id-" + name, name: name, kind: .airPlay)
            session.connect(device)
            #expect(session.symbol(device) == symbol, "\(name)")
            #expect(session.glyphs.airPlaySelection(for: device) == nil, "\(name)")
            session.glyphs.selectAirPlay(.speaker, for: device)
            #expect(session.symbol(device) == symbol, "\(name)")
        }
        // 名字里碰巧带着这几个字母的第三方音箱不算 Apple 硬件。
        for name in ["Primacoustic", "Tarmac Prowler", "Macadam"] {
            let device = EQOutputDevice(id: "id-" + name, name: name, kind: .airPlay)
            #expect(device.playerSymbolName == "airplayaudio", "\(name)")
            session.connect(device)
            #expect(session.symbol(device) == "tv", "\(name)")
        }
        for symbol in ["homepod.2", "appletv", "laptopcomputer", "desktopcomputer"] {
            let room = EQOutputDevice(id: "room-" + symbol, name: "客厅", kind: .airPlay)
            session.connect(room)
            #expect(session.symbol(room) == "tv", "Nothing confirms it yet")
            session.glyphs.recordAirPlayBonjourSymbol(symbol, for: room, portUID: room.id)
            #expect(session.symbol(room) == symbol)
            #expect(session.glyphs.airPlaySelection(for: room) == nil)
        }
        #expect(session.symbol(buds) == "earbuds")
        #expect(session.symbol(speaker) == nil)
        #expect(session.symbol(dac) == dac.playerSymbolName)
    }

    /// 单独选过的那台按自己的画，选回「跟随默认」才听全局的；两台音箱互不影响。
    @MainActor
    @Test func aDevicesOwnAirPlayIconWinsOverTheDefault() throws {
        var session = try GlyphSession()
        defer { session.finish() }
        let study = EQOutputDevice(id: "route-1", name: "书房", kind: .airPlay)
        let bedroom = EQOutputDevice(id: "route-2", name: "卧室", kind: .airPlay)
        session.connect(study)
        session.glyphs.selectAirPlay(.tv, for: study)
        session.setDefault(.speaker)
        #expect(session.symbol(study) == "tv")
        session.connect(bedroom)
        #expect(session.symbol(bedroom) == "hifispeaker")
        session.relaunch()
        let renumbered = EQOutputDevice(id: "route-9", name: " 书房 ", kind: .airPlay)
        session.connect(renumbered)
        #expect(session.symbol(renumbered) == "tv", "Matched by name after the port ID changed")
        session.glyphs.selectAirPlay(.automatic, for: renumbered)
        #expect(session.symbol(renumbered) == "hifispeaker")
    }

    /// 系统同时报手机扬声器和音箱，或只报一个通用标识时，选过的图标也要存得住。
    @MainActor
    @Test func anAirPlayIconIsNeverDroppedWithoutAReliablePortID() throws {
        var session = try GlyphSession()
        defer { session.finish() }
        let move = EQOutputDevice(id: "38:7C:76:5E:11:26-airplay", name: "客厅音响组", kind: .airPlay)
        let ports = [speaker, move]
        let index = try #require(EQOutputDevice.currentRouteOutputIndex(ports))
        session.glyphs.updateOutput(ports[index], portUID: ports[index].id)
        session.glyphs.selectAirPlay(.tv, for: move)
        #expect(session.symbol(move) == "tv")

        for (id, uid) in [("AirPlay", nil), ("AirPlay|书房", nil), ("书房", "书房")] as [(String, String?)] {
            session.defaults.removePersistentDomain(forName: session.suite)
            session.relaunch()
            let study = EQOutputDevice(id: id, name: "书房", kind: .airPlay)
            session.glyphs.updateOutput(study, portUID: uid)
            #expect(session.glyphs.adjustableAirPlay?.selection == .automatic, "\(id)")
            session.glyphs.selectAirPlay(.speaker, for: study)
            #expect(session.symbol(study) == "hifispeaker", "\(id)")
            session.relaunch()
            #expect(session.glyphs.adjustableAirPlay?.selection == .speaker, "\(id)")
            session.glyphs.selectLastAirPlay(.tv)
            session.glyphs.updateOutput(study, portUID: uid)
            #expect(session.symbol(study) == "tv", "\(id)")
        }

        // 菜单开着时音箱断开了：这一行写着它的名字，选的仍然记给它。
        session.disconnect()
        session.glyphs.selectAirPlay(.speaker, for: move)
        session.connect(move)
        #expect(session.symbol(move) == "hifispeaker")
    }

    /// 只要连过，不必先改过图标：杀掉 App 重开、没在播放时，设置里那两行还在。
    @MainActor
    @Test func connectedAirPlayAndAirPodsDevicesAreRememberedAfterRelaunch() throws {
        var session = try GlyphSession()
        defer { session.finish() }
        let move = EQOutputDevice(id: "route-1", name: "Sound Move-6997", kind: .airPlay)
        let airPods = EQOutputDevice(id: "AA:BB-tacl", name: "Pax的 AirPods", kind: .bluetooth)
        session.connect(move)
        session.connect(airPods)
        #expect(session.glyphs.adjustableAirPlay?.device == move, "The speaker keeps its row while the AirPods play")
        session.connect(buds)
        for _ in 0..<2 {
            session.relaunch()
            session.glyphs.updateOutput(speaker, portUID: nil)
            #expect(session.glyphs.adjustableAirPlay?.device == move)
            #expect(session.glyphs.adjustableAirPlay?.selection == .automatic)
            #expect(session.glyphs.adjustableAirPods?.device == airPods)
            #expect(session.glyphs.adjustableAirPods?.selection == .automatic)
        }
        session.glyphs.selectLastAirPods(.pro)
        session.glyphs.selectLastAirPlay(.speaker)
        session.relaunch()
        #expect(session.glyphs.adjustableAirPods?.selection == .pro)
        session.connect(airPods)
        #expect(session.symbol(airPods) == "airpodspro")
        session.connect(move)
        #expect(session.glyphs.airPlaySelection(for: move) == .speaker, "Reconnecting keeps the saved choice")

        // 换一副、换一台：那一行跟着换，原来选过的还在。
        let other = EQOutputDevice(id: "CC:DD-tacl", name: "Pax的 AirPods", kind: .bluetooth)
        session.connect(other)
        session.disconnect()
        #expect(session.glyphs.adjustableAirPods?.device == other)
        #expect(session.glyphs.adjustableAirPods?.selection == .automatic)
        session.connect(airPods)
        #expect(session.glyphs.airPodsSelection(for: airPods) == .pro)
        session.glyphs.selectAirPods(.automatic, for: airPods)
        #expect(session.symbol(airPods) == "airpods")
    }

    /// 苹果自己的设备不需要选图标，不占「上次连过」那一行，也不顶掉原来那台。
    @MainActor
    @Test func appleHardwareAndUnnamedRoutesDoNotReplaceTheRememberedSpeaker() throws {
        var session = try GlyphSession()
        defer { session.finish() }
        let unnamed = EQOutputDevice(id: "AirPlay", name: "AirPlay", kind: .airPlay)
        let homePod = EQOutputDevice(id: "7A:D0:89:0B:2F:DC-airplay", name: "客厅", kind: .airPlay)
        session.glyphs.updateOutput(unnamed, portUID: nil)
        #expect(session.glyphs.lastAirPlaySelection() == nil)
        session.connect(homePod)
        session.glyphs.recordAirPlayBonjourSymbol("homepod", for: homePod, portUID: homePod.id)
        session.disconnect()
        #expect(session.glyphs.adjustableAirPlay == nil, "Only Apple hardware was ever connected")

        let move = EQOutputDevice(id: "route-1", name: "Sound Move-6997", kind: .airPlay)
        session.connect(move)
        session.glyphs.updateOutput(unnamed, portUID: nil)
        session.connect(homePod)
        #expect(session.glyphs.adjustableAirPlay?.device == move, "The HomePod has no row of its own")
        session.connect(EQOutputDevice(id: "tv", name: "Apple TV", kind: .airPlay))
        session.relaunch()
        #expect(session.glyphs.adjustableAirPlay?.device == move)

        let secondHomePod = EQOutputDevice(id: "88:D0:89:0B:2F:DC-airplay", name: "卧室", kind: .airPlay)
        session.connect(secondHomePod)
        #expect(session.glyphs.adjustableAirPlay?.device == secondHomePod, "Unconfirmed, so it can still be set")
        session.glyphs.recordAirPlayBonjourSymbol("homepodmini", for: secondHomePod, portUID: secondHomePod.id)
        session.relaunch()
        #expect(session.glyphs.adjustableAirPlay?.device == move)
    }

    @Test func namesAreTrimmedCollapsedAndCapped() {
        #expect(EQPresetLibrary.normalizedName("  My \n  Buds  ") == "My Buds")
        #expect(EQPresetLibrary.normalizedName("   ") == nil)
        let long = String(repeating: "很", count: 60)
        #expect(EQPresetLibrary.normalizedName(long)?.count == EQPresetLibrary.maximumNameLength)
    }

    @Test func suggestedNameSkipsTakenNumbers() {
        var library = EQPresetLibrary()
        #expect(library.suggestedName(format: "Preset %d") == "Preset 1")
        _ = library.addPreset(named: "Preset 2", bands: curve, id: "a")
        #expect(library.suggestedName(format: "Preset %d") == "Preset 3")
        _ = library.addPreset(named: "preset 3", bands: curve, id: "b")
        #expect(library.suggestedName(format: "Preset %d") == "Preset 4")
    }

    @Test func addRenameUpdateAndRemove() {
        var library = EQPresetLibrary()
        let added = library.addPreset(named: " Car ", bands: curve, id: "x")
        #expect(added?.id == "user.x")
        #expect(added?.name == "Car")
        #expect(library.addPreset(named: "", bands: curve) == nil)
        #expect(library.addPreset(named: "Bad", bands: [1, 2]) == nil)

        let renamed = library.renamePreset(id: "user.x", to: "Truck")
        let blankRename = library.renamePreset(id: "user.x", to: "  ")
        #expect(renamed)
        #expect(!blankRename)
        #expect(library.userPreset(id: "user.x")?.name == "Truck")

        let flat = Array(repeating: Float(0), count: 10)
        let updated = library.updatePreset(id: "user.x", bands: flat)
        #expect(updated)
        #expect(library.userPreset(id: "user.x")?.bands == flat)

        library.setBinding(device: buds, presetID: "user.x")
        library.unboundPresetID = "user.x"
        library.removePreset(id: "user.x")
        #expect(library.userPresets.isEmpty)
        #expect(library.bindings.isEmpty)
        #expect(library.unboundPresetID == nil)
    }

    @Test func customAndUnknownPresetsCannotBeBound() {
        var library = EQPresetLibrary()
        library.setBinding(device: buds, presetID: EQPreset.customID)
        library.setBinding(device: dac, presetID: "user.missing")
        #expect(library.bindings.isEmpty)
        library.setBinding(device: buds, presetID: "bass")
        library.setBinding(device: buds, presetID: "rock")
        #expect(library.bindings.count == 1)
        #expect(library.binding(for: buds.id)?.presetID == "rock")
        library.setBinding(device: buds, presetID: nil)
        #expect(library.bindings.isEmpty)
    }

    @Test func roundTripDropsBrokenEntries() throws {
        var library = EQPresetLibrary()
        _ = library.addPreset(named: "Mine", bands: curve, id: "m")
        library.setBinding(device: dac, presetID: "user.m")
        library.setBinding(device: buds, presetID: "jazz")
        library.currentBelongsToBoundDevice = true
        library.unboundPresetID = "vocal"
        let decoded = EQPresetLibrary.decode(library.encoded())
        #expect(decoded == library)

        var broken = library
        broken.userPresets.append(EQPreset(id: "no-prefix", name: "X", bands: curve))
        broken.userPresets.append(EQPreset(id: "user.short", name: "Y", bands: [1]))
        broken.bindings.append(EQDevicePresetBinding(device: speaker, presetID: "user.short"))
        let cleaned = EQPresetLibrary.decode(broken.encoded())
        #expect(cleaned.userPresets.map(\.id) == ["user.m"])
        #expect(cleaned.bindings.map(\.presetID) == ["user.m", "jazz"])
        #expect(EQPresetLibrary.decode(nil) == EQPresetLibrary())
        #expect(EQPresetLibrary.decode(Data("garbage".utf8)) == EQPresetLibrary())
    }

    @Test func boundDeviceSwitchesAndLeavingRestoresThePreviousCurve() {
        var library = EQPresetLibrary()
        library.setBinding(device: buds, presetID: "bass")

        // 一开始在扬声器上,用户用的是「人声」。
        EQDevicePresetSwitchPolicy.userSelected(presetID: "vocal", on: speaker, library: &library)
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: speaker, currentPresetID: "vocal", library: &library) == nil)

        let onBuds = EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: buds, currentPresetID: "vocal", library: &library)
        #expect(onBuds == "bass")
        #expect(library.unboundPresetID == "vocal")
        #expect(library.currentBelongsToBoundDevice)

        let back = EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: speaker, currentPresetID: "bass", library: &library)
        #expect(back == "vocal")
        #expect(!library.currentBelongsToBoundDevice)
    }

    @Test func movingBetweenBoundDevicesKeepsTheUnboundMemory() {
        var library = EQPresetLibrary()
        library.setBinding(device: buds, presetID: "bass")
        library.setBinding(device: dac, presetID: "classical")
        EQDevicePresetSwitchPolicy.userSelected(presetID: "rock", on: speaker, library: &library)

        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: buds, currentPresetID: "rock", library: &library) == "bass")
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: dac, currentPresetID: "bass", library: &library) == "classical")
        #expect(library.unboundPresetID == "rock")
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: speaker, currentPresetID: "classical", library: &library) == "rock")
    }

    @Test func manualPickOnABoundDeviceIsTemporary() {
        var library = EQPresetLibrary()
        library.setBinding(device: buds, presetID: "bass")
        EQDevicePresetSwitchPolicy.userSelected(presetID: "flat", on: speaker, library: &library)
        _ = EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: buds, currentPresetID: "flat", library: &library)

        EQDevicePresetSwitchPolicy.userSelected(presetID: EQPreset.customID, on: buds, library: &library)
        #expect(library.binding(for: buds.id)?.presetID == "bass")
        #expect(library.unboundPresetID == "flat")
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: speaker, currentPresetID: EQPreset.customID, library: &library) == "flat")
        // 再连回去照样是绑定的预设。
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: buds, currentPresetID: "flat", library: &library) == "bass")
    }

    @Test func unboundDevicesLeaveAManualChoiceAlone() {
        var library = EQPresetLibrary()
        library.setBinding(device: buds, presetID: "bass")
        EQDevicePresetSwitchPolicy.userSelected(presetID: "jazz", on: speaker, library: &library)
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: dac, currentPresetID: "jazz", library: &library) == nil)
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: nil, currentPresetID: "jazz", library: &library) == nil)
    }

    @Test func leavingWithoutAMemoryFallsBackToFlat() {
        var library = EQPresetLibrary(currentBelongsToBoundDevice: true)
        #expect(EQDevicePresetSwitchPolicy.presetIDAfterRouteChange(
            to: speaker, currentPresetID: "rock", library: &library) == "flat")
    }

    @Test func bindingTheCurrentDeviceAppliesAtOnceAndUnbindingKeepsTheCurve() {
        var library = EQPresetLibrary()
        EQDevicePresetSwitchPolicy.userSelected(presetID: "vocal", on: dac, library: &library)

        let applied = EQDevicePresetSwitchPolicy.bindingChanged(
            for: dac, to: "classical", currentPresetID: "vocal", library: &library)
        #expect(applied == "classical")
        #expect(library.unboundPresetID == "vocal")
        #expect(library.currentBelongsToBoundDevice)

        let rebound = EQDevicePresetSwitchPolicy.bindingChanged(
            for: dac, to: "rock", currentPresetID: "classical", library: &library)
        #expect(rebound == "rock")
        #expect(library.unboundPresetID == "vocal")

        let unbound = EQDevicePresetSwitchPolicy.bindingChanged(
            for: dac, to: nil, currentPresetID: "rock", library: &library)
        #expect(unbound == nil)
        #expect(!library.currentBelongsToBoundDevice)
        #expect(library.unboundPresetID == "rock")
        #expect(library.bindings.isEmpty)
    }

    @Test func reconnectingRefreshesTheRememberedName() {
        var library = EQPresetLibrary()
        library.setBinding(device: buds, presetID: "bass")
        var renamed = buds
        renamed.name = "Chen's Buds"
        let first = library.refreshName(of: renamed)
        let again = library.refreshName(of: renamed)
        let unbound = library.refreshName(of: dac)
        #expect(first)
        #expect(!again)
        #expect(!unbound)
        #expect(library.binding(for: buds.id)?.device.name == "Chen's Buds")
    }

    @MainActor
    @Test func airPodsGlyphAllowsPerDeviceGenerationOverrideWithoutAffectingGenericBluetooth() throws {
        let suite = "AirPodsGlyphs.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(EQOutputDevice.automaticAirPodsSymbol(loweredName: "airpods（第 3 代）") == "airpods.gen3")
        #expect(EQOutputDevice.automaticAirPodsSymbol(loweredName: "airpods (4th generation)") == "airpods.gen4")
        #expect(EQOutputDevice.automaticAirPodsSymbol(loweredName: "pax4的 airpods") == "airpods")

        let paxAirPods = EQOutputDevice(id: "bt-uid-airpods-4", name: "Pax的 AirPods", kind: .bluetooth)
        let secondAirPods = EQOutputDevice(id: "bt-uid-airpods-pro", name: "Pax的 AirPods", kind: .bluetooth)
        let genericSony = EQOutputDevice(id: "bt-uid-sony", name: "WH-1000XM5", kind: .bluetooth)

        let glyphs = BluetoothOutputGlyphs(defaults: defaults)
        glyphs.updateOutput(paxAirPods, portUID: paxAirPods.id)
        #expect(glyphs.airPodsSelection(for: paxAirPods) == .automatic)
        #expect(glyphs.selection(for: paxAirPods) == nil)
        #expect(paxAirPods.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == "airpods")

        glyphs.selectAirPods(.gen4, for: paxAirPods)
        #expect(glyphs.airPodsSelection(for: paxAirPods) == .gen4)
        #expect(paxAirPods.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == "airpods.gen4")

        // 另一副同名不同蓝牙 UID 的 AirPods 独立记忆代际。
        glyphs.updateOutput(secondAirPods, portUID: secondAirPods.id)
        #expect(glyphs.airPodsSelection(for: secondAirPods) == .automatic)
        glyphs.selectAirPods(.gen3, for: secondAirPods)
        #expect(secondAirPods.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: glyphs) == "airpods.gen3")

        // 普通第三方蓝牙耳机绝不暴露 AirPods 代际选择器。
        glyphs.updateOutput(genericSony, portUID: genericSony.id)
        #expect(glyphs.airPodsSelection(for: genericSony) == nil)
        #expect(glyphs.selection(for: genericSony) == .automatic)

        // 重启后按蓝牙硬件 UID 恢复各自代际图标。
        let reopened = BluetoothOutputGlyphs(defaults: defaults)
        reopened.updateOutput(paxAirPods, portUID: paxAirPods.id)
        #expect(reopened.airPodsSelection(for: paxAirPods) == .gen4)
        #expect(paxAirPods.playerSymbolName(bluetoothPreference: .automatic, deviceGlyphs: reopened) == "airpods.gen4")
    }
}
