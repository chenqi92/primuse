import Foundation
import PrimuseKit

// 扫码直传(iPhone / Mac → Apple TV)里的设置。Apple TV 登录的常常是另一个 Apple ID,
// iCloud 键值同步、CloudKit 与 iCloud 钥匙串都到不了它;这里把电视用得上的那部分设置
// 连同它们用到的秘密,随音乐源那一段一起带过去。放行哪些由 `LANSettingsTransferPolicy` 决定。

#if !os(tvOS)
/// 发送端:从本机收集设置。读不到的项跳过、只记日志,不拦住音乐源的发送。
enum LANSettingsExporter {
    static func makeBundle() async -> LANSettingsBundle {
        #if DEBUG
        assertPolicyKeysMatchApp()
        #endif
        let defaults = UserDefaults.standard
        var bundle = LANSettingsBundle()
        var secrets: [String: String] = [:]

        for key in LANSettingsTransferPolicy.allowedValueKeys.sorted() {
            switch key {
            case LANSettingsTransferPolicy.scraperSettingsKey:
                // 本机 blob 落盘时已抹掉 Cookie;旧 blob 里没搬走的也在这里抹掉,Cookie 走钥匙串那一份。
                guard let data = defaults.data(forKey: key),
                      let settings = try? JSONDecoder().decode(ScraperSettings.self, from: data) else { continue }
                for row in settings.sources where row.type.supportsCookie {
                    if let cookie = ScraperSourceCookieStore.cookie(for: row) {
                        secrets[row.cookieKeychainAccount] = cookie
                    }
                }
                var stripped = settings
                for index in stripped.sources.indices { stripped.sources[index].cookie = nil }
                if let encoded = try? JSONEncoder().encode(stripped) {
                    bundle.values[key] = LANSettingsBundle.encodeValue(encoded)
                }
            case LANSettingsTransferPolicy.lyricsAPIServersKey:
                guard defaults.object(forKey: key) != nil else { continue }
                let settings = LyricsAPIServerSettings.load(defaults: defaults)
                for server in settings.hydratingCredentials().servers {
                    guard let authorization = server.authorization, !authorization.isEmpty else { continue }
                    secrets[LyricsAPIServerCredentialStore.account(for: server.id)] = authorization
                }
                if let encoded = try? JSONEncoder().encode(settings.strippingCredentials()) {
                    bundle.values[key] = LANSettingsBundle.encodeValue(encoded)
                }
            case LANSettingsTransferPolicy.commentAPIServersKey:
                guard defaults.object(forKey: key) != nil else { continue }
                let settings = CommentAPIServerSettings.load(defaults: defaults)
                for server in settings.hydratingCredentials().servers {
                    if let authorization = server.authorization, !authorization.isEmpty {
                        secrets[CommentAPIServerCredentialStore.account(for: server.id)] = authorization
                    }
                    if let headers = SourceCustomHeaders.encode(server.customHeaders) {
                        secrets[CommentAPIServerCredentialStore.headersAccount(for: server.id)] = headers
                    }
                }
                if let encoded = try? JSONEncoder().encode(settings.strippingCredentials()) {
                    bundle.values[key] = LANSettingsBundle.encodeValue(encoded)
                }
            default:
                guard let value = defaults.object(forKey: key) else { continue }
                bundle.values[key] = LANSettingsBundle.encodeValue(value)
            }
        }

        for (account, apiKey) in await aiAPIKeys(defaults: defaults) {
            secrets[account] = apiKey
        }
        // 百度翻译(#320):电视上翻译方式选百度翻译时用这一份。
        if let baidu = KeychainService.getPassword(for: BaiduTranslateCredentialStore.account) {
            secrets[BaiduTranslateCredentialStore.account] = baidu
        }
        if case .ready(let credentials) = ListenBrainzCredentialsStore.resolve() {
            secrets[ListenBrainzCredentialsStore.account] = LANSettingsTransferPolicy.encodedListenBrainzCredentials(credentials)
        }
        for account in LANSettingsTransferPolicy.scrobbleSecretAccounts where account != ListenBrainzCredentialsStore.account {
            if let secret = KeychainService.getPassword(for: account), !secret.isEmpty {
                secrets[account] = secret
            }
        }

        if bundle.values[LANSettingsTransferPolicy.playerBackdropKey] != nil {
            bundle.backdropImages = await backdropImages(defaults: defaults)
        }

        // 已删除的配置也带上(它自己带着删除标记):电视上从前直传过去的那份跟着删掉,
        // 否则电视载入刮削设置时会给它补回一行。
        let configStore = ScraperConfigStore.shared
        let encoder = JSONEncoder()
        for config in configStore.allConfigsIncludingDeleted {
            guard let json = try? encoder.encode(config) else { continue }
            bundle.scraperConfigs.append(LANScraperConfigEntry(
                id: config.id,
                json: json,
                secrets: config.isDeleted == true ? nil : configStore.sideFileSecrets(for: config.id)
            ))
        }

        bundle.secrets = secrets
        return LANSettingsTransferPolicy.sanitized(bundle)
    }

