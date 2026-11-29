import Foundation
import PrimuseKit

/// One-shot launch migration that deduplicates OAuth-typed
/// `MusicSource` rows by upstream account identity. Splits the legacy
/// "every OAuth flow mints a new UUID" model into the post-stage-4
/// "one CloudAccount per upstream account, mounts hang off it" shape
/// without forcing the user to re-add anything.
///
/// Algorithm per launch:
/// 1. Collect every active OAuth-typed source.
/// 2. For each, instantiate the connector and call
///    `accountIdentifier()`. Skip sources that fail (network down,
///    token revoked) — they'll be retried on the next launch.
/// 3. Group by `(provider, accountUID)`. Single-mount groups just get
///    a `CloudAccount` record + `mount.cloudAccountID` set.
/// 4. Multi-mount groups: keep the row elected by
///    `CloudAccountMountKeeperPolicy`(id 最小的那份 —— 只用会同步、且不会变的
///    字段，两台设备才会选出同一份；以前按 `lastScannedAt` 选，它不进 CloudKit
///    载荷，两台设备各选各的、互删对方留下的那份，最后两份都没了)as the
///    keeper, repoint every other group member's songs to the keeper's id,
///    then soft-delete the redundant rows via `SourcesStore.remove()`. That
///    fires `primuseSourceDidSoftDelete`, which CloudKitSyncService persists
///    as a durable tombstone so historical mounts cannot return after cursor
///    reset.
///
/// Idempotent. The `migrationKey` UserDefaults flag guards against a
/// repeat run; clearing the flag forces a re-migration on next launch
/// (useful for support / debugging).
@MainActor
enum CloudAccountMigrationService {
    // v2: re-run once for everyone so the credential-free config dedup
    // (phase 1.5) gets a chance to collapse duplicate OAuth mounts that the
    // v1 run couldn't (e.g. a clean reinstall where tokens are gone).
    static let migrationKey = "primuse.cloudAccountMigration.v2"

    static func runIfNeeded(
        sourcesStore: SourcesStore,
        sourceManager: SourceManager,
        library: MusicLibrary
    ) async {
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
        plog("☁️ CloudAccountMigration: starting")
        let stats = await run(
            sourcesStore: sourcesStore,
            sourceManager: sourceManager,
            library: library
        )
        plog("☁️ CloudAccountMigration: done (linked=\(stats.linked) merged=\(stats.merged) songsRepointed=\(stats.songsRepointed) failed=\(stats.failed))")
        // Only mark complete when every source resolved cleanly. With
        // failed > 0, the next launch retries — common case is a
        // network blip or token-refresh-needed source: re-OAuth
        // through the UI repopulates the keychain, then the next
        // launch can identify and merge it. Sources that cannot be
        // identified stay intact until identity can be proven.
        if stats.failed == 0 && stats.examined > 0 {
            UserDefaults.standard.set(true, forKey: migrationKey)
        } else if stats.examined == 0 {
            plog("☁️ CloudAccountMigration: no OAuth sources yet (likely still syncing) — will retry next launch")
        } else {
            plog("☁️ CloudAccountMigration: \(stats.failed) source(s) couldn't identify — will retry next launch")
        }
    }

    struct Stats {
        var linked: Int = 0
        var merged: Int = 0
        var songsRepointed: Int = 0
        var failed: Int = 0
        /// How many OAuth sources this run actually looked at. 0 means the
        /// sources haven't synced down yet — don't mark the migration
        /// complete, or a clean reinstall would "finish" before CloudKit
        /// delivers the duplicate mounts and never get to dedup them.
        var examined: Int = 0
    }

