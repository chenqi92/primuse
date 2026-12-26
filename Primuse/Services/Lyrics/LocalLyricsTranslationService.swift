import CoreML
import Foundation
import Observation
import PrimuseKit
#if canImport(BackgroundAssets)
import BackgroundAssets
import System
#endif
#if os(macOS)
import Security
#endif

/// Where the offline lyric translation model comes from. It is an
/// Apple-hosted, on-demand Background Assets pack (26.4 and later) holding a
/// `translation-model.json`, one compiled Core ML model and one SentencePiece
/// vocabulary per direction. Debug builds can point at a local copy.
enum LocalLyricsTranslationModel {
    enum Pack: String, CaseIterable, Hashable, Sendable, Identifiable {
        case persian, cjk

        var id: String { rawValue }
        var assetPackID: String { self == .persian ? "LyricsTranslationModel" : "LyricsTranslationCJKModel" }
        var manifestFile: String { self == .persian ? "translation-model.json" : "cjk/translation-model.json" }
        var approximateDownloadBytes: Int64 { self == .persian ? 33_000_000 : 329_000_000 }
        var pairsKey: String { self == .persian ? "lyrics_translation_local_pairs" : "lyrics_translation_local_cjk_pairs" }
        var directions: [LocalLyricTranslationPolicy.Direction] {
            self == .persian ? LocalLyricTranslationPolicy.persianDirections : LocalLyricTranslationPolicy.cjkDirections
        }

        static func containing(_ direction: LocalLyricTranslationPolicy.Direction) -> Pack {
            LocalLyricTranslationPolicy.persianDirections.contains(direction) ? .persian : .cjk
        }

        /// iPhone、iPad、Mac 有系统翻译:波斯语包是给系统翻译补上的扩展语言;中日韩包只在
        /// 波斯语与中日韩互译、系统又没装对应语言包时用来中转,英语与中日韩之间平时仍是系统
        /// 翻译。没下过的中日韩包不列在设置里,免得以为下载它能换掉系统翻译;真用得上时
        /// 歌词页会自己提示下载。
        func isListedBesideSystemTranslation(_ state: LocalLyricsTranslationService.ModelState) -> Bool {
            switch state {
            case .unsupportedSystem: false
            case .ready, .downloading, .failed: true
            case .notDownloaded: self == .persian
            }
        }

        var besideSystemHeaderKey: String {
            self == .persian ? "lyrics_translation_extension_section" : "lyrics_translation_local_section"
        }

        var besideSystemFooterKey: String {
            self == .persian ? "lyrics_translation_persian_extension_footer" : "lyrics_translation_cjk_bridge_footer"
        }
    }