    /// 播放页背景的「我的图片」:缩成电视画面尺寸重新编码,放得下几张带几张。
    private static func backdropImages(defaults: UserDefaults) async -> [LANBackdropImageEntry] {
        let ids = PlayerBackdropSettings.sanitizedCustomImageIDs(
            defaults.stringArray(forKey: PlayerBackdropSettings.customImagesStorageKey) ?? []
        )
        guard !ids.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            var entries: [LANBackdropImageEntry] = []
            var totalBytes = 0
            for id in ids where entries.count < LANSettingsTransferPolicy.maximumBackdropImages {
                guard let url = PlayerBackdropImageStore.fileURL(id: id),
                      let image = PlayerBackdropImaging.decodedImage(
                        url: url, maxPixel: PlayerBackdropPixelPolicy.televisionPixel
                      ),
                      let jpeg = PlayerBackdropImaging.jpegData(image, quality: 0.8),
                      jpeg.count <= LANSettingsTransferPolicy.maximumValueBytes,
                      totalBytes + jpeg.count <= LANSettingsTransferPolicy.maximumTotalBackdropImageBytes
                else { continue }
                totalBytes += jpeg.count
                entries.append(LANBackdropImageEntry(id: PlayerBackdropImaging.contentID(for: jpeg), data: jpeg))
            }
            return entries
        }.value
    }

    /// 只解出服务商配置,用来算钥匙串账户;不建设置 store —— 新建的 store 会抢走 KVS 登记。
    private struct AISettingsProbe: Decodable {
        var providerSet: AIRemoteProviderSet?
        var configuration: AIRemoteProviderConfiguration?
    }

    private struct TranscriptionSettingsProbe: Decodable {
        var configuration: AIRemoteProviderConfiguration?
        var legacyCredentialConfiguration: AIRemoteProviderConfiguration?
    }

    /// 智能功能与歌词转写各服务商的密钥,按接收端读取用的账户名(`scopedAccount`)存放。
    private static func aiAPIKeys(defaults: UserDefaults) async -> [String: String] {
        var configurations: [AIRemoteProviderConfiguration] = []
        if let data = defaults.data(forKey: LANSettingsTransferPolicy.aiSettingsKey),
           let probe = try? JSONDecoder().decode(AISettingsProbe.self, from: data) {
            configurations += probe.providerSet?.providers ?? []
            if let configuration = probe.configuration { configurations.append(configuration) }
        }
        if let data = defaults.data(forKey: LANSettingsTransferPolicy.lyricsTranscriptionKey),
           let probe = try? JSONDecoder().decode(TranscriptionSettingsProbe.self, from: data) {
            configurations += [probe.configuration, probe.legacyCredentialConfiguration].compactMap { $0 }
        }
        let credentialStore = AICredentialStore()
        var keys: [String: String] = [:]
        for configuration in configurations {
            guard let account = try? AICredentialStoragePolicy.scopedAccount(configuration: configuration),
                  keys[account] == nil else { continue }
            if case .ready(let apiKey) = await credentialStore.lookupAPIKey(configuration: configuration) {
                keys[account] = apiKey
            }
        }
        return keys
    }

    #if DEBUG
    /// PrimuseKit 里的放行表把 App 层的键写成了字面值,这里核对它们没有走样。
    private static func assertPolicyKeysMatchApp() {
        assert(LANSettingsTransferPolicy.scraperSettingsKey == ScraperSettings.defaultsKey)
        assert(LANSettingsTransferPolicy.lyricsAPIServersKey == LyricsAPIServerSettings.defaultsKey)
        assert(LANSettingsTransferPolicy.commentAPIServersKey == CommentAPIServerSettings.defaultsKey)
        assert(LANSettingsTransferPolicy.aiSettingsKey == AISettingsStore.storageKey)
        assert(LANSettingsTransferPolicy.lyricsTranscriptionKey == LyricsTranscriptionSettingsStore.storageKey)
        assert(LANSettingsTransferPolicy.playerEffectKey == FullscreenPlayerEffect.storageKey)
        assert(LANSettingsTransferPolicy.baiduTranslateSecretAccount == BaiduTranslateCredentialStore.account)
        assert(LANSettingsTransferPolicy.listenBrainzConfigurationAccount == ListenBrainzCredentialsStore.account)
        assert(LANSettingsTransferPolicy.scrobbleSecretAccounts == LastFmCredentialsStore.transferableAccounts)
    }
    #endif
}
#endif