    /// The actual migration body. Exposed (without the UserDefaults
    /// guard) so a future "Re-run migration" support button can drive
    /// it on demand.
    static func run(
        sourcesStore: SourcesStore,
        sourceManager: SourceManager,
        library: MusicLibrary
    ) async -> Stats {
        var stats = Stats()

        let oauthSources = sourcesStore.sources.filter { $0.type.requiresOAuth }
        stats.examined = oauthSources.count
        guard !oauthSources.isEmpty else { return stats }

        // (provider, accountUID) → array of source.id, ordered with the
        // most recently scanned first so the keeper election below is
        // O(1).
        var grouped: [String: [MusicSource]] = [:]
        // Every source that failed network identification (dead creds OR
        // transient), for the credential-free config dedup below.
        var unidentified: [MusicSource] = []

        for source in oauthSources {
            do {
                let conn = sourceManager.connector(for: source)
                guard let oauthConn = conn as? OAuthCloudSource else {
                    plog("☁️ Migration skip: \(source.type.rawValue) connector doesn't implement OAuthCloudSource")
                    continue
                }
                try await conn.connect()
                let uid = try await oauthConn.accountIdentifier()
                let key = "\(source.type.rawValue):\(uid)"
                grouped[key, default: []].append(source)
                plog("☁️ Migration: source=\(source.id) (\(source.type.rawValue)) → uid=\(uid)")
            } catch {
                stats.failed += 1
                unidentified.append(source)
                if isDeadCredentialError(error) {
                    plog("⚠️ Migration: phase 1 skip source=\(source.id) (\(source.type.rawValue)) — credentials require re-authorization; source retained — \(error.localizedDescription)")
                } else {
                    plog("⚠️ Migration: phase 1 skip source=\(source.id) (\(source.type.rawValue)) — transient, retry next launch — \(error.localizedDescription)")
                }
            }
        }

        for (key, members) in grouped {
            // 分组键以 provider 开头，组内成员的 provider 一致。
            let provider = members[0].type
            let uidPart = key.dropFirst(provider.rawValue.count + 1)
            let accountUID = String(uidPart)
            let accountID = CloudAccount.deriveID(provider: provider, accountUID: accountUID)
            let keeper = electKeeper(among: members)

            // Always ensure a CloudAccount row exists (keyed on the
            // deterministic id). An existing row is left as it is: re-upserting
            // it only stamped a new `modifiedAt`, so every launch on which the
            // migration had to retry (a source that cannot identify) sent the
            // same account to iCloud again and every other device received it.
            let account = sourcesStore.ensureAccount(CloudAccount(
                id: accountID,
                provider: provider,
                accountUID: accountUID,
                createdAt: Date()
            ))

            // Wire the keeper to the account and retain any directory labels
            // learned by duplicate mounts before those rows become tombstones.
            linkKeeper(
                keeper,
                accountID: account.id,
                directoryNames: mergedDirectoryDisplayNames(from: members),
                in: sourcesStore
            )
            stats.linked += 1

            // Single-mount group → done; nothing to merge.
            guard members.count > 1 else { continue }

            let toMerge = members.filter { $0.id != keeper.id }
            plog("☁️ Migration: account=\(accountID) keeper=\(keeper.id) merging \(toMerge.count) duplicate mount(s): \(toMerge.map(\.id))")

            // Repoint every song that pointed at a redundant mount to
            // the keeper. Per stage-2 design we keep song.id stable
            // (don't recompute hash), only swap sourceID — playlists
            // and play history stay valid.
            let redundantIDs = Set(toMerge.map(\.id))
            // 改挂之前要答得出这几个挂载上有哪些歌:答不出就不软删,不然那些歌跟着没了,下次启动再来。
            // 前面认账号时等过网络,所以在用到的这一刻问,不是在入口。
            guard let repointed = await repointSongs(from: redundantIDs, to: keeper.id, library: library) else {
                stats.failed += 1
                continue
            }
            stats.songsRepointed += repointed

            // Soft-delete the redundant mounts. This triggers
            // `primuseSourceDidSoftDelete`, which CloudKitSyncService
            // translates into a durable tombstone payload.
            for source in toMerge {
                sourcesStore.remove(id: source.id)
                stats.merged += 1
            }
        }

        // Phase 1.5: credential-free dedup. When *no* live credentials are
        // available (the classic "clean reinstall → CloudKit pulls every
        // historical OAuth mount back down, but the tokens are gone so none
        // can identify over the network" shape), phases 1 & 2 can't help —
        // grouped is empty so there's no keeper to attribute orphans to, and
        // the duplicates all just show up in the list.
        //
        // But duplicate mounts of the same account share an identical set of
        // scanned folder ids (cloud folder ids are globally unique and embed
        // the drive/account id), so we can collapse *exact* config duplicates
        // with zero network calls. This only merges sources whose scanned
        // folders are byte-identical — never two distinct accounts (their
        // folder ids differ), and never same-account-different-folder mounts
        // (those wait for the credential path once the user re-authenticates).
        let bySignature = Dictionary(grouping: unidentified.compactMap { source -> (String, MusicSource)? in
            guard let sig = accountConfigSignature(for: source) else { return nil }
            return (sig, source)
        }, by: { $0.0 }).mapValues { $0.map(\.1) }
        for (_, dupes) in bySignature where dupes.count > 1 {
            let keeper = electKeeper(among: dupes)
            let toMerge = dupes.filter { $0.id != keeper.id }
            linkKeeper(
                keeper,
                accountID: nil,
                directoryNames: mergedDirectoryDisplayNames(from: dupes),
                in: sourcesStore
            )
            plog("☁️ Migration: phase 1.5 config-dedup — \(toMerge.count) exact-duplicate \(keeper.type.rawValue) mount(s) → keeper=\(keeper.id)")
            let redundantIDs = Set(toMerge.map(\.id))
            // 同上:答不出这几个挂载上有哪些歌就不软删。
            guard let repointed = await repointSongs(from: redundantIDs, to: keeper.id, library: library) else {
                stats.failed += 1
                continue
            }
            stats.songsRepointed += repointed
            for source in toMerge {
                sourcesStore.remove(id: source.id)
                stats.merged += 1
            }
        }
        return stats
    }

