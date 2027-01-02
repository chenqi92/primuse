import CryptoKit
import Foundation
import Observation

/// 一台输出设备在均衡器眼里的身份。换输出时靠 `id` 找它绑定的预设,
/// `name` 只用来在设置里认出它(每次连上都会刷新成系统给的最新名字)。
public struct EQOutputDevice: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case builtInSpeaker
        case headphones
        case bluetooth
        case usb
        case airPlay
        case carAudio
        case hdmi
        case other
    }

    public var id: String
    public var name: String
    public var kind: Kind

    public init(id: String, name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }

    /// iPhone 的扬声器与听筒是同一台设备的两个出口,合成一个身份。
    public static let builtInID = "builtin"

    /// 切换过程中本机端口可能仍排在第一位。只有唯一外接输出是 AirPlay 时，才可以确定目标设备。
    public static func currentRouteOutput(_ outputs: [Self]) -> Self? {
        currentRouteOutputIndex(outputs).map { outputs[$0] }
    }

    /// 选中的设备在这次路由快照里排第几。端口标识要从同一个端口上取，快照里有几个端口都一样。
    public static func currentRouteOutputIndex(_ outputs: [Self]) -> Int? {
        guard let first = outputs.first else { return nil }
        guard first.kind == .builtInSpeaker else { return 0 }
        let external = outputs.indices.filter { outputs[$0].kind != .builtInSpeaker }
        guard external.count == 1, let index = external.first, outputs[index].kind == .airPlay else { return 0 }
        return index
    }

    public static func airPlayRouteName(_ portName: String, dataSource: String?) -> String {
        let name = portName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isGenericAirPlayName(name),
              let source = dataSource?.trimmingCharacters(in: .whitespacesAndNewlines),
              !isGenericAirPlayName(source) else { return name }
        return source
    }

    fileprivate static func isGenericAirPlayName(_ name: String) -> Bool {
        name.isEmpty || name.wholeMatch(of: /(?i:AirPlay(?:\s+Output)?|隔空播放)/) != nil
    }

    /// 普通蓝牙设备在播放页的默认图标形态（仅影响非 Apple / 非 Beats 的普通蓝牙设备，
    /// 不改写 AirPods / Beats / HomePod 等受限品牌符号的匹配边界）。
    /// 原始值存在设置里并经 iCloud 同步，只能往后加；老版本读到不认识的值按自动处理。
    public enum BluetoothGlyphPreference: String, CaseIterable, Codable, Sendable {
        case automatic
        case earbuds
        case headphones
        /// 蓝牙音箱：名字里没写「音箱」「speaker」的也画成音箱。
        case speaker

        public static func resolved(rawValue: String?) -> Self {
            rawValue.flatMap(Self.init(rawValue:)) ?? .automatic
        }

        /// 设置页预览里没有真设备时画哪个图标（自动按头戴式画）。
        public var previewSymbolName: String {
            switch self {
            case .earbuds: "earbuds"
            case .speaker: "hifispeaker"
            case .automatic, .headphones: "headphones"
            }
        }
    }

    /// 未识别为 Apple 第一方硬件的隔空播放设备可手动指定的通用图标（不提供受限品牌符号）。
    /// 全局默认存在 `storageKey`；单台设备另选过的只存在本机，优先于全局默认。
    public enum AirPlayGlyphPreference: String, CaseIterable, Codable, Sendable {
        case automatic
        case speaker
        case tv

        public static let storageKey = "playerAirPlayOutputGlyph"

        public static func resolved(rawValue: String?) -> Self {
            rawValue.flatMap(Self.init(rawValue:)) ?? .automatic
        }

        public var previewSymbolName: String {
            switch self {
            case .automatic: "airplayaudio"
            case .speaker: "hifispeaker"
            case .tv: "tv"
            }
        }
    }

    /// 已连接的 AirPods 设备在本机按蓝牙 UID 记忆的具体代际图标（系统蓝牙名通常只叫「某某的 AirPods」而不带第几代）。
    /// 仅在当前输出确认为 AirPods 设备时提供，不向第三方普通蓝牙设备开放受限品牌符号。
    public enum AirPodsGlyphPreference: String, CaseIterable, Codable, Sendable {
        case automatic
        case gen1Or2
        case gen3
        case gen4
        case pro
        case max

        public static func resolved(rawValue: String?) -> Self {
            rawValue.flatMap(Self.init(rawValue:)) ?? .automatic
        }

        public var previewSymbolName: String {
            switch self {
            case .automatic, .gen1Or2: "airpods"
            case .gen3: "airpods.gen3"
            case .gen4: "airpods.gen4"
            case .pro: "airpodspro"
            case .max: "airpodsmax"
            }
        }
    }

    public var isAirPodsDevice: Bool {
        (kind == .bluetooth || kind == .headphones) && name.lowercased().contains("airpods")
    }

    /// 局域网 `_airplay._tcp` 或 `_raop._tcp` 广播解析出的单条隔空播放端点摘要。
    public struct AirPlayBonjourEndpoint: Hashable, Sendable {
        public let serviceName: String
        public let identifiers: Set<String>
        public let symbol: String
        public let isAirPlay2Service: Bool

        public init(
            serviceName: String,
            identifiers: Set<String>,
            symbol: String,
            isAirPlay2Service: Bool
        ) {
            self.serviceName = serviceName
            self.identifiers = identifiers
            self.symbol = symbol
            self.isAirPlay2Service = isAirPlay2Service
        }
    }

    private static let speakerWords = [
        "speaker", "soundbar", "soundlink", "音箱", "音响", "音響", "喇叭", "回音壁"
    ]

    private static func isAirPlaySpeakerName(_ name: String) -> Bool {
        if speakerWords.contains(where: name.contains) { return true }
        guard name.contains("move") else { return false }
        // 同一台 Sound Move 的路由名、端口标识和 Bonjour 实例名可能使用不同的空格与连字符。
        let move = #/\s*(?:airplay[:|/ ]+)?(?:(?:xiaomi|小米)[\s_\p{Pd}]*)?sound[\s_\p{Pd}]*move(?:[\s_\p{Pd}]+[0-9a-f]{4,12})?(?:\s+\([0-9]+\))?\s*/#
        return name.wholeMatch(of: move) != nil
    }

    /// 只有设备名或 Bonjour 型号确认是 Apple 硬件时才会得到这几个图标，手动选择不改写它们。
    fileprivate static let firstPartyAirPlaySymbols: Set<String> = [
        "homepod", "homepod.2", "homepodmini", "homepodmini.2", "appletv", "laptopcomputer", "desktopcomputer"
    ]

    fileprivate static let allowedAirPlayBonjourSymbols: Set<String> = [
        "homepod", "homepod.2", "homepodmini", "homepodmini.2", "appletv",
        "hifispeaker", "tv", "laptopcomputer", "desktopcomputer"
    ]

    /// 自动识别也供音频路由判断使用，不受任何显示偏好影响。
    public var playerSymbolName: String? {
        resolvedSymbol(bluetoothPreference: .automatic)
    }

    /// 隔空播放键、状态行和声音面板共用的显示图标。
    /// 隔空播放依次看：确认是 Apple 硬件的专属图标、这台设备单独选过的、全局默认、自动识别。
    /// - Parameter airPlayPreference: 隔空播放的全局默认；不传时读存着的那一项。
    @MainActor
    public func playerSymbolName(
        bluetoothPreference: BluetoothGlyphPreference,
        airPlayPreference: AirPlayGlyphPreference? = nil,
        deviceGlyphs: BluetoothOutputGlyphs = .shared
    ) -> String? {
        if kind == .airPlay {
            let bonjour = deviceGlyphs.airPlayBonjourSymbol(for: self)
            if let bonjour, Self.firstPartyAirPlaySymbols.contains(bonjour) {
                return bonjour
            }
            let fallback = resolvedSymbol(bluetoothPreference: .automatic)
            if let fallback, Self.firstPartyAirPlaySymbols.contains(fallback) {
                return fallback
            }
            let own = deviceGlyphs.airPlaySelection(for: self) ?? .automatic
            let choice = own == .automatic ? airPlayPreference ?? deviceGlyphs.airPlayDefault : own
            if choice != .automatic { return choice.previewSymbolName }
            // 旧缓存可能仅凭视频能力把明确的音箱型号判成了电视。
            if fallback == "hifispeaker", bonjour == "tv" { return fallback }
            if let bonjour {
                return bonjour
            }
            return fallback
        }
        if let airPodsChoice = deviceGlyphs.airPodsSelection(for: self), airPodsChoice != .automatic {
            return airPodsChoice.previewSymbolName
        }
        let choice = deviceGlyphs.selection(for: self) ?? .automatic
        return resolvedSymbol(bluetoothPreference: choice == .automatic ? bluetoothPreference : choice)
    }

    /// 系统不告诉 App 设备型号,只能按名字认几种常见的(AirPods、Beats、HomePod、Apple TV、音箱、入耳耳机),
    /// 认不出按种类给。手机自己的扬声器是 nil;隔空播放认不出型号时是 `airplayaudio`
    /// (按房间起名的隔空播放设备另由局域网 Bonjour TXT 或本机设备记忆补全)。
    private func resolvedSymbol(bluetoothPreference: BluetoothGlyphPreference) -> String? {
        let lowered = name.lowercased()
        switch kind {
        case .builtInSpeaker:
            return nil
        case .airPlay:
            if lowered.contains("homepod mini") { return "homepodmini" }
            if lowered.contains("homepod") { return "homepod" }
            if lowered.contains("apple tv") || lowered.contains("appletv") { return "appletv" }
            if lowered.contains("macbook") { return "laptopcomputer" }
            if lowered.contains(#/(?:^|[^a-z])(?:imac|mac[ -]?(?:mini|studio|pro))(?:[^a-z]|$)/#) { return "desktopcomputer" }
            if Self.isAirPlaySpeakerName(lowered) { return "hifispeaker" }
            if Self.isGenericAirPlayName(lowered), Self.isAirPlaySpeakerName(id.lowercased()) { return "hifispeaker" }
            return "airplayaudio"
        case .headphones, .bluetooth:
            if let airPodsSymbol = Self.automaticAirPodsSymbol(loweredName: lowered) {
                return airPodsSymbol
            }
            if lowered.contains("beats") { return "beats.headphones" }
            if kind == .bluetooth, Self.speakerWords.contains(where: lowered.contains) { return "hifispeaker" }
            if kind == .bluetooth {
                switch bluetoothPreference {
                case .earbuds:
                    return "earbuds"
                case .headphones:
                    return "headphones"
                case .speaker:
                    return "hifispeaker"
                case .automatic:
                    if Self.matchesGenericEarbudsName(lowered) {
                        return "earbuds"
                    }
                }
            }
            return "headphones"
        case .usb:
            return "cable.connector"
        case .carAudio:
            return "car"
        case .hdmi:
            return "tv"
        case .other:
            return "hifispeaker"
        }
    }

    fileprivate var hasFirstPartyAirPlayName: Bool {
        guard kind == .airPlay, let symbol = playerSymbolName else { return false }
        return Self.firstPartyAirPlaySymbols.contains(symbol)
    }

    /// 根据 `_airplay._tcp` / `_raop._tcp` 的 TXT 记录判断真实设备图标。
    /// 仅在硬件标识确认为 Apple 第一方设备时返回对应品牌符号；第三方设备按音视频能力区分通用音箱与电视。
    public static func airPlayBonjourSymbol(
        model: String?,
        features: String?,
        groupID: String? = nil,
        serviceName: String = ""
    ) -> String? {
        let lowerModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let trimmedFeatures = features?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerModel.isEmpty || !trimmedFeatures.isEmpty else {
            return isAirPlaySpeakerName(lowerName) ? "hifispeaker" : nil
        }

        let isStereoPair = groupID?.trimmingCharacters(in: .whitespacesAndNewlines).contains("+") == true
        if lowerModel.hasPrefix("audioaccessory5,") {
            return isStereoPair ? "homepodmini.2" : "homepodmini"
        }
        if lowerModel.hasPrefix("audioaccessory") {
            return isStereoPair ? "homepod.2" : "homepod"
        }
        if lowerModel.hasPrefix("appletv") {
            return "appletv"
        }
        if isMacAirPlayModel(lowerModel) {
            if lowerModel.hasPrefix("macbook") || lowerName.contains("macbook") {
                return "laptopcomputer"
            }
            return "desktopcomputer"
        }
        if lowerModel.hasPrefix("airport") || isAirPlaySpeakerName(lowerModel) {
            return "hifispeaker"
        }
        if let hasVideoOrScreen = airPlayFeaturesSupportsVideoOrScreen(trimmedFeatures) {
            if hasVideoOrScreen {
                return isAirPlaySpeakerName(lowerName) ? "hifispeaker" : "tv"
            }
            return "hifispeaker"
        }
        guard !lowerModel.isEmpty else { return nil }
        let tvWords = ["tv", "电视", "電視", "投屏"]
        if !isAirPlaySpeakerName(lowerName), tvWords.contains(where: lowerName.contains) {
            return "tv"
        }
        return "hifispeaker"
    }

    /// 从单条 `_airplay._tcp` 或 `_raop._tcp` 服务构造端点摘要。
    public static func airPlayEndpoint(
        serviceType: String,
        serviceName: String,
        txt: [String: String]
    ) -> AirPlayBonjourEndpoint? {
        func txtValue(_ key: String) -> String? {
            if let direct = txt[key] { return direct }
            return txt.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
        }

        let cleanType = serviceType.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let isAirPlay2 = cleanType == "_airplay._tcp"
        let displayName: String
        var rawIDs: [String] = []

        if cleanType == "_raop._tcp", let atIndex = serviceName.firstIndex(of: "@") {
            let prefix = String(serviceName[..<atIndex])
            displayName = String(serviceName[serviceName.index(after: atIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            rawIDs.append(prefix)
        } else {
            displayName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !displayName.isEmpty else { return nil }

        for key in ["deviceid", "psi", "pi", "gid"] {
            if let value = txtValue(key) {
                for part in value.split(separator: "+") {
                    rawIDs.append(String(part))
                }
            }
        }
        let model = isAirPlay2 ? (txtValue("model") ?? txtValue("am")) : (txtValue("am") ?? txtValue("model"))
        let features = isAirPlay2 ? (txtValue("features") ?? txtValue("ft")) : (txtValue("ft") ?? txtValue("features"))
        let groupID = txtValue("gid")
        guard let symbol = airPlayBonjourSymbol(
            model: model,
            features: features,
            groupID: groupID,
            serviceName: displayName
        ) else { return nil }

        let normalizedIDs = Set(rawIDs.compactMap { normalizedHardwareToken($0) })
        return AirPlayBonjourEndpoint(
            serviceName: displayName,
            identifiers: normalizedIDs,
            symbol: symbol,
            isAirPlay2Service: isAirPlay2
        )
    }

    /// 优先按音频端口 UID 中的硬件标识精确匹配，回退到服务显示名称匹配。
    public func matchingAirPlayBonjourSymbol(
        in endpoints: [AirPlayBonjourEndpoint],
        portUID: String?
    ) -> String? {
        guard kind == .airPlay, !endpoints.isEmpty else { return nil }
        let uidCandidate = portUID ?? id
        if let normalizedUID = Self.normalizedHardwareToken(uidCandidate) {
            let idMatches = endpoints.filter { endpoint in
                endpoint.identifiers.contains { normalizedUID.contains($0) }
            }
            if let resolved = Self.preferredSymbol(from: idMatches) {
                return resolved
            }
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let exactMatches = endpoints.filter { $0.serviceName == trimmedName }
        if let resolved = Self.preferredSymbol(from: exactMatches) {
            return resolved
        }
        let caseInsensitiveMatches = endpoints.filter {
            $0.serviceName.caseInsensitiveCompare(trimmedName) == .orderedSame
        }
        return Self.preferredSymbol(from: caseInsensitiveMatches)
    }

    private static func preferredSymbol(from matches: [AirPlayBonjourEndpoint]) -> String? {
        guard !matches.isEmpty else { return nil }
        let airPlay2 = matches.filter(\.isAirPlay2Service)
        let pool = airPlay2.isEmpty ? matches : airPlay2
        let symbols = Set(pool.map(\.symbol))
        return symbols.count == 1 ? symbols.first : nil
    }

    private static func normalizedHardwareToken(_ raw: String) -> String? {
        let token = String(raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
        // MAC 地址去分隔符后至少 12 位十六进制，UUID 去连字符后 32 位，过短字符串不参与子串匹配防误中。
        guard token.count >= 12 else { return nil }
        return token
    }

    private static func isMacAirPlayModel(_ lowerModel: String) -> Bool {
        let prefixes = ["macbook", "imac", "macmini", "macstudio", "macpro"]
        if prefixes.contains(where: lowerModel.hasPrefix) { return true }
        guard lowerModel.hasPrefix("mac") else { return false }
        let suffix = lowerModel.dropFirst(3)
        return suffix.first?.isNumber == true
    }

    /// 解析 `_airplay._tcp` 的 `features` 64 位掩码（`0x<low32>,0x<high32>`）。
    /// Bit 0 (`0x01`) 为 Video V1，Bit 7 (`0x80`) 为 Screen，Bit 49 (`high & 0x20000`) 为 Video V2。
    private static func airPlayFeaturesSupportsVideoOrScreen(_ raw: String) -> Bool? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ",").map { part -> UInt64? in
            var text = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if text.hasPrefix("0x") { text.removeFirst(2) }
            return UInt64(text, radix: 16)
        }
        guard let first = parts.first, let low = first else { return nil }
        let high: UInt64 = parts.count > 1 ? (parts[1] ?? 0) : 0
        if parts.count > 1, parts[1] == nil { return nil }
        return (low & 0x81) != 0 || (high & 0x20000) != 0
    }

    /// 从蓝牙或有线耳机名称识别具体 AirPods 代际；未写明代际（如「Pax的 AirPods」）时默认返回 `airpods`，可由本机按设备手动指定代际。
    public static func automaticAirPodsSymbol(loweredName lowered: String) -> String? {
        guard lowered.contains("airpods") else { return nil }
        if lowered.contains("airpods max") { return "airpodsmax" }
        if lowered.contains("airpods pro") { return "airpodspro" }
        if lowered.range(of: #"airpods\s*(?:[\(\（\[][^0-9\)\）\]]{0,6})?4(?![0-9])"#, options: .regularExpression) != nil {
            return "airpods.gen4"
        }
        if lowered.range(of: #"airpods\s*(?:[\(\（\[][^0-9\)\）\]]{0,6})?3(?![0-9])"#, options: .regularExpression) != nil {
            return "airpods.gen3"
        }
        return "airpods"
    }

    /// 常见第三方真无线 / 入耳式耳机关键词；命中时只返回无限制通用符号 `earbuds`，不冒用 AirPods 符号。
    private static func matchesGenericEarbudsName(_ lowered: String) -> Bool {
        let keywords = [
            "earbud", "buds", "tws", "airplus", "airdots", "freebuds", "flipbuds",
            "encofree", "enco ", "linkbuds", "earfun", "wf-", "pods",
            "入耳", "耳塞", "豆"
        ]
        return keywords.contains(where: lowered.contains)
    }
}

/// 只跟踪当前输出。UID 由系统路由提供，缺失时不能沿用均衡器按名称生成的备用 ID。
@MainActor @Observable
public final class BluetoothOutputGlyphs {
    private let defaults: UserDefaults
    private var current: Output?
    private var currentAirPods: OutputAirPods?
    private var currentAirPlay: AirPlayOutput?
    /// 记着的设备和它们的图标改过几次:没连着时设置里那几行靠它刷新。
    private var rememberedRevision = 0

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }
}

extension BluetoothOutputGlyphs {
    public static let shared = BluetoothOutputGlyphs()

    private struct Output {
        let device: EQOutputDevice
        let key: String
        var selection: EQOutputDevice.BluetoothGlyphPreference
    }

    private struct OutputAirPods {
        let device: EQOutputDevice
        let key: String
        var selection: EQOutputDevice.AirPodsGlyphPreference
    }

    private struct AirPlayOutput {
        let device: EQOutputDevice
        let uid: String?
        var selection: EQOutputDevice.AirPlayGlyphPreference
        var bonjourSymbol: String?
        /// 连上时顶替掉的那台「上次连过的设备」；之后才确认这台是 Apple 硬件时换回去。
        let replaced: EQOutputDevice?
    }

    private static func hashedKey(prefix: String, uid: String) -> String {
        let digest = SHA256.hash(data: Data(uid.utf8))
        return prefix + Data(digest).base64EncodedString()
    }

    private static func reliableUID(_ portUID: String?, matching device: EQOutputDevice) -> String? {
        guard let uid = portUID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !uid.isEmpty, uid == device.id, uid != device.name else { return nil }
        return uid
    }

    public func updateOutput(_ device: EQOutputDevice?, portUID: String?) {
        guard let device else {
            if current != nil { current = nil }
            if currentAirPods != nil { currentAirPods = nil }
            if currentAirPlay != nil { currentAirPlay = nil }
            return
        }
        if device.kind == .airPlay {
            if current != nil { current = nil }
            if currentAirPods != nil { currentAirPods = nil }
            let uid = Self.reliableUID(portUID, matching: device)
            if let existing = currentAirPlay, existing.device == device, existing.uid == uid { return }
            // 切换途中系统常先报一个没有名字的「AirPlay」，它既不顶掉、也不算作认得出的那台。
            let known = rememberedDevice(Self.lastAirPlayDeviceKey)
                .flatMap { EQOutputDevice.isGenericAirPlayName($0.name) ? nil : $0 }
            currentAirPlay = AirPlayOutput(
                device: device,
                uid: uid,
                selection: savedAirPlaySelection(uid: uid, name: device.name),
                bonjourSymbol: cachedBonjourSymbol(uid: uid),
                replaced: known
            )
            if airPlaySelection(for: device) != nil, known == nil || !EQOutputDevice.isGenericAirPlayName(device.name) {
                remember(Self.rememberable(device, uid: uid), as: Self.lastAirPlayDeviceKey)
            }
            return
        }
        if currentAirPlay != nil { currentAirPlay = nil }
        if device.kind == .bluetooth, device.isAirPodsDevice,
           let uid = Self.reliableUID(portUID, matching: device) {
            if current != nil { current = nil }
            guard currentAirPods?.device != device else { return }
            let key = Self.airPodsKey(uid)
            currentAirPods = OutputAirPods(
                device: device,
                key: key,
                selection: .resolved(rawValue: defaults.string(forKey: key))
            )
            remember(device, as: Self.lastAirPodsDeviceKey)
            return
        }
        if currentAirPods != nil { currentAirPods = nil }
        guard device.kind == .bluetooth,
              let uid = Self.reliableUID(portUID, matching: device),
              device.playerSymbolName == EQOutputDevice.BluetoothGlyphPreference.headphones.previewSymbolName else {
            if current != nil { current = nil }
            return
        }
        guard current?.device != device else { return }
        // 独立本机键，不写入可同步的全局图标和可导出的均衡器预设。
        let key = Self.hashedKey(prefix: "localBluetoothGlyph_", uid: uid)
        current = Output(device: device, key: key, selection: .resolved(rawValue: defaults.string(forKey: key)))
    }

    /// nil 表示不可设置，automatic 表示跟随全局偏好。
    public func selection(for device: EQOutputDevice) -> EQOutputDevice.BluetoothGlyphPreference? {
        guard current?.device == device else { return nil }
        return current?.selection
    }

    public func select(_ choice: EQOutputDevice.BluetoothGlyphPreference, for device: EQOutputDevice) {
        guard let output = current, output.device == device, output.selection != choice else { return }
        if choice == .automatic {
            defaults.removeObject(forKey: output.key)
        } else {
            defaults.set(choice.rawValue, forKey: output.key)
        }
        current?.selection = choice
    }

    /// 已连接 AirPods 设备的本机代际图标覆盖；nil 表示当前设备不是具备可靠端口 UID 的 AirPods。
    public func airPodsSelection(for device: EQOutputDevice) -> EQOutputDevice.AirPodsGlyphPreference? {
        guard currentAirPods?.device == device else { return nil }
        return currentAirPods?.selection
    }

    public func selectAirPods(_ choice: EQOutputDevice.AirPodsGlyphPreference, for device: EQOutputDevice) {
        // 设置里那一行写着设备名：选的时候这副耳机已经断开，也照样记给它。
        guard device.isAirPodsDevice, let uid = Self.reliableUID(device.id, matching: device) else { return }
        if choice == .automatic {
            defaults.removeObject(forKey: Self.airPodsKey(uid))
        } else {
            defaults.set(choice.rawValue, forKey: Self.airPodsKey(uid))
        }
        rememberedRevision &+= 1
        if currentAirPods?.device == device { currentAirPods?.selection = choice }
    }

    /// 局域网 Bonjour TXT 或本机缓存识别到的隔空播放设备图标。
    public func airPlayBonjourSymbol(for device: EQOutputDevice) -> String? {
        guard let output = currentAirPlay, output.device == device else { return nil }
        return output.bonjourSymbol
    }

    /// 记录局域网 Bonjour 识别到的隔空播放设备硬件图标；有可靠端口 UID 时缓存在本机以便下次即刻呈现。
    public func recordAirPlayBonjourSymbol(_ symbol: String, for device: EQOutputDevice, portUID: String?) {
        guard device.kind == .airPlay,
              EQOutputDevice.allowedAirPlayBonjourSymbols.contains(symbol) else { return }
        // 浏览回调可能晚于路由切换；只有音频会话才能改变当前输出。
        guard let output = currentAirPlay, output.device == device,
              Self.reliableUID(portUID, matching: device) == output.uid else { return }
        if let uid = output.uid {
            defaults.set(symbol, forKey: Self.airPlayBonjourKey(uid))
        }
        if output.bonjourSymbol != symbol {
            currentAirPlay?.bonjourSymbol = symbol
        }
        let remembered = Self.rememberable(device, uid: output.uid)
        if EQOutputDevice.firstPartyAirPlaySymbols.contains(symbol),
           rememberedDevice(Self.lastAirPlayDeviceKey) == remembered {
            remember(output.replaced == remembered ? nil : output.replaced, as: Self.lastAirPlayDeviceKey)
        }
    }

    /// 未确认为 Apple 第一方硬件的隔空播放设备可单独指定通用图标；nil 表示不可单独指定，automatic 表示跟随全局默认。
    public func airPlaySelection(for device: EQOutputDevice) -> EQOutputDevice.AirPlayGlyphPreference? {
        guard let output = currentAirPlay, output.device == device,
              isConfigurableAirPlay(device, uid: output.uid, bonjourSymbol: output.bonjourSymbol) else { return nil }
        return output.selection
    }

    public func selectAirPlay(_ choice: EQOutputDevice.AirPlayGlyphPreference, for device: EQOutputDevice) {
        // 设置里那一行写着设备名：选的时候设备已经断开或换了一台，也照样记给它，不悄悄丢掉。
        let connected = currentAirPlay?.device == device ? currentAirPlay : nil
        let uid = connected.map(\.uid) ?? Self.reliableUID(device.id, matching: device)
        guard isConfigurableAirPlay(device, uid: uid, bonjourSymbol: connected?.bonjourSymbol ?? cachedBonjourSymbol(uid: uid)) else { return }
        // 「跟随默认」也照实记下，不然又会用回同名设备上次选的。
        if let uid { defaults.set(choice.rawValue, forKey: Self.airPlayKey(uid)) }
        if let nameKey = Self.airPlayNameKey(device.name) { defaults.set(choice.rawValue, forKey: nameKey) }
        rememberedRevision &+= 1
        if connected != nil { currentAirPlay?.selection = choice }
    }

    /// 所有认不出是 Apple 硬件的隔空播放设备共用的默认图标，没连过任何设备时也能设。
    public var airPlayDefault: EQOutputDevice.AirPlayGlyphPreference {
        .resolved(rawValue: defaults.string(forKey: EQOutputDevice.AirPlayGlyphPreference.storageKey))
    }

    private func isConfigurableAirPlay(_ device: EQOutputDevice, uid: String?, bonjourSymbol: String?) -> Bool {
        device.kind == .airPlay && !device.hasFirstPartyAirPlayName
            && bonjourSymbol.map(EQOutputDevice.firstPartyAirPlaySymbols.contains) != true
            && (uid != nil || Self.airPlayNameKey(device.name) != nil)
    }

    /// 有些音箱每次连接的端口标识都不一样，有的干脆只报「AirPlay」：按标识没存过时，用同名设备上次选的。
    private func savedAirPlaySelection(uid: String?, name: String) -> EQOutputDevice.AirPlayGlyphPreference {
        .resolved(rawValue: uid.flatMap { defaults.string(forKey: Self.airPlayKey($0)) }
            ?? Self.airPlayNameKey(name).flatMap { defaults.string(forKey: $0) })
    }

    private func cachedBonjourSymbol(uid: String?) -> String? {
        uid.flatMap { defaults.string(forKey: Self.airPlayBonjourKey($0)) }
            .flatMap { EQOutputDevice.allowedAirPlayBonjourSymbols.contains($0) ? $0 : nil }
    }

    private static func airPodsKey(_ uid: String) -> String { hashedKey(prefix: "localAirPodsGlyph_", uid: uid) }
    private static func airPlayKey(_ uid: String) -> String { hashedKey(prefix: "localAirPlayGlyph_", uid: uid) }
    private static func airPlayBonjourKey(_ uid: String) -> String { hashedKey(prefix: "localAirPlayBonjourGlyph_", uid: uid) }

    private static func airPlayNameKey(_ name: String) -> String? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : hashedKey(prefix: "localAirPlayGlyphName_", uid: normalized)
    }
}

// MARK: - 没连着时也记得上次那台设备

extension BluetoothOutputGlyphs {
    private static let lastAirPlayDeviceKey = "localAirPlayGlyphLastDevice"
    private static let lastAirPodsDeviceKey = "localAirPodsGlyphLastDevice"

    private func rememberedDevice(_ key: String) -> EQOutputDevice? {
        _ = rememberedRevision
        return defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(EQOutputDevice.self, from: $0) }
    }

    /// 连上就记，不必先改过图标。只记是哪台设备，不碰已经选过的图标。
    private func remember(_ device: EQOutputDevice?, as key: String) {
        guard rememberedDevice(key) != device else { return }
        defaults.set(device.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
        rememberedRevision &+= 1
    }

    /// 端口标识不可靠时记成设备名，重开后仍按名字对上同一份选择（见 `reliableUID`）。
    private static func rememberable(_ device: EQOutputDevice, uid: String?) -> EQOutputDevice {
        EQOutputDevice(id: uid ?? device.name, name: device.name, kind: device.kind)
    }

    /// 设置里能单独选图标的那台隔空播放设备：连着的那台，没连着时是上次连过的。
    public var adjustableAirPlay: (device: EQOutputDevice, selection: EQOutputDevice.AirPlayGlyphPreference)? {
        if let device = currentAirPlay?.device, let selection = airPlaySelection(for: device) { return (device, selection) }
        return lastAirPlaySelection()
    }

    /// 设置里能选代际的那副 AirPods：连着的那副，没连着时是上次连过的。
    public var adjustableAirPods: (device: EQOutputDevice, selection: EQOutputDevice.AirPodsGlyphPreference)? {
        currentAirPods.map { ($0.device, $0.selection) } ?? lastAirPodsSelection()
    }

    /// 上次连过、现在没连着的隔空播放设备。App 刚打开、还没开始播放时系统报的输出不是它，设置里靠这个仍能改。
    /// 现在连着的那台自己有一行时为 nil。
    public func lastAirPlaySelection() -> (device: EQOutputDevice, selection: EQOutputDevice.AirPlayGlyphPreference)? {
        if let output = currentAirPlay, airPlaySelection(for: output.device) != nil { return nil }
        guard let device = rememberedDevice(Self.lastAirPlayDeviceKey) else { return nil }
        let uid = Self.reliableUID(device.id, matching: device)
        guard isConfigurableAirPlay(device, uid: uid, bonjourSymbol: cachedBonjourSymbol(uid: uid)) else { return nil }
        return (device, savedAirPlaySelection(uid: uid, name: device.name))
    }

    public func selectLastAirPlay(_ choice: EQOutputDevice.AirPlayGlyphPreference) {
        guard let last = lastAirPlaySelection(), last.selection != choice else { return }
        selectAirPlay(choice, for: last.device)
    }

    /// 上次连过、现在没连着的 AirPods；正连着一副时为 nil。
    public func lastAirPodsSelection() -> (device: EQOutputDevice, selection: EQOutputDevice.AirPodsGlyphPreference)? {
        guard currentAirPods == nil, let device = rememberedDevice(Self.lastAirPodsDeviceKey), device.isAirPodsDevice,
              let uid = Self.reliableUID(device.id, matching: device) else { return nil }
        return (device, .resolved(rawValue: defaults.string(forKey: Self.airPodsKey(uid))))
    }

    public func selectLastAirPods(_ choice: EQOutputDevice.AirPodsGlyphPreference) {
        guard let last = lastAirPodsSelection(), last.selection != choice else { return }
        selectAirPods(choice, for: last.device)
    }
}

/// 某台输出设备连上时自动换上的预设。
public struct EQDevicePresetBinding: Codable, Hashable, Sendable, Identifiable {
    public var device: EQOutputDevice
    public var presetID: String

    public var id: String { device.id }

    public init(device: EQOutputDevice, presetID: String) {
        self.device = device
        self.presetID = presetID
    }
}

/// 用户自己存的命名预设、按设备的绑定,以及自动切换要记住的状态,整份存成一个 JSON。
public struct EQPresetLibrary: Codable, Equatable, Sendable {
    public var userPresets: [EQPreset]
    public var customParametric: ParametricEQ?
    /// Older versions saved the default enabled switch even when the user never configured EQ.
    public var hasMigratedEnabledPreference: Bool?
    public var automaticSwitchDisabledDeviceIDs: Set<String>?
    public private(set) var headphonePresetIDs: [String]?
    public var bindings: [EQDevicePresetBinding]
    /// 当前曲线是在一台绑定了预设的设备上换上(或选中)的:离开这台设备时要换回 `unboundPresetID`。
    public var currentBelongsToBoundDevice: Bool
    /// 没绑定预设的设备上用的预设:用户在这类设备上最后一次自己选的,
    /// 或者自动切走之前正在用的那个。
    public var unboundPresetID: String?

    public init(
        userPresets: [EQPreset] = [],
        bindings: [EQDevicePresetBinding] = [],
        currentBelongsToBoundDevice: Bool = false,
        unboundPresetID: String? = nil
    ) {
        self.userPresets = userPresets
        self.customParametric = nil
        self.automaticSwitchDisabledDeviceIDs = nil
        self.bindings = bindings
        self.currentBelongsToBoundDevice = currentBelongsToBoundDevice
        self.unboundPresetID = unboundPresetID
    }

    public static let storageKey = "eq.presetLibrary.v1"
    public static let userPresetIDPrefix = "user."
    public static let maximumNameLength = 40
    public static let maximumUserPresets = 50

    public static func decode(_ data: Data?) -> EQPresetLibrary {
        guard let data,
              var library = try? JSONDecoder().decode(EQPresetLibrary.self, from: data) else {
            return EQPresetLibrary()
        }
        library.userPresets = library.userPresets.filter {
            $0.id.hasPrefix(userPresetIDPrefix) && $0.isValid
        }
        if library.customParametric?.isValid == false { library.customParametric = nil }
        let ids = Set(library.userPresets.map(\.id))
        library.bindings = library.bindings.filter { isBindable($0.presetID, userPresetIDs: ids) }
        var seen = Set<String>()
        library.headphonePresetIDs = library.headphonePresetIDs?.filter {
            (ids.contains($0) || $0.hasPrefix("autoeq.")) && seen.insert($0).inserted
        }
        return library
    }

    public func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    public func binding(for deviceID: String?) -> EQDevicePresetBinding? {
        guard let deviceID else { return nil }
        return bindings.first { $0.device.id == deviceID }
    }

    public func userPreset(id: String) -> EQPreset? {
        userPresets.first { $0.id == id }
    }

    /// 能绑到设备上的预设:内置的和用户存的。「自定义」会随拖动变,不能绑。
    public static func isBindable(_ presetID: String, userPresetIDs: Set<String>) -> Bool {
        userPresetIDs.contains(presetID) || EQPreset.builtInPreset(withID: presetID) != nil
    }

    // MARK: - Names

    /// 去掉首尾空白、把连续空白压成一个,超长截断;空名返回 nil。
    public static func normalizedName(_ raw: String) -> String? {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maximumNameLength))
    }

    /// 新预设的默认名:`format` 里带一个 %d(如「我的预设 %d」),取第一个没被占用的编号。
    public func suggestedName(format: String) -> String {
        let taken = Set(userPresets.map { $0.name.lowercased() })
        var index = userPresets.count + 1
        while taken.contains(String(format: format, index).lowercased()) {
            index += 1
        }
        return String(format: format, index)
    }

    // MARK: - Editing

    public mutating func addHeadphonePreset(id: String) {
        guard headphonePresetIDs?.contains(id) != true,
              id.hasPrefix("autoeq.") || userPreset(id: id) != nil else { return }
        headphonePresetIDs = (headphonePresetIDs ?? []) + [id]
    }

    public mutating func removeHeadphonePreset(id: String) {
        headphonePresetIDs?.removeAll { $0 == id }
    }

    public mutating func addPreset(named rawName: String, parametric: ParametricEQ, id: String = UUID().uuidString) -> EQPreset? {
        guard parametric.isValid, let name = Self.normalizedName(rawName),
              userPresets.count < Self.maximumUserPresets else { return nil }
        let preset = EQPreset(id: Self.userPresetIDPrefix + id, name: name, bands: [], parametric: parametric)
        userPresets.append(preset)
        return preset
    }

    public mutating func updatePreset(id: String, curve: EQPreset) -> Bool {
        guard curve.isValid, let index = userPresets.firstIndex(where: { $0.id == id }) else { return false }
        userPresets[index].bands = curve.bands
        userPresets[index].parametric = curve.parametric
        return true
    }

    /// 用 `bands` 存一个新的命名预设,返回它;名字为空或数量到上限时返回 nil。
    public mutating func addPreset(named rawName: String, bands: [Float], id: String = UUID().uuidString) -> EQPreset? {
        guard let name = Self.normalizedName(rawName),
              bands.count == PrimuseConstants.eqBandCount,
              userPresets.count < Self.maximumUserPresets else { return nil }
        let preset = EQPreset(id: Self.userPresetIDPrefix + id, name: name, bands: bands, isBuiltIn: false)
        userPresets.append(preset)
        return preset
    }

    @discardableResult
    public mutating func renamePreset(id: String, to rawName: String) -> Bool {
        guard let name = Self.normalizedName(rawName),
              let index = userPresets.firstIndex(where: { $0.id == id }) else { return false }
        userPresets[index].name = name
        return true
    }

    @discardableResult
    public mutating func updatePreset(id: String, bands: [Float]) -> Bool {
        guard bands.count == PrimuseConstants.eqBandCount,
              let index = userPresets.firstIndex(where: { $0.id == id }) else { return false }
        userPresets[index].bands = bands
        userPresets[index].parametric = nil
        return true
    }

    /// 删掉预设,连同绑到它上的设备和对它的记忆。
    public mutating func removePreset(id: String) {
        removeHeadphonePreset(id: id)
        userPresets.removeAll { $0.id == id }
        bindings.removeAll { $0.presetID == id }
        if unboundPresetID == id { unboundPresetID = nil }
    }

    /// 绑定(或改绑)一台设备;`presetID` 为 nil 时取消绑定。
    public mutating func setBinding(device: EQOutputDevice, presetID: String?) {
        bindings.removeAll { $0.device.id == device.id }
        guard let presetID else {
            var disabled = automaticSwitchDisabledDeviceIDs ?? []
            disabled.insert(device.id)
            automaticSwitchDisabledDeviceIDs = disabled
            return
        }
        guard Self.isBindable(presetID, userPresetIDs: Set(userPresets.map(\.id))) else { return }
        automaticSwitchDisabledDeviceIDs?.remove(device.id)
        if automaticSwitchDisabledDeviceIDs?.isEmpty == true { automaticSwitchDisabledDeviceIDs = nil }
        bindings.append(EQDevicePresetBinding(device: device, presetID: presetID))
    }

    /// 已绑定的设备再次连上时,名字跟着系统改(比如用户改了蓝牙耳机的名字)。
    @discardableResult
    public mutating func refreshName(of device: EQOutputDevice) -> Bool {
        guard let index = bindings.firstIndex(where: { $0.device.id == device.id }),
              bindings[index].device != device else { return false }
        bindings[index].device = device
        return true
    }
}