#if os(tvOS)
/// 接收端:在 Apple TV 上落地。音乐源已经落盘之后才调用;哪一项装不上只记日志。
@MainActor
enum LANSettingsInstaller {
    /// 返回真正装上的设置分类,供二维码卡片显示。
    static func install(_ incoming: LANSettingsBundle) -> [LANSettingsCategory] {
        let bundle = LANSettingsTransferPolicy.sanitized(incoming)
        let dropped = incoming.values.count + incoming.scraperConfigs.count + incoming.secrets.count
            - bundle.values.count - bundle.scraperConfigs.count - bundle.secrets.count
        var installed = Set<LANSettingsCategory>()
        var failures = 0

        // 1. 秘密先进钥匙串:随后重新载入的刮削设置要据此认出哪些源有 Cookie,歌词 API 服务
        //    与智能功能重新载入时也要读得到凭据。
        for (account, secret) in bundle.secrets.sorted(by: { $0.key < $1.key }) {
            guard let category = LANSettingsTransferPolicy.category(forSecretAccount: account) else { continue }
            if KeychainService.storeTransferredSecret(secret, for: account) {
                installed.insert(category)
            } else {
                failures += 1
            }
        }

        // 2. 自定义刮削配置排在刮削设置之前:刮削设置载入时会删掉找不到配置的自定义源行。
        let decoder = JSONDecoder()
        for entry in bundle.scraperConfigs {
            guard let config = try? decoder.decode(ScraperConfig.self, from: entry.json),
                  config.id == entry.id,
                  ScraperConfigStore.shared.applyTransferredConfig(config, secrets: entry.secrets) else {
                failures += 1
                continue
            }
            installed.insert(.scraping)
        }

        // 3. 播放页背景的「我的图片」:跟着播放背景设置整份换掉电视上的那一份,放在设置值之前,
        //    设置切到「我的图片」时图已经在了。先确认背景设置值本身可解码,且新图全部落盘成功,
        //    避免磁盘紧张或写入失败时把电视原有的自定义背景图一并清空。
        var skipBackdropSettingKey = false
        if let rawBackdrop = bundle.values[LANSettingsTransferPolicy.playerBackdropKey] {
            if LANSettingsBundle.decodeValue(rawBackdrop) != nil {
                var imageIDs: [String] = []
                var backdropStoreFailed = false
                for entry in bundle.backdropImages {
                    if let id = PlayerBackdropImageStore.storeProcessed(entry.data, expectedID: entry.id) {
                        imageIDs.append(id)
                    } else {
                        failures += 1
                        backdropStoreFailed = true
                    }
                }
                if backdropStoreFailed {
                    skipBackdropSettingKey = true
                } else {
                    PlayerBackdropSettingsStore.shared.replaceCustomImages(with: imageIDs)
                }
            } else {
                failures += 1
                skipBackdropSettingKey = true
            }
        }

        // 4. 设置值,刮削设置最先。经 CloudKVSSync 写入:这台电视自己的 iCloud 旧值盖不回来,
        //    也不会被推进电视登录的账号;已经载入的 store 按外部变更重新载入。
        for key in LANSettingsTransferPolicy.applicationOrder(of: bundle.values.keys) {
            if skipBackdropSettingKey, key == LANSettingsTransferPolicy.playerBackdropKey {
                continue
            }
            guard let category = LANSettingsTransferPolicy.category(forValueKey: key),
                  let data = bundle.values[key],
                  let value = LANSettingsBundle.decodeValue(data) else {
                failures += 1
                continue
            }
            CloudKVSSync.shared.applyTransferred(key: key, value: value)
            installed.insert(category)
        }

        // 听歌记录的账号换了:被拒过的旧凭据记录作废,攒着的记录用新账号补报。
        if installed.contains(.scrobble) {
            NotificationCenter.default.post(name: .scrobbleSettingsChanged, object: nil)
            ScrobbleService.shared.retryPendingNow()
        }

        plog("📺 LAN settings installed values=\(bundle.values.count) configs=\(bundle.scraperConfigs.count) secrets=\(bundle.secrets.count) backdropImages=\(bundle.backdropImages.count) failures=\(failures) dropped=\(dropped)")
        return installed.sorted()
    }
}
#endif

