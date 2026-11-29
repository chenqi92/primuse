import Foundation

// MARK: - 回到前台时等曲库可用后执行续扫与目录拓扑检查

extension MusicLibrary {
    var isInUnloadedLaunchWindow: Bool {
        readiness == .preparing
    }

    func decideOnceUsableInTheLaunchWindow(_ decide: @escaping @MainActor () -> Void) {
        if !isUsable {
            onUsable(decide)
        } else {
            decide()
        }
    }

    func resumeScansOnSceneActivation(
        isStartupStateReady: @escaping @MainActor () -> Bool,
        whenStartupStateReady: @escaping @MainActor () async -> Void,
        hasResumableScanWork: @escaping @MainActor () -> Bool,
        resume: @escaping @MainActor () -> Void
    ) {
        decideOnceUsableInTheLaunchWindow {
            if !isStartupStateReady() {
                Task { @MainActor in
                    await whenStartupStateReady()
                    if hasResumableScanWork() { resume() }
                }
            } else if hasResumableScanWork() {
                resume()
            }
        }
    }

    func startFolderTopologyRebuildsOnSceneActivation(
        mayNeedRebuild: @escaping @MainActor () -> Bool,
        start: @escaping @MainActor () -> Void
    ) {
        decideOnceUsableInTheLaunchWindow {
            if mayNeedRebuild() { start() }
        }
    }
}