    /// 把挂在多余挂载上的歌改挂到 keeper 上(歌曲 id 不变,只换 `sourceID`),返回改挂了几首。
    /// nil:此刻答不了,什么都没改,调用方不能接着软删多余的挂载。
    static func repointSongs(from redundantIDs: Set<String>, to keeperID: String, library: MusicLibrary) async -> Int? {
        guard !redundantIDs.isEmpty else { return 0 }
        await library.whenUsable()
        guard let host = library.catalogHost else { return nil }
        _ = await host.waitUntilAuthoritativeWritesCommitted()
        guard host.pendingWrites.answersLikeMemory, let catalog = host.mirror.caughtUpCatalog else { return nil }
        var totalRepointed = 0
        for sourceID in redundantIDs.sorted() where sourceID != keeperID {
            guard let rowids = try? catalog.rowList(.source(sourceID)).rowids else { return nil }
            guard !rowids.isEmpty else { continue }
            for start in stride(from: 0, to: rowids.count, by: 1_000) {
                let slice = Array(rowids[start..<min(start + 1_000, rowids.count)])
                let repointed: [Song]? = await Task.detached(priority: .utility) {
                    guard let rows = try? catalog.songs(rowids: slice) else { return nil }
                    return rows.filter { $0.sourceID == sourceID }.map { song in
                        var copy = song
                        copy.sourceID = keeperID
                        return copy
                    }
                }.value
                guard let repointed else { return nil }
                guard !repointed.isEmpty else { continue }
                library.addSongs(
                    repointed,
                    affectedSourceIDs: [sourceID, keeperID],
                    notifyRemovals: false,
                    pruneMissingSongs: false,
                    indexMaintenance: .immediate
                )
                totalRepointed += repointed.count
            }
        }
        if totalRepointed > 0 {
            _ = await host.waitUntilAuthoritativeWritesCommitted()
        }
        return totalRepointed
    }

