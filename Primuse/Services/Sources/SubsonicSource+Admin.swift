import Foundation
import PrimuseKit

// MARK: - Navidrome 管理员(#148)

extension SubsonicSource {
    /// 先用缓存的会话,令牌过期(401)就重新登录一次再做;并发冷启动时合并成同一次 `/auth/login`。
    func withNavidromeAdmin<T>(
        _ body: (inout NavidromeAdmin.Session, URL, NavidromeAdmin.RequestDataLoader) async throws -> T
    ) async throws -> T {
        try await connect()
        guard !profile.usesAPIKey, serverType?.lowercased() == "navidrome" else { throw NavidromeAdmin.Failure.unavailable }
        let load: NavidromeAdmin.RequestDataLoader = { [session] request in
            try await TrustedHTTPTransport.data(for: request, session: session)
        }
        let hadCachedSession = navidromeAdminSession != nil
        for attempt in 0..<2 {
            var current: NavidromeAdmin.Session
            if attempt == 0, let cached = navidromeAdminSession {
                current = cached
            } else {
                current = try await deduplicatedNavidromeAdminLogin(load: load)
            }
            let usedToken = current.token
            do {
                let result = try await body(&current, baseURL, load)
                navidromeAdminSession = current
                return result
            } catch NavidromeAdmin.Failure.authenticationFailed where attempt == 0 && hadCachedSession {
                if navidromeAdminSession?.token == usedToken {
                    navidromeAdminSession = nil
                }
            }
        }
        throw NavidromeAdmin.Failure.authenticationFailed
    }

    private func deduplicatedNavidromeAdminLogin(
        load: @escaping NavidromeAdmin.RequestDataLoader
    ) async throws -> NavidromeAdmin.Session {
        if let existing = navidromeAdminLoginTask {
            return try await existing.value
        }
        let baseURL = self.baseURL
        let username = self.username
        let secret = self.secret
        let task = Task {
            try await NavidromeAdmin.login(
                baseURL: baseURL, username: username, password: secret, load: load
            )
        }
        navidromeAdminLoginTask = task
        defer {
            if navidromeAdminLoginTask == task {
                navidromeAdminLoginTask = nil
            }
        }
        let session = try await task.value
        if navidromeAdminLoginTask == task {
            navidromeAdminSession = session
        }
        return session
    }
}

extension SubsonicSource: ServerAdminConnector {
    private func mapNavidromeFailure<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let failure as NavidromeAdmin.Failure {
            switch failure {
            case .unavailable: throw ServerAdmin.Failure.unavailable
            case .notAdmin: throw ServerAdmin.Failure.notAdmin
            case .authenticationFailed: throw ServerAdmin.Failure.authenticationFailed
            case .accountMismatch: throw ServerAdmin.Failure.accountMismatch
            case .invalidResponse: throw ServerAdmin.Failure.invalidResponse
            case .rejected(_, let message):
                if message?.contains("unique") == true { throw ServerAdmin.Failure.duplicateName }
                throw ServerAdmin.Failure.rejected(message)
            }
        }
    }

    func serverAdminAccess() async throws -> ServerAdmin.Access? {
        do {
            return try await mapNavidromeFailure {
                try await withNavidromeAdmin { session, _, _ in
                    ServerAdmin.Access(
                        userID: session.userID, username: session.username, isAdmin: session.isAdmin,
                        editsDisplayName: true, editsEmail: true
                    )
                }
            }
        } catch ServerAdmin.Failure.unavailable {
            return nil
        }
    }

    func serverAdminUsers() async throws -> [ServerAdmin.User] {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                try await NavidromeAdmin.users(baseURL: url, session: &session, load: load).map { user in
                    ServerAdmin.User(
                        id: user.id, userName: user.userName,
                        displayName: user.name, email: user.email,
                        isAdmin: user.isAdmin,
                        lastSeenAt: user.lastAccessAt ?? user.lastLoginAt,
                        libraryIDs: user.libraries.map { $0.map { String($0.id) } }
                    )
                }
            }
        }
    }

    func serverAdminLibraries() async throws -> [ServerAdmin.Library]? {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                try await NavidromeAdmin.libraries(baseURL: url, session: &session, load: load)?.map {
                    ServerAdmin.Library(id: String($0.id), name: $0.name, songCount: $0.totalSongs)
                }
            }
        }
    }

    func createServerAdminUser(_ draft: ServerAdmin.Draft) async throws {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                let created = try await NavidromeAdmin.createUser(
                    NavidromeAdmin.NewUser(
                        userName: draft.userName,
                        name: draft.displayName.isEmpty ? draft.userName : draft.displayName,
                        email: draft.email, password: draft.password ?? "", isAdmin: draft.isAdmin
                    ),
                    baseURL: url, session: &session, load: load
                )
                // 管理员能看全部媒体库,不用分配。
                if let ids = draft.libraryIDs?.compactMap(Int.init), !draft.isAdmin {
                    try await NavidromeAdmin.setLibraries(ids, forUser: created.id, baseURL: url, session: &session, load: load)
                }
            }
        }
    }

    func updateServerAdminUser(id: String, _ draft: ServerAdmin.Draft) async throws {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                let user = NavidromeAdmin.User(
                    id: id, userName: draft.userName,
                    name: draft.displayName.isEmpty ? draft.userName : draft.displayName,
                    email: draft.email, isAdmin: draft.isAdmin
                )
                try await NavidromeAdmin.updateUser(user, newPassword: draft.password, baseURL: url, session: &session, load: load)
                if let ids = draft.libraryIDs?.compactMap(Int.init), !draft.isAdmin {
                    try await NavidromeAdmin.setLibraries(ids, forUser: id, baseURL: url, session: &session, load: load)
                }
            }
        }
    }

    func deleteServerAdminUser(id: String) async throws {
        try await mapNavidromeFailure {
            try await withNavidromeAdmin { session, url, load in
                try await NavidromeAdmin.deleteUser(id: id, baseURL: url, session: &session, load: load)
            }
        }
    }
}