    #if DEBUG
    /// `PRIMUSE_LYRICS_TRANSLATION_MODEL` points development and build-host
    /// runs at a directory laid out like the pack, skipping App Store hosting.
    static var debugOverrideDirectory: URL? {
        ProcessInfo.processInfo.environment["PRIMUSE_LYRICS_TRANSLATION_MODEL"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    #endif

    static var isSystemSupported: Bool {
        #if DEBUG
        if debugOverrideDirectory != nil { return true }
        #endif
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *) {
            return BackgroundAssetsPrerequisites.isSatisfied
        }
        return false
    }

    /// The pack's files on this device, after the manifest and every file it
    /// needs were found.
    struct Located: Sendable {
        let manifest: LocalLyricTranslationManifest
        fileprivate let files: [String: URL]
        fileprivate let pack: Pack

        init(manifest: LocalLyricTranslationManifest, files: [String: URL] = [:], pack: Pack) {
            self.manifest = manifest
            self.files = files
            self.pack = pack
        }

        /// The compiled model directory, asked of the pack API as a directory:
        /// only a requested directory is merged whole, and the parent of the
        /// anchor file need not hold the rest of the model. Not on the main
        /// thread.
        func modelURL(for direction: LocalLyricTranslationPolicy.Direction) -> URL? {
            guard let entry = manifest.entry(for: direction) else { return nil }
            return LocalLyricsTranslationModel.fileURL(entry.model, pack: pack)
        }

        func vocabularyURL(for direction: LocalLyricTranslationPolicy.Direction) -> URL? {
            guard let entry = manifest.entry(for: direction) else { return nil }
            return files[entry.vocabulary]
        }

        func targetVocabularyURL(for direction: LocalLyricTranslationPolicy.Direction) -> URL? {
            guard let path = manifest.entry(for: direction)?.targetVocabulary else { return nil }
            return files[path]
        }
    }

    /// The model if it is on this device and complete. Returns nil when the
    /// pack is missing, was purged by the system, or has an unknown layout.
    static func locate(_ pack: Pack) -> Located? {
        guard let manifestURL = fileURL(pack.manifestFile, pack: pack),
              let data = try? Data(contentsOf: manifestURL),
              let manifest = LocalLyricTranslationManifest.decode(data, requiredDirections: pack.directions) else {
            return nil
        }
        var files: [String: URL] = [:]
        for path in manifest.requiredFiles {
            guard let url = fileURL(path, pack: pack),
                  FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            files[path] = url
        }
        return Located(manifest: manifest, files: files, pack: pack)
    }

    private static func fileURL(_ path: String, pack: Pack) -> URL? {
        #if DEBUG
        if let directory = debugOverrideDirectory {
            return directory.appendingPathComponent(path)
        }
        #endif
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *),
           let manager = BackgroundAssetsPrerequisites.manager,
           manager.assetPackIsAvailableLocally(withID: pack.assetPackID) {
            return try? manager.url(for: FilePath(path))
        }
        #endif
        return nil
    }

    /// Downloads the pack if needed; `progress` receives 0...1.
    static func download(_ modelPack: Pack, progress: @escaping @Sendable (Double) -> Void) async throws -> Located {
        if let located = locate(modelPack) { return located }
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            return try await AppleHostedAssetPackRecovery.downloadOrRecover(
                locate: { locate(modelPack) },
                isAvailableLocally: { manager.assetPackIsAvailableLocally(withID: modelPack.assetPackID) },
                removeLocalPack: {
                    plog("⚠️ LocalTranslation: removing incomplete local pack \(modelPack.assetPackID) before re-downloading")
                    try await manager.remove(assetPackWithID: modelPack.assetPackID)
                },
                ensureLocalAvailability: { requireLatest in
                    try await AppleHostedAssetPackResolver.ensureLocalAvailability(
                        ofAssetPackWithID: modelPack.assetPackID,
                        manager: manager,
                        requireLatestVersion: requireLatest,
                        progress: progress
                    )
                },
                unavailableError: { LocalLyricsTranslationError.modelUnavailable }
            )
        }
        #endif
        throw LocalLyricsTranslationError.modelUnavailable
    }

    static func remove(_ pack: Pack) async {
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            try? await manager.remove(assetPackWithID: pack.assetPackID)
        }
        #endif
    }
}

/// 托管资源包(卡拉OK人声模型、离线翻译模型、逐字对齐模型)下载失败时给用户看的一句话。
enum AssetPackDownloadFailureText {
    static func reason(for error: any Error) -> String {
        // App Store 托管的资源包只有 TestFlight 与 App Store 版本能下，Xcode 装的包必然失败；直接说明，免得对着「重试」一遍遍点。
        if Bundle.main.distributionChannel == .development { return String(localized: "karaoke_ai_download_dev_build") }
        let detail = (error as? AssetPackDownloadStalledError).map {
            $0.didBegin ? String(localized: "asset_pack_download_stalled") : String(localized: "asset_pack_download_not_started")
        } ?? error.localizedDescription
        return String(format: String(localized: "karaoke_ai_download_failed_format"), detail)
    }
}

