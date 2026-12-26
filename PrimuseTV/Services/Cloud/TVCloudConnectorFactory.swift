#if os(tvOS)
import Foundation
import os
import PrimuseKit

/// 电视端构造云盘连接器。
///
/// iOS / macOS 的云盘连接器从 `CloudTokenManager` 的钥匙串取 token;电视端的凭据
/// 来自 `TVCredentialStore`(本地登录 / CloudKit 凭据包 / 可同步钥匙串三条链合并)。
/// 两边其实是同一个钥匙串命名空间(`CloudCredentialStorageKeyPolicy`),只是电视端
/// 的凭据可能只到过凭据包、还没落钥匙串。这里在构造连接器前补齐那一步,
/// 连接器就能原样复用,不必为电视端再写一套列目录。
enum TVCloudConnectorFactory {
    /// 只在钥匙串里确实没有 token 时才写入,避免把连接器自己刷新出来的新 token
    /// 覆盖成凭据包里那个旧的。
    static func seedKeychainIfNeeded(
        sourceID: String,
        type: MusicSourceType,
        credential: SourceCredential?
    ) async {
        let manager = CloudTokenManager(sourceID: sourceID)
        let accessToken = credential?.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let refreshToken = credential?.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if await manager.getTokens() == nil, !accessToken.isEmpty || !refreshToken.isEmpty {
            await manager.saveTokens(
                CloudTokenManager.Tokens(
                    accessToken: accessToken,
                    refreshToken: refreshToken.isEmpty ? nil : refreshToken,
                    expiresAt: accessToken.isEmpty ? .distantPast : nil,
                    tokenType: nil,
                    extra: (credential?.extra.isEmpty ?? true) ? nil : credential?.extra
                )
            )
        }
        let clientID = credential?.clientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawSecret = credential?.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientSecret = (rawSecret?.isEmpty == false) ? rawSecret : nil
        let existingAppCredentials = await manager.getAppCredentials()
        // Google Drive supports personal OAuth clients (#585): always prefer a
        // non-empty synced personal `clientID` over the built-in client, even if
        // an older built-in client was seeded previously.
        if type == .googleDrive, !clientID.isEmpty {
            if existingAppCredentials?.clientId != clientID
                || existingAppCredentials?.clientSecret != clientSecret {
                await manager.saveAppCredentials(
                    CloudTokenManager.AppCredentials(
                        clientId: clientID,
                        clientSecret: clientSecret
                    )
                )
            }
            return
        }
        guard existingAppCredentials == nil else { return }
        // 取值顺序与 iPhone 端一致:应用级内置密钥优先,其次才是随凭据包同步
        // 过来的。手机上用内置密钥授权时不一定往每个源写过 client 记录,少了这层
        // 兜底,token 过期后电视端就刷新不回来了。
        if let builtIn = BuiltInCloudCredentials.credentials(for: type) {
            await manager.saveAppCredentials(
                CloudTokenManager.AppCredentials(
                    clientId: builtIn.clientId,
                    clientSecret: builtIn.clientSecret
                )
            )
            return
        }
        guard !clientID.isEmpty else { return }
        await manager.saveAppCredentials(
            CloudTokenManager.AppCredentials(
                clientId: clientID,
                clientSecret: clientSecret
            )
        )
    }

    /// 授权成功后把 token 落进连接器和播放解析器共用的那一份钥匙串。在电视上登录得到的是这台电视
    /// 自己的一条链(`CloudCredentialOwnership`),先记归属,令牌才会写进本机项、优先于凭据包。
    static func persist(sourceID: String, result: CloudDeviceAuthResult) async {
        CloudCredentialOwnership.setOwnsChain(true, sourceID: sourceID)
        let manager = CloudTokenManager(sourceID: sourceID)
        await manager.saveTokens(
            CloudTokenManager.Tokens(
                accessToken: result.credential.token ?? "",
                refreshToken: result.credential.refreshToken,
                expiresAt: result.expiresAt,
                tokenType: result.tokenType,
                extra: result.credential.extra.isEmpty ? nil : result.credential.extra
            )
        )
        if let clientID = result.credential.clientID, !clientID.isEmpty {
            await manager.saveAppCredentials(
                CloudTokenManager.AppCredentials(
                    clientId: clientID,
                    clientSecret: result.credential.clientSecret
                )
            )
        }
    }

    /// 电视端直接用 115 的 Refresh Token 换发成功后,按这台电视的自有链写进钥匙串。
    @discardableResult
    static func persistPan115RefreshTokenExchange(
        sourceID: String,
        tokens: CloudTokenManager.Tokens
    ) async -> Bool {
        CloudCredentialOwnership.setOwnsChain(true, sourceID: sourceID)
        let manager = CloudTokenManager(sourceID: sourceID)
        return await manager.saveTokens(tokens)
    }

