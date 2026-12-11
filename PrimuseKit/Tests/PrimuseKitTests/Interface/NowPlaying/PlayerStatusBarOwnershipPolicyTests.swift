import Testing
@testable import PrimuseKit

@Suite("Player status bar ownership")
struct PlayerStatusBarOwnershipPolicyTests {
    @Test("A plain open player leaves the status bar to the page underneath")
    func plainPlayerDefersToUnderlyingContent() {
        #expect(PlayerStatusBarOwnershipPolicy.visibilityOwner(
            isPlayerShowing: true, playerHidesStatusBar: false, hasUnderlyingContent: true
        ) == .underlyingContent)
        #expect(PlayerStatusBarOwnershipPolicy.styleOwner(
            isPlayerShowing: true, playerHidesStatusBar: false, playerDeclaresStyle: false, hasUnderlyingContent: true
        ) == .underlyingContent)
    }

    @Test("A collapsed resident player never owns the status bar")
    func dormantPlayerDefersEvenWithStalePreferences() {
        #expect(PlayerStatusBarOwnershipPolicy.visibilityOwner(
            isPlayerShowing: false, playerHidesStatusBar: true, hasUnderlyingContent: true
        ) == .underlyingContent)
        #expect(PlayerStatusBarOwnershipPolicy.styleOwner(
            isPlayerShowing: false, playerHidesStatusBar: true, playerDeclaresStyle: true, hasUnderlyingContent: true
        ) == .underlyingContent)
    }

    @Test("Full-screen effects and music videos still hide the status bar")
    func hidingPlayerKeepsBothDecisions() {
        #expect(PlayerStatusBarOwnershipPolicy.visibilityOwner(
            isPlayerShowing: true, playerHidesStatusBar: true, hasUnderlyingContent: true
        ) == .player)
        #expect(PlayerStatusBarOwnershipPolicy.styleOwner(
            isPlayerShowing: true, playerHidesStatusBar: true, playerDeclaresStyle: false, hasUnderlyingContent: true
        ) == .player)
    }

    @Test("A player with its own text color keeps the style but not visibility")
    func declaredStyleStaysWithPlayer() {
        #expect(PlayerStatusBarOwnershipPolicy.styleOwner(
            isPlayerShowing: true, playerHidesStatusBar: false, playerDeclaresStyle: true, hasUnderlyingContent: true
        ) == .player)
        #expect(PlayerStatusBarOwnershipPolicy.visibilityOwner(
            isPlayerShowing: true, playerHidesStatusBar: false, hasUnderlyingContent: true
        ) == .underlyingContent)
    }

    @Test("Without a page underneath the player answers for itself")
    func noUnderlyingContentKeepsPlayer() {
        #expect(PlayerStatusBarOwnershipPolicy.visibilityOwner(
            isPlayerShowing: false, playerHidesStatusBar: false, hasUnderlyingContent: false
        ) == .player)
        #expect(PlayerStatusBarOwnershipPolicy.styleOwner(
            isPlayerShowing: true, playerHidesStatusBar: false, playerDeclaresStyle: false, hasUnderlyingContent: false
        ) == .player)
    }

    @Test("Before iOS 26 a plain expand or collapse does not ask the system again")
    func plainShowAndDormantSkipTheRefreshBeforeIOS26() {
        // 展开、收起前后:没有藏状态栏、没有定字色,两样都还是听下层的。
        func owners(showing: Bool, hides: Bool = false, declares: Bool = false) -> (PlayerStatusBarOwnershipPolicy.Owner, PlayerStatusBarOwnershipPolicy.Owner) {
            (PlayerStatusBarOwnershipPolicy.visibilityOwner(isPlayerShowing: showing, playerHidesStatusBar: hides, hasUnderlyingContent: true),
             PlayerStatusBarOwnershipPolicy.styleOwner(isPlayerShowing: showing, playerHidesStatusBar: hides,
                                                       playerDeclaresStyle: declares, hasUnderlyingContent: true))
        }
        func refresh(from before: (PlayerStatusBarOwnershipPolicy.Owner, PlayerStatusBarOwnershipPolicy.Owner),
                     to after: (PlayerStatusBarOwnershipPolicy.Owner, PlayerStatusBarOwnershipPolicy.Owner),
                     lightChanged: Bool = false, iOS26: Bool = false) -> Bool {
            PlayerStatusBarOwnershipPolicy.needsAppearanceRefresh(
                lightContentChanged: lightChanged, visibilityOwnerChanged: before.0 != after.0,
                styleOwnerChanged: before.1 != after.1, refreshesOnEveryChange: iOS26
            )
        }
        #expect(refresh(from: owners(showing: false), to: owners(showing: true)) == false)
        #expect(refresh(from: owners(showing: true), to: owners(showing: false)) == false)
        // iOS 26 起照旧每次都问。
        #expect(refresh(from: owners(showing: false), to: owners(showing: true), iOS26: true))
        // 「播放页始终深色」而系统浅色:白字要换上、换回。
        #expect(refresh(from: owners(showing: false), to: owners(showing: true, declares: true), lightChanged: true))
        // 全屏效果、MV 要藏状态栏,或者播放页自己定了字色:归属换了就要问。
        #expect(refresh(from: owners(showing: false, hides: true), to: owners(showing: true, hides: true)))
        #expect(refresh(from: owners(showing: true, declares: true), to: owners(showing: false, declares: true)))
    }
}