#if !os(tvOS)
extension LibrarySnapshotSync {
    // MARK: 分段直传(Apple TV 二维码带 v>=2,支持按项勾选发送)

    /// 每批封面的原始字节上限。批小一些,进度更平滑,TV 端单次内存也小。
    private static let lanArtworkBatchBytes = 4 * 1024 * 1024

    /// 按 `selection` 发送勾选的各段(音乐源与凭据、曲库、分批封面、设置),最后通知 TV 收尾。
    /// 某段失败时之前的段已在 Apple TV 上落盘,调用方可以从失败的那段接着发。
    /// 曲库超出整库发送的上限且本次勾选了音乐源时,能自己扫描的 Apple TV 跳过曲库与封面两段,
    /// 收尾时请它扫描音乐源;未勾选音乐源或旧版 TV 则报曲库太大。
    func sendToTVOverLANStaged(
        _ link: LANPairLink,
        startingAt firstStage: LANTransferStage = .sources,
        selection: LANTransferSelection = LANTransferSelection(),
        progress: @escaping @Sendable (LANTransferProgress) -> Void
    ) async -> Result<LANStagedTransferOutcome, LANStagedTransferFailure> {
        let effective = selection.effective(for: link)
        guard selection.hasAnySelected(for: link) else {
            return .failure(LANStagedTransferFailure(stage: .sources, failure: .cancelled))
        }
        // 曲库段与封面段读同一份整库快照;未勾选这两项时完全不导出快照。
        var preparedLibrary: Result<Data, AppleTVTransferFailure>?
        func libraryData() async -> Result<Data, AppleTVTransferFailure> {
            if let preparedLibrary { return preparedLibrary }
            let prepared = await libraryDataForTransfer()
            preparedLibrary = prepared
            return prepared
        }
        var skippedLibrarySongCount: Int?
        func stopped(at stage: LANTransferStage, _ failure: AppleTVTransferFailure)
            -> Result<LANStagedTransferOutcome, LANStagedTransferFailure> {
            .failure(LANStagedTransferFailure(stage: skippedLibrarySongCount != nil ? .library : stage,
                                              failure: failure))
        }
        let sendsStandaloneSettings = !effective.sources && effective.settings
        for stage in LANTransferStage.allCases where stage >= firstStage {
            guard !Task.isCancelled else { return stopped(at: stage, .cancelled) }
            let result: Result<Void, AppleTVTransferFailure>
            switch stage {
            case .sources:
                guard effective.sources else { continue }
                result = await sendLANSourcesStage(link, includeSettings: effective.settings, progress: progress)
            case .library:
                guard effective.library, skippedLibrarySongCount == nil else { continue }
                progress(LANTransferProgress(stage: .library, activity: .preparing))
                let data = await libraryData()
                if case .failure(.libraryTooLarge(let songCount)) = data,
                   effective.sources,
                   link.supportsSourcesOnlyTransfer {
                    plog("LibrarySnapshotSync: LAN library of \(songCount) songs exceeds the transfer limit — sending sources only, TV scans them")
                    skippedLibrarySongCount = songCount
                    continue
                }
                result = await sendLANLibraryStage(
                    link,
                    libraryData: data,
                    keepsExistingSources: !effective.sources,
                    progress: progress
                )
            case .artwork:
                guard effective.artwork, skippedLibrarySongCount == nil else { continue }
                progress(LANTransferProgress(stage: .artwork, activity: .preparing))
                let data = await libraryData()
                if case .failure(.libraryTooLarge(let songCount)) = data,
                   effective.sources,
                   link.supportsSourcesOnlyTransfer {
                    skippedLibrarySongCount = songCount
                    continue
                }
                result = await sendLANArtworkStage(link, libraryData: data, progress: progress)
            case .finish:
                if sendsStandaloneSettings {
                    progress(LANTransferProgress(stage: .finish, activity: .preparing))
                } else if skippedLibrarySongCount == nil {
                    progress(LANTransferProgress(stage: .finish, activity: .sending))
                }
                let standaloneSettings = sendsStandaloneSettings
                    ? await lanSettings(for: link, included: true)
                    : nil
                let request = LANFinishRequest(
                    scanSources: skippedLibrarySongCount != nil,
                    skippedLibrarySongCount: skippedLibrarySongCount,
                    settings: standaloneSettings
                )
                result = await postLANStage(.finish, link: link, timeout: 30, body: { try request.jsonData() }) { fraction in
                    guard sendsStandaloneSettings else { return }
                    progress(LANTransferProgress(
                        stage: .finish,
                        activity: fraction < 1 ? .sending : .waitingForTV,
                        fraction: fraction
                    ))
                }
            }
            if case .failure(let failure) = result {
                plog("LibrarySnapshotSync: LAN staged transfer stopped at \(stage.rawValue) — \(failure.diagnosticCode)")
                return stopped(at: stage, failure)
            }
        }
        return .success(skippedLibrarySongCount.map { .sourcesOnly(librarySongCount: $0) } ?? .sent)
    }