    /// 保存云盘来源前,把用户填的 API token / client 凭据写进连接器与扫码流程
    /// 共用的那份钥匙串,并返回本次真正要用的 client_id / client_secret。
    ///
    /// 取值顺序与 iPhone 端一致:内置凭据优先(百度、123 这类应用级密钥必须用
    /// 我们自己的),其次才是用户在电视上填的。返回 nil 表示该类型不需要
    /// client 凭据(Drime 用 API token)或确实一个都没有。
    @discardableResult
    static func stageCredentials(
        sourceID: String,
        type: MusicSourceType,
        apiToken: String,
        clientID: String,
        clientSecret: String
    ) async -> (id: String, secret: String?)? {
        let manager = CloudTokenManager(sourceID: sourceID)
        if type == .drime {
            let token = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                CloudCredentialOwnership.setOwnsChain(true, sourceID: sourceID)
                await manager.saveTokens(CloudTokenManager.Tokens(accessToken: token))
            }
            return nil
        }
        let resolved: (id: String, secret: String?)?
        if let builtIn = BuiltInCloudCredentials.credentials(for: type) {
            resolved = (builtIn.clientId, builtIn.clientSecret)
        } else {
            let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
            let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            resolved = id.isEmpty ? nil : (id, secret.isEmpty ? nil : secret)
        }
        guard let resolved else { return nil }
        // 123 云盘用 client 凭据直接换 token,电视上填的这组就是这台电视自己的。
        if type == .pan123 { CloudCredentialOwnership.setOwnsChain(true, sourceID: sourceID) }
        await manager.saveAppCredentials(
            CloudTokenManager.AppCredentials(clientId: resolved.id, clientSecret: resolved.secret)
        )
        return resolved
    }

    /// 按类型造连接器。返回 nil 表示该类型不是电视端能自建库的云盘。
    /// 注意构造本身不碰钥匙串 —— 补种要在首次列举前由 `seedKeychainIfNeeded` 完成。
    private static let baiduConnectors = OSAllocatedUnfairLock<[String: any MusicSourceConnector]>(initialState: [:])

    /// 播放时读标签、找歌词、补封面、扫描各要读一次百度的文件:同一个账号共用一个连接器,它留着的文件夹列表和直链才用得上。
    static func sharedBaiduConnector(source: MusicSource) -> (any MusicSourceConnector)? {
        let key = source.id + "|" + (source.cloudAccountID ?? "")
        return baiduConnectors.withLock { kept in
            if let connector = kept[key] { return connector }
            kept = kept.filter { !$0.key.hasPrefix(source.id + "|") }
            let connector = makeConnector(source: source)
            kept[key] = connector
            return connector
        }
    }

    static func makeConnector(source: MusicSource) -> (any MusicSourceConnector)? {
        guard source.type.requiresOAuth else { return nil }
        switch source.type {
        case .oneDrive: return OneDriveSource(sourceID: source.id)
        case .dropbox: return DropboxSource(sourceID: source.id)
        case .aliyunDrive: return AliyunDriveSource(sourceID: source.id)
        case .googleDrive: return GoogleDriveSource(sourceID: source.id, storedAccessMode: source.googleDriveAccessMode)
        case .baiduPan: return BaiduPanSource(sourceID: source.id, persistsLinks: false)
        case .pan115: return U115Source(sourceID: source.id)
        case .pan123: return Pan123Source(sourceID: source.id)
        case .drime: return DrimeSource(sourceID: source.id)
        case .guangya: return GuangYaSource(sourceID: source.id)
        case .pcloud: return PCloudSource(sourceID: source.id)
        default: return nil
        }
    }

    /// 按段读网盘里的一个文件(读标签、封面和 CUE)。同一批文件共用传进来的连接器,它记着列过的
    /// 文件夹和取到的直链;凭据与列目录时一样,第一次读之前补进钥匙串。
    static func makeRangeReader(
        connector: any MusicSourceConnector,
        source: MusicSource,
        credential: SourceCredential?,
        path: String,
        size: Int64
    ) -> TVConnectorByteReader {
        let sourceID = source.id
        let sourceType = source.type
        return TVConnectorByteReader(connector: connector, filePath: path, knownLength: size, prepare: {
            await TVCloudConnectorFactory.seedKeychainIfNeeded(
                sourceID: sourceID, type: sourceType, credential: credential
            )
        })
    }

    /// 使用云端 token 连接器的云盘；InfiniCLOUD 使用 WebDAV 连接器。
    /// 单列一份是为了让扫描器的分派条件只认「确实造得出连接器」的类型:
    /// 以后新增云盘类型时,先在 `makeConnector` 补分支,再加进这里。
    static let supportedTypes: Set<MusicSourceType> = [
        .oneDrive, .dropbox, .aliyunDrive, .googleDrive,
        .baiduPan, .pan115, .pan123, .drime, .guangya, .pcloud,
    ]
}
#endif