/// `AssetPackManager.shared` 在前提不满足时直接 fatalError 而不是抛错: 进程没有
/// team ID (未签名、「Sign to Run Locally」的 Mac 构建)、Info.plist 缺
/// `BAAppGroupID` 或声明的组访问不了、主 bundle 没有 ID。Mac 上打开歌词设置就因此闪退。碰它之前
/// 先自查, 不满足就当作这台设备用不了 Apple 托管的模型包。
///
/// 还有一条查不了: 系统守护进程对 app 的校验 ("The app couldn’t be validated")。
/// macOS 27.0 上同样的开发签名构建在编译机通过、在另一台 Mac 上失败, 条件由
/// 守护进程决定, app 这边预判不了。开发签名的构建本来也拿不到 Apple 托管的包 (开发期只能走 ba-serve 或
/// `PRIMUSE_LYRICS_TRANSLATION_MODEL`), 所以 Mac 上开发签名一律不碰;
/// Debug 下设 `PRIMUSE_ASSET_PACKS=1` 可放开来联调。
enum BackgroundAssetsPrerequisites {
    static let isSatisfied: Bool = evaluate()

    #if canImport(BackgroundAssets)
    @available(iOS 26.4, macOS 26.4, tvOS 26.4, *)
    static let manager: AssetPackManager? = {
        guard isSatisfied else { return nil }
        #if os(macOS)
        guard let marker = initializationMarker else { return nil }
        return initializeOnce(marker: marker) { AssetPackManager.shared }
        #else
        return AssetPackManager.shared
        #endif
    }()
    #endif

    #if os(macOS)
    private static let initializationMarker: URL? = {
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return directory.appendingPathComponent("Primuse/asset-manager-\(build)-\(os.majorVersion).\(os.minorVersion).\(os.patchVersion).pending")
    }()

    // 框架可能在首次获取单例时终止进程。标记只覆盖这一条调用，升级后可重新尝试。
    static func initializeOnce<T>(marker: URL, initialize: () -> T) -> T? {
        do {
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: marker, options: .withoutOverwriting)
        } catch {
            plog("BackgroundAssets: skipping asset manager initialization (\((error as NSError).code))")
            return nil
        }
        let result = initialize()
        try? FileManager.default.removeItem(at: marker)
        return result
    }
    #endif

    private static func evaluate() -> Bool {
        #if os(macOS)
        // 先看签名: 没有 team ID 时连 App Group 都不去碰, 免得非沙盒构建弹授权框。
        guard let signing = signingInformation(),
              let teamID = signing[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty else {
            plog("⚠️ BackgroundAssets: process has no team ID, asset packs disabled")
            return false
        }
        let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        if entitlements?["com.apple.security.get-task-allow"] as? Bool == true {
            #if DEBUG
            let optedIn = ProcessInfo.processInfo.environment["PRIMUSE_ASSET_PACKS"] == "1"
            #else
            let optedIn = false
            #endif
            guard optedIn else {
                plog("⚠️ BackgroundAssets: development-signed build, asset packs disabled")
                return false
            }
        }
        #endif
        #if targetEnvironment(simulator)
        // 模拟器里的构建没有开发团队(未签名或本地签名), AssetPackManager 一取就终止进程,
        // Apple 托管的包在这里本来也拿不到; Debug 下设 `PRIMUSE_ASSET_PACKS=1` 可放开来联调。
        #if DEBUG
        let simulatorOptedIn = ProcessInfo.processInfo.environment["PRIMUSE_ASSET_PACKS"] == "1"
        #else
        let simulatorOptedIn = false
        #endif
        guard simulatorOptedIn else {
            plog("⚠️ BackgroundAssets: simulator build, asset packs disabled")
            return false
        }
        #endif
        let bundle = Bundle.main
        guard bundle.bundleIdentifier?.isEmpty == false,
              let groupID = bundle.object(forInfoDictionaryKey: "BAAppGroupID") as? String,
              !groupID.isEmpty,
              UserDefaults(suiteName: groupID) != nil else {
            plog("⚠️ BackgroundAssets: bundle ID or BAAppGroupID unavailable, asset packs disabled")
            return false
        }
        #if os(macOS)
        guard let groups = entitlements?["com.apple.security.application-groups"] as? [String],
              groups.contains(groupID),
              FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil else {
            plog("BackgroundAssets: signed app group is unavailable")
            return false
        }
        guard let marker = initializationMarker, !FileManager.default.fileExists(atPath: marker.path) else {
            plog("BackgroundAssets: previous asset manager initialization did not finish")
            return false
        }
        #elseif !targetEnvironment(simulator)
        // 签名里没有这个 App Group 时 UserDefaults(suiteName:) 照样返回对象, 容器目录才是 nil;
        // 组访问不了, AssetPackManager 一取就终止进程。
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil else {
            plog("⚠️ BackgroundAssets: declared app group is inaccessible, asset packs disabled")
            return false
        }
        #endif
        return true
    }

    #if os(macOS)
    private static func signingInformation() -> [String: Any]? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation),
            &information
        ) == errSecSuccess else { return nil }
        return information as? [String: Any]
    }
    #endif
}