    /// 设置随这一段一起到:能收设置的 TV 在音乐源落盘之后装设置,设置装不上也不拒这一段。
    private func sendLANSourcesStage(
        _ link: LANPairLink,
        includeSettings: Bool,
        progress: @escaping @Sendable (LANTransferProgress) -> Void
    ) async -> Result<Void, AppleTVTransferFailure> {
        progress(LANTransferProgress(stage: .sources, activity: .preparing))
        let credentials: CredentialBundle
        switch await gatherCredentialBundleResult(respectingChannel: false) {
        case .success(let bundle):
            credentials = bundle
        case .failure(let failure):
            plog("LibrarySnapshotSync: LAN sources stage aborted — \(failure.diagnosticCode)")
            return .failure(failure)
        }
        let settings = await lanSettings(for: link, included: includeSettings)
        let payload = LANSyncPayload(sourcesGz: lanSourcesGz(), radioStationsGz: lanRadioStationsGz(),
                                     credentials: credentials, settings: settings)
        guard payload.isCompleteSourcesStage else {
            plog("LibrarySnapshotSync: LAN sources stage is incomplete after preparation")
            return .failure(.snapshotPreparationFailed)
        }
        return await postLANStage(.sources, link: link, timeout: 30, body: { try payload.jsonData() }) { fraction in
            progress(LANTransferProgress(stage: .sources,
                                         activity: fraction < 1 ? .sending : .waitingForTV,
                                         fraction: fraction))
        }
    }