    /// 多份挂载里留下哪一份。规则与收敛论证见 `CloudAccountMountKeeperPolicy`。
    ///
    /// 已经跑过迁移的设备不会删掉别的设备后来选出的 keeper：
    /// - 标记已置就不再跑；
    /// - 识别失败而每次启动重跑时，别的设备删掉的成员已随墓碑同步过来、不在
    ///   `sources`(只含活行)里，组里只剩那一份，单成员组什么都不删；
    /// - 墓碑还没到、两份都活着，就按同一条规则再选一次 —— 对方在看得见我方那份
    ///   的情况下选了另一份，说明另一份 id 更小，我方也会选它，删的是同一份。
    private static func electKeeper(among members: [MusicSource]) -> MusicSource {
        let keeperID = CloudAccountMountKeeperPolicy.keeperID(among: members.map(\.id))
        return members.first { $0.id == keeperID } ?? members[0]
    }

    /// 把 keeper 挂到账号上、补上重复挂载学到的目录名。已经挂好、也没有新目录名
    /// 时不写：`update` 会抬 `modifiedAt`，而识别失败的设备每次启动都会重跑迁移，
    /// 每次都抬一次会让这台设备的副本在 CloudKit 的 LWW 里压过别的设备真正的编辑。
    private static func linkKeeper(
        _ keeper: MusicSource,
        accountID: String?,
        directoryNames: [String: String],
        in sourcesStore: SourcesStore
    ) {
        let selected = Set(keeper.scannedDirectories)
        let addsDirectoryNames = directoryNames.contains { key, _ in
            selected.contains(key) && keeper.scannedDirectoryDisplayNames[key] == nil
        }
        let needsAccount = accountID != nil && keeper.cloudAccountID != accountID
        guard needsAccount || addsDirectoryNames else { return }
        sourcesStore.update(keeper.id) {
            if let accountID { $0.cloudAccountID = accountID }
            $0.scannedDirectoryDisplayNames.merge(directoryNames) { current, _ in current }
        }
    }

    private static func mergedDirectoryDisplayNames(
        from sources: [MusicSource]
    ) -> [String: String] {
        sources.reduce(into: [String: String]()) { result, source in
            let selected = Set(source.scannedDirectories)
            result.merge(source.scannedDirectoryDisplayNames.filter { selected.contains($0.key) }) {
                current, _ in current
            }
            result.merge(CloudDirectoryNameStore.displayNames(for: source.id).filter {
                selected.contains($0.key)
            }) { current, _ in current }
        }
    }

    /// True only when the error means the source's credentials are
    /// *definitively* unusable (token revoked / refresh permanently
    /// failed / nothing stored), as opposed to a transient network or
    /// server hiccup. Phase 2's destructive orphan attribution gates on
    /// this so a launch-time network blip never gets a live source
    /// soft-deleted and its songs repointed to another account.
    ///
    /// Network / transient errors (URLError, `apiError` for 5xx/timeout,
    /// `rateLimited`, `invalidResponse`) deliberately return false.
    private static func isDeadCredentialError(_ error: Error) -> Bool {
        switch error {
        case CloudDriveError.notAuthenticated,
             CloudDriveError.tokenRefreshFailed:
            return true
        default:
            return false
        }
    }

    /// A credential-free account fingerprint: the source's scanned cloud
    /// folder ids. These ids are globally unique per drive/account and embed
    /// the account identity, so two OAuth mounts with byte-identical folder
    /// sets are provably the same account — letting us dedup exact duplicates
    /// even when no token is available to identify them over the network.
    /// Returns nil for sources with no scanned folders yet (can't判定, so they
    /// don't participate in this fallback dedup).
    private static func accountConfigSignature(for source: MusicSource) -> String? {
        let dirs = source.scannedDirectories.filter { !$0.isEmpty }
        guard !dirs.isEmpty else { return nil }
        return "\(source.type.rawValue)#\(dirs.sorted().joined(separator: "|"))"
    }

}