enum LocalLyricsTranslationError: Error {
    case modelUnavailable
}

extension Notification.Name {
    /// The offline translation model was downloaded, removed or purged.
    static let localLyricsTranslationModelChanged = Notification.Name("primuse.lyrics.localTranslationModelChanged")
}

/// Apple Translation used only with language packs already on the device, to
/// bridge other languages to and from English around the offline model.
protocol LyricsInstalledSystemTranslating: Sendable {
    func isInstalled(from source: String, to target: String) async -> Bool
    /// One result per input, nil where the system produced nothing.
    func translate(_ texts: [String], from source: String, to target: String) async throws -> [String?]
}

/// Result of translating language groups with the offline model.
struct LocalLyricsTranslationOutcome: Sendable {
    var translatedCount = 0
    /// Groups the model and its English bridge cannot translate.
    var unsupportedGroups: [LyricTranslationGroup] = []
    /// Groups that need the model, which is not on this device.
    var groupsNeedingModel: [LyricTranslationGroup] = []
    var failed = false
}

/// Owns the offline lyric translation model: download state for the UI, and
/// translation of lyric groups the system translator does not support.
@MainActor
@Observable
final class LocalLyricsTranslationService {
    private(set) var requestedPack: Pack = .persian
    private var states: [Pack: ModelState] = [:]
    private var failureReasons: [Pack: String] = [:]
    private(set) var modelRevision: UInt = 0 {
        didSet { NotificationCenter.default.post(name: .localLyricsTranslationModelChanged, object: nil) }
    }
    @ObservationIgnored private var locatedPacks: [Pack: LocalLyricsTranslationModel.Located] = [:]
    @ObservationIgnored private var downloadTasks: [Pack: Task<Void, Never>] = [:]
    @ObservationIgnored private let runner = LocalLyricsTranslationRunner()
    @ObservationIgnored private var hasCheckedAvailability = false
    @ObservationIgnored private var availabilityRefresh: Task<Void, Never>?
    @ObservationIgnored private var availabilityRevisions: [Pack: UInt] = [:]
    @ObservationIgnored private var removingPacks: Set<Pack> = []
    @ObservationIgnored private let locatePack: @Sendable (Pack) -> LocalLyricsTranslationModel.Located?
    @ObservationIgnored private let translateLine: (
        @Sendable (String, LocalLyricTranslationPolicy.Direction, LocalLyricsTranslationModel.Located) async throws -> String?
    )?

    init(
        isSupported: Bool = LocalLyricsTranslationModel.isSystemSupported,
        locatePack: @escaping @Sendable (Pack) -> LocalLyricsTranslationModel.Located? = LocalLyricsTranslationModel.locate,
        translateLine: (
            @Sendable (String, LocalLyricTranslationPolicy.Direction, LocalLyricsTranslationModel.Located) async throws -> String?
        )? = nil
    ) {
        self.locatePack = locatePack
        self.translateLine = translateLine
        for pack in Pack.allCases {
            states[pack] = isSupported ? .notDownloaded : .unsupportedSystem
        }
    }
}

extension LocalLyricsTranslationService {
    static let shared = LocalLyricsTranslationService()

    enum ModelState: Equatable, Sendable {
        case unsupportedSystem
        case notDownloaded
        case downloading(Double)
        case ready
        case failed
    }

    typealias Pack = LocalLyricsTranslationModel.Pack
    var modelState: ModelState { modelState(for: requestedPack) }
    var modelFailureReason: String? { modelFailureReason(for: requestedPack) }

