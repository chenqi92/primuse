#if os(tvOS)
@preconcurrency import Intents

enum TVSiriAuthorizationRuntime {
    /// Unsigned simulator builds lack the Siri entitlement, and
    /// `INPreferences` raises an Objective-C exception without it.
    static var status: INSiriAuthorizationStatus {
        #if targetEnvironment(simulator)
        .restricted
        #else
        INPreferences.siriAuthorizationStatus()
        #endif
    }

    static var isAuthorized: Bool { status == .authorized }

    static func request(_ completion: @escaping @MainActor (INSiriAuthorizationStatus) -> Void) {
        #if targetEnvironment(simulator)
        Task { @MainActor in completion(.restricted) }
        #else
        INPreferences.requestSiriAuthorization { status in
            Task { @MainActor in completion(status) }
        }
        #endif
    }

    /// Station, book and podcast names reach Siri only with permission. Ask
    /// once, the first time a station is played on this TV; the settings page
    /// asks on demand.
    @MainActor
    static func requestOnceFromPlayback(_ completion: @escaping @MainActor (INSiriAuthorizationStatus) -> Void) {
        guard status == .notDetermined else { return }
        let key = "tv.siri.authorizationRequestedFromPlayback"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        request(completion)
    }
}
#endif