@Suite("Player overlay coverage policy")
struct PlayerOverlayCoveragePolicyTests {
    @Test("Dormant overlay leaves touches, interactivity, and underlying pages untouched")
    func dormantOverlayIsCompletelyPassive() {
        #expect(!PlayerOverlayCoveragePolicy.blocksUnderlyingTouches(
            isStaging: false, isVisible: false, isDismissing: false
        ))
        #expect(!PlayerOverlayCoveragePolicy.isSurfaceInteractive(
            isVisible: false, isDismissing: false
        ))
        #expect(!PlayerOverlayCoveragePolicy.coversUnderlyingContent(
            isPresented: false, isVisible: false, isSurfaceLive: false, isDismissing: false
        ))
    }

    @Test("Staging and entrance absorb stray touches without marking the underlying page covered")
    func stagingAndEntranceDoNotMutateUnderlyingCoverageEarly() {
        #expect(PlayerOverlayCoveragePolicy.blocksUnderlyingTouches(
            isStaging: true, isVisible: false, isDismissing: false
        ))
        #expect(!PlayerOverlayCoveragePolicy.isSurfaceInteractive(
            isVisible: false, isDismissing: false
        ))
        #expect(!PlayerOverlayCoveragePolicy.coversUnderlyingContent(
            isPresented: true, isVisible: false, isSurfaceLive: false, isDismissing: false
        ))

        #expect(PlayerOverlayCoveragePolicy.blocksUnderlyingTouches(
            isStaging: false, isVisible: true, isDismissing: false
        ))
        #expect(PlayerOverlayCoveragePolicy.isSurfaceInteractive(
            isVisible: true, isDismissing: false
        ))
        #expect(!PlayerOverlayCoveragePolicy.coversUnderlyingContent(
            isPresented: true, isVisible: true, isSurfaceLive: false, isDismissing: false
        ))
    }

    @Test("Only a settled full-screen player marks underlying content covered and releases immediately on dismissal")
    func settledCoverageAndImmediateDismissalRelease() {
        #expect(PlayerOverlayCoveragePolicy.coversUnderlyingContent(
            isPresented: true, isVisible: true, isSurfaceLive: true, isDismissing: false
        ))

        #expect(!PlayerOverlayCoveragePolicy.blocksUnderlyingTouches(
            isStaging: false, isVisible: true, isDismissing: true
        ))
        #expect(!PlayerOverlayCoveragePolicy.isSurfaceInteractive(
            isVisible: true, isDismissing: true
        ))
        #expect(!PlayerOverlayCoveragePolicy.coversUnderlyingContent(
            isPresented: true, isVisible: true, isSurfaceLive: true, isDismissing: true
        ))
    }
}