    func modelState(for pack: Pack) -> ModelState { states[pack] ?? .unsupportedSystem }
    func modelFailureReason(for pack: Pack) -> String? { failureReasons[pack] }
    var isModelReady: Bool { modelState == .ready }

    func refreshAvailability() async {
        if let task = availabilityRefresh {
            await task.value
            return
        }
        let packs = Pack.allCases.filter {
            !removingPacks.contains($0) && [.ready, .notDownloaded].contains(modelState(for: $0))
        }
        guard !packs.isEmpty else { return }
        let revisions = availabilityRevisions
        let locate = locatePack
        let task = Task {
            defer {
                hasCheckedAvailability = true
                availabilityRefresh = nil
            }
            let found = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: packs.compactMap { pack in
                    locate(pack).map { (pack, $0) }
                })
            }.value
            var changed = false
            var needsUnload = false
            for pack in packs {
                // 下载或移除已改变了这个包时，丢弃查询开始前的状态。
                guard availabilityRevisions[pack] == revisions[pack], !removingPacks.contains(pack) else { continue }
                let state = modelState(for: pack)
                guard state == .ready || state == .notDownloaded else { continue }
                if let current = found[pack], state == .notDownloaded {
                    locatedPacks[pack] = current
                    states[pack] = .ready
                    changed = true
                } else if found[pack] == nil, state == .ready {
                    locatedPacks[pack] = nil
                    states[pack] = .notDownloaded
                    changed = true
                    needsUnload = true
                }
            }
            if changed { modelRevision &+= 1 }
            if needsUnload { await runner.unload() }
        }
        availabilityRefresh = task
        await task.value
    }

    func downloadModel(_ selectedPack: Pack? = nil) {
        let pack = selectedPack ?? requestedPack
        let state = modelState(for: pack)
        guard state == .notDownloaded || state == .failed,
              downloadTasks[pack] == nil, !removingPacks.contains(pack) else { return }
        availabilityRevisions[pack, default: 0] &+= 1
        states[pack] = .downloading(0)
        failureReasons[pack] = nil
        downloadTasks[pack] = Task { @MainActor in
            do {
                let located = try await LocalLyricsTranslationModel.download(pack) { fraction in
                    Task { @MainActor in
                        guard case .downloading = self.modelState(for: pack) else { return }
                        self.states[pack] = .downloading(fraction)
                    }
                }
                self.locatedPacks[pack] = located
                self.states[pack] = .ready
                self.modelRevision &+= 1
                plog("🌐 LocalTranslation: model ready version=\(located.manifest.version)")
            } catch {
                let nsError = error as NSError
                let channel = Bundle.main.distributionChannel
                plog("⚠️ LocalTranslation: model download failed channel=\(channel.rawValue) domain=\(nsError.domain) code=\(nsError.code): \(String(describing: error))")
                self.failureReasons[pack] = AssetPackDownloadFailureText.reason(for: error)
                self.states[pack] = .failed
            }
            self.downloadTasks[pack] = nil
        }
    }

    func removeModel(_ pack: Pack = .persian) async {
        guard downloadTasks[pack] == nil, !removingPacks.contains(pack) else { return }
        removingPacks.insert(pack)
        availabilityRevisions[pack, default: 0] &+= 1
        defer { removingPacks.remove(pack) }
        locatedPacks[pack] = nil
        await runner.unload()
        await LocalLyricsTranslationModel.remove(pack)
        states[pack] = LocalLyricsTranslationModel.isSystemSupported ? .notDownloaded : .unsupportedSystem
        modelRevision &+= 1
    }

    // MARK: Translation

    /// Translates groups the system translator does not handle. Cached
    /// results are applied first; every new line is reported through
    /// `onTranslation` as soon as it is ready and cached under this model
    /// build. `isCurrent` is checked between lines so a song change or a new
    /// target language stops the work without applying stale results.
    func translate(
        groups: [LyricTranslationGroup],
        targetLanguageCode: String,
        systemTranslator: (any LyricsInstalledSystemTranslating)?,
        isCurrent: @escaping @MainActor () -> Bool,
        onTranslation: @MainActor (String, String) -> Void
    ) async -> LocalLyricsTranslationOutcome {
        var outcome = LocalLyricsTranslationOutcome()
        let cache = LyricsTranslationCache.shared
        for listedGroup in groups {
            guard isCurrent(), !Task.isCancelled else { return outcome }
            let split = LocalLyricTranslationPolicy.splittingRowsByScript(listedGroup)
            if let mismatched = split.mismatched {
                outcome.unsupportedGroups.append(mismatched)
                plog("LocalTranslation: \(mismatched.candidates.count) lines labelled \(mismatched.sourceLanguageCode ?? "auto") do not use its script, skipped")
            }
            guard let group = split.readable else { continue }
            var route = LocalLyricTranslationPolicy.route(
                sourceLanguageCode: group.sourceLanguageCode,
                targetLanguageCode: targetLanguageCode,
                allowsSystemPivot: systemTranslator != nil
            )
            if let systemTranslator {
                route = await Self.confirmingInstalledBridge(route, systemTranslator: systemTranslator)
                guard isCurrent(), !Task.isCancelled else { return outcome }
            }
            if case .unsupported = route {
                route = LocalLyricTranslationPolicy.route(
                    sourceLanguageCode: group.sourceLanguageCode,
                    targetLanguageCode: targetLanguageCode,
                    allowsSystemPivot: false
                )
            }
            switch route {
            case .unsupported:
                outcome.unsupportedGroups.append(group)
                plog("🌐 LocalTranslation: unsupported pair \(group.sourceLanguageCode ?? "auto") -> \(targetLanguageCode)")
                continue
            default:
                break
            }
            if !hasCheckedAvailability {
                await refreshAvailability()
                guard isCurrent(), !Task.isCancelled else { return outcome }
            }
            let directions = route.localDirections
            let packs = directions.map(Pack.containing)
            if let missing = packs.first(where: { locatedPacks[$0] == nil }) {
                requestedPack = missing
                outcome.groupsNeedingModel.append(group)
                continue
            }
            let versions = directions.compactMap { direction in
                locatedPacks[Pack.containing(direction)].map { $0.manifest.version }
            }.joined(separator: "+")
            let provider = LyricsTranslationCache.ProviderNamespace.local(modelVersion: versions)
            var pending: [LyricTranslationCandidate] = []
            for candidate in group.candidates {
                if let cached = cache.translation(
                    for: candidate.text,
                    sourceLang: group.sourceLanguageCode,
                    targetLang: targetLanguageCode,
                    provider: provider
                ) {
                    onTranslation(candidate.id, cached)
                    outcome.translatedCount += 1
                } else {
                    pending.append(candidate)
                }
            }
            guard !pending.isEmpty else { continue }

            do {
                var inputs: [String?] = pending.map(\.text)
                if case .systemThenLocal(let systemSource, _) = route, let systemTranslator {
                    let bridged = try await systemTranslator.translate(
                        pending.map(\.text),
                        from: systemSource,
                        to: LocalLyricTranslationPolicy.englishIdentity
                    )
                    inputs = pending.indices.map { index -> String? in
                        guard index < bridged.count, let pivot = bridged[index],
                              !pivot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            return nil
                        }
                        return pivot
                    }
                    guard isCurrent(), !Task.isCancelled else { return outcome }
                }
                var results: [String?] = []
                results.reserveCapacity(inputs.count)
                for input in inputs {
                    guard let initial = input else {
                        results.append(nil)
                        continue
                    }
                    var result: String? = initial
                    for direction in directions {
                        guard isCurrent(), !Task.isCancelled else { return outcome }
                        guard let value = result else { break }
                        guard let located = locatedPacks[Pack.containing(direction)] else {
                            throw LocalLyricsTranslationError.modelUnavailable
                        }
                        if let translateLine {
                            result = try await translateLine(value, direction, located)
                        } else {
                            result = try await runner.translate(value, direction: direction, located: located)
                        }
                        if result == nil { break }
                    }
                    results.append(result)
                }
                if case .localThenSystem(_, let systemTarget) = route, let systemTranslator {
                    let english = results.map { $0 ?? "" }
                    let bridged = try await systemTranslator.translate(
                        english,
                        from: LocalLyricTranslationPolicy.englishIdentity,
                        to: systemTarget
                    )
                    results = zip(results, bridged).map { original, final in original == nil ? nil : final }
                }
                guard isCurrent(), !Task.isCancelled else { return outcome }
                var pairs: [(source: String, sourceLang: String?, translated: String)] = []
                for (candidate, result) in zip(pending, results) {
                    guard let result,
                          let accepted = LocalLyricTranslationPolicy.acceptedTranslation(
                              source: candidate.text,
                              translated: result
                          ) else { continue }
                    onTranslation(candidate.id, accepted)
                    pairs.append((candidate.text, group.sourceLanguageCode, accepted))
                    outcome.translatedCount += 1
                }
                cache.bulkSet(pairs, targetLang: targetLanguageCode, provider: provider)
            } catch is CancellationError {
                return outcome
            } catch {
                if Task.isCancelled { return outcome }
                outcome.failed = true
                plog("⚠️ LocalTranslation: \(group.sourceLanguageCode ?? "auto") -> \(targetLanguageCode) failed: \(String(describing: error))")
                await refreshAvailability()
            }
        }
        return outcome
    }

    /// A bridge through English only counts when that system language pack
    /// is already installed: nothing is downloaded or sent anywhere without
    /// the person asking.
    private static func confirmingInstalledBridge(
        _ route: LocalLyricTranslationPolicy.Route,
        systemTranslator: any LyricsInstalledSystemTranslating
    ) async -> LocalLyricTranslationPolicy.Route {
        switch route {
        case .systemThenLocal(let source, _):
            return await systemTranslator.isInstalled(from: source, to: LocalLyricTranslationPolicy.englishIdentity)
                ? route : .unsupported
        case .localThenSystem(_, let target):
            return await systemTranslator.isInstalled(from: LocalLyricTranslationPolicy.englishIdentity, to: target)
                ? route : .unsupported
        case .local, .localPivot, .unsupported:
            return route
        }
    }
}