/// 换输出设备时均衡器换不换、换成哪个。
///
/// - 换到绑定了预设的设备:换上那个预设;如果之前用的是「没绑定设备」上的曲线,先记下它。
/// - 换到没绑定的设备:当前曲线是跟着上一台绑定设备来的,就换回记下的那条;
///   是用户在没绑定的设备上自己选的,就不动。
/// - 用户自己选预设或拖动频段:在没绑定的设备上,这就是以后没绑定设备要用的曲线;
///   在绑定的设备上只是临时改一下,离开这台设备照样换回去,绑定本身不变。
public enum EQDevicePresetSwitchPolicy {
    /// 输出换到 `device` 后要换上的预设 id;nil 表示不动。会更新 `library` 里的切换记忆。
    public static func presetIDAfterRouteChange(
        to device: EQOutputDevice?,
        currentPresetID: String,
        library: inout EQPresetLibrary
    ) -> String? {
        guard let device else { return nil }
        if let binding = library.binding(for: device.id) {
            if !library.currentBelongsToBoundDevice {
                library.unboundPresetID = currentPresetID
            }
            library.currentBelongsToBoundDevice = true
            return binding.presetID == currentPresetID ? nil : binding.presetID
        }
        guard library.currentBelongsToBoundDevice else { return nil }
        library.currentBelongsToBoundDevice = false
        let restored = library.unboundPresetID ?? EQPreset.flat.id
        return restored == currentPresetID ? nil : restored
    }

    /// 用户自己选了预设(拖动频段算选了「自定义」)。
    public static func userSelected(
        presetID: String,
        on device: EQOutputDevice?,
        library: inout EQPresetLibrary
    ) {
        if library.binding(for: device?.id) != nil {
            library.currentBelongsToBoundDevice = true
        } else {
            library.currentBelongsToBoundDevice = false
            library.unboundPresetID = presetID
        }
    }

    /// 在设置里给当前设备绑定或改绑预设:立刻换上那个预设,返回它的 id。
    /// 取消绑定时曲线不动,它从此算作没绑定设备上的曲线。
    public static func bindingChanged(
        for device: EQOutputDevice,
        to presetID: String?,
        currentPresetID: String,
        library: inout EQPresetLibrary
    ) -> String? {
        let wasBound = library.currentBelongsToBoundDevice
        library.setBinding(device: device, presetID: presetID)
        guard let binding = library.binding(for: device.id) else {
            library.currentBelongsToBoundDevice = false
            library.unboundPresetID = currentPresetID
            return nil
        }
        if !wasBound {
            library.unboundPresetID = currentPresetID
        }
        library.currentBelongsToBoundDevice = true
        return binding.presetID == currentPresetID ? nil : binding.presetID
    }
}