    /// 曲库不带封面,连同 `sourcesGz` 一起发(兼容旧版 TV 的完整性检查;未勾选音乐源时以
    /// `keepsExistingSources` 告知新版 TV 保留本机现有音乐源)。
    private func sendLANLibraryStage(
        _ link: LANPairLink,
        libraryData: Result<Data, AppleTVTransferFailure>,
        keepsExistingSources: Bool,
        progress: @escaping @Sendable (LANTransferProgress) -> Void
    ) async -> Result<Void, AppleTVTransferFailure> {
        let rawLibraryData: Data
        switch libraryData {
        case .success(let data):
            rawLibraryData = data
        case .failure(let failure):
            return .failure(failure)
        }
        guard let libraryGz = Self.gzip(rawLibraryData), !libraryGz.isEmpty else {
            plog("LibrarySnapshotSync: LAN library snapshot compression failed")
            return .failure(.snapshotPreparationFailed)
        }
        var payload = LANSyncPayload(
            libraryGz: libraryGz,
            sourcesGz: lanSourcesGz(),
            keepsExistingSources: keepsExistingSources ? true : nil
        )
        if let lyrics = Self.gatherLyricsBlob() { payload.lyricsGz = Self.gzip(lyrics.data) }
        guard payload.isCompleteLibraryStage else {
            plog("LibrarySnapshotSync: LAN library stage is incomplete after preparation")
            return .failure(.snapshotPreparationFailed)
        }
        return await postLANStage(.library, link: link, timeout: 600, body: { try payload.jsonData() }) { fraction in
            progress(LANTransferProgress(stage: .library,
                                         activity: fraction < 1 ? .sending : .waitingForTV,
                                         fraction: fraction))
        }
    }

    private func sendLANArtworkStage(
        _ link: LANPairLink,
        libraryData: Result<Data, AppleTVTransferFailure>,
        progress: @escaping @Sendable (LANTransferProgress) -> Void
    ) async -> Result<Void, AppleTVTransferFailure> {
        let rawLibraryData: Data
        switch libraryData {
        case .success(let data):
            rawLibraryData = data
        case .failure(let failure):
            return .failure(failure)
        }
        guard let artwork = await MusicLibrary.collectPortableArtwork(fromSnapshotData: rawLibraryData) else {
            return .failure(Task.isCancelled ? .cancelled : .snapshotPreparationFailed)
        }
        let batches = LANArtworkBatch.batches(
            customAssets: artwork.customAssets,
            cachedAssets: artwork.cachedAssets,
            references: artwork.references,
            maximumRawBytes: Self.lanArtworkBatchBytes
        )
        plog("LibrarySnapshotSync: LAN artwork stage \(artwork.rawBytes)B in \(batches.count) batches")
        for (offset, batch) in batches.enumerated() {
            let index = offset + 1
            let count = batches.count
            guard let position = LANArtworkBatchPosition(index: index, count: count) else {
                plog("LibrarySnapshotSync: LAN artwork stage has too many batches (\(count))")
                return .failure(.snapshotPreparationFailed)
            }
            let result = await postLANStage(
                .artwork, link: link, timeout: 60,
                headers: [LANArtworkBatchPosition.headerName: position.headerValue],
                body: { try batch.jsonData() }
            ) { fraction in
                progress(LANTransferProgress(stage: .artwork, activity: .sending,
                                             fraction: (Double(offset) + fraction) / Double(count),
                                             batchIndex: index, batchCount: count))
            }
            if case .failure = result { return result }
        }
        return .success(())
    }