/// Loads model directions on first use off the main actor and lets them go
/// after a quiet period, so the model does not stay in memory during long
/// listening sessions.
private actor LocalLyricsTranslationRunner {
    private struct ModelKey: Hashable {
        let version: String
        let direction: LocalLyricTranslationPolicy.Direction
    }
    private var directions: [ModelKey: LocalLyricsTranslationDirection] = [:]
    private var recency: [ModelKey] = []
    private var unloadTask: Task<Void, Never>?
    private static let idleUnloadDelay: Duration = .seconds(90)

    func translate(
        _ text: String,
        direction: LocalLyricTranslationPolicy.Direction,
        located: LocalLyricsTranslationModel.Located
    ) throws -> String? {
        unloadTask?.cancel()
        defer { scheduleUnload() }
        let key = ModelKey(version: located.manifest.version, direction: direction)
        recency.removeAll { $0 == key }
        recency.append(key)
        let model: LocalLyricsTranslationDirection
        if let loaded = directions[key] {
            model = loaded
        } else {
            guard #available(iOS 18.0, macOS 15.0, tvOS 18.0, *),
                  let modelURL = located.modelURL(for: direction),
                  let vocabularyURL = located.vocabularyURL(for: direction) else {
                throw LocalLyricsTranslationError.modelUnavailable
            }
            let started = Date()
            if recency.count > 2 {
                directions[recency.removeFirst()] = nil
            }
            model = try LocalLyricsTranslationDirection(
                compiledModelURL: modelURL,
                vocabularyURL: vocabularyURL,
                targetVocabularyURL: located.targetVocabularyURL(for: direction)
            )
            directions[key] = model
            plog("🌐 LocalTranslation: loaded \(direction.source)->\(direction.target) in \(Int(Date().timeIntervalSince(started) * 1_000))ms")
        }
        return try model.translate(text)
    }

    func unload() {
        unloadTask?.cancel()
        unloadTask = nil
        directions = [:]
        recency = []
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        unloadTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleUnloadDelay)
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }
}