    /// 编码 → 用二维码里的密钥加密 → POST 到该段的路径。
    private func postLANStage(
        _ stage: LANTransferStage,
        link: LANPairLink,
        timeout: TimeInterval,
        headers: [String: String] = [:],
        body: () throws -> Data,
        onSent: (@Sendable (Double) -> Void)? = nil
    ) async -> Result<Void, AppleTVTransferFailure> {
        guard let url = link.url(for: stage) else { return .failure(.invalidPairingLink) }
        let json: Data
        do {
            json = try body()
        } catch {
            return .failure(.payloadEncodingFailed(detail: Self.diagnosticDetail(error)))
        }
        var requestHeaders = headers
        let box: Data?
        if link.supportsAuthenticatedTransfer {
            let sequence = UUID().uuidString.lowercased()
            requestHeaders[LANSyncRequestAuthentication.sequenceHeaderName] = sequence
            let aad = LANSyncRequestAuthentication.associatedData(
                path: stage.path,
                batchHeader: requestHeaders[LANArtworkBatchPosition.headerName],
                sequence: sequence
            )
            box = LANSyncCrypto.seal(json, key: link.key, authenticating: aad)
        } else {
            box = LANSyncCrypto.seal(json, key: link.key)
        }
        guard let box else {
            return .failure(.payloadEncryptionFailed)
        }
        guard box.count <= LANTransferSizePolicy.maximumSealedBytes else {
            plog("LibrarySnapshotSync: LAN \(stage.rawValue) body \(box.count)B exceeds the Apple TV limit")
            return .failure(.snapshotPreparationFailed)
        }
        return await postSealedLANBody(box, to: url, link: link, timeout: timeout,
                                       headers: requestHeaders, onSent: onSent)
    }

    /// `timeout` 是空闲超时:请求体发完之后等 TV 回应的时间也算在内。
    func postSealedLANBody(
        _ box: Data,
        to url: URL,
        link: LANPairLink,
        timeout: TimeInterval,
        headers: [String: String] = [:],
        onSent: (@Sendable (Double) -> Void)? = nil
    ) async -> Result<Void, AppleTVTransferFailure> {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(link.pairCode, forHTTPHeaderField: "X-Primuse-Pair-Code")
        for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
        req.timeoutInterval = timeout
        let delegate = onSent.map { LANUploadProgressDelegate(report: $0) }
        do {
            let (_, resp) = try await URLSession.shared.upload(for: req, from: box, delegate: delegate)
            guard let http = resp as? HTTPURLResponse else {
                plog("LibrarySnapshotSync: LAN send failed — non-HTTP response \(url.path)")
                return .failure(.invalidTVResponse)
            }
            guard http.statusCode == 200 else {
                plog("LibrarySnapshotSync: LAN send rejected HTTP \(http.statusCode) (\(box.count)B) \(link.host):\(link.port)\(url.path)")
                return .failure(.tvRejected(statusCode: http.statusCode))
            }
            plog("LibrarySnapshotSync: LAN send → OK (\(box.count)B) \(link.host):\(link.port)\(url.path)")
            return .success(())
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            plog("LibrarySnapshotSync: LAN send failed \(url.path) — \(error)")
            return .failure(.localNetworkFailed(detail: Self.diagnosticDetail(error)))
        }
    }
}

/// 把一次上传的已发送比例报给发送界面。每前进 1% 或发完时才报,免得主线程被刷屏。
private final class LANUploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var lastReported = -1.0

    init(report: @escaping @Sendable (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        let shouldReport: Bool = lock.withLock {
            guard fraction >= 1 || fraction - lastReported >= 0.01 else { return false }
            lastReported = fraction
            return true
        }
        if shouldReport { report(fraction) }
    }
}
#endif
