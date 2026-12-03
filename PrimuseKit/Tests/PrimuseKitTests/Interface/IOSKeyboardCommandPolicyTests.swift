import Foundation
import Testing
@testable import PrimuseKit

@Suite("iOS and iPadOS external keyboard commands")
struct IOSKeyboardCommandPolicyTests {
    @Test("Seek target clamps within track duration and ignores live or empty duration")
    func seekTargetClamping() {
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 30, duration: 200, delta: 10) == 40)
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 195, duration: 200, delta: 10) == 200)
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 4, duration: 200, delta: -10) == 0)
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 10, duration: 0, delta: 10) == nil)
    }

    @Test("Seek dispatch routes spoken word to skipSpokenWord and music to 10-second seek")
    func seekDispatchRouting() {
        #expect(IOSKeyboardCommandPolicy.seekDispatch(
            direction: .forward,
            hasCurrentSong: true,
            isLiveRadio: false,
            isSpokenWord: true,
            currentTime: 42,
            duration: 600
        ) == .skipSpokenWordForward)

        #expect(IOSKeyboardCommandPolicy.seekDispatch(
            direction: .backward,
            hasCurrentSong: true,
            isLiveRadio: false,
            isSpokenWord: true,
            currentTime: 42,
            duration: 600
        ) == .skipSpokenWordBackward)

        #expect(IOSKeyboardCommandPolicy.seekDispatch(
            direction: .forward,
            hasCurrentSong: true,
            isLiveRadio: false,
            isSpokenWord: false,
            currentTime: 42,
            duration: 200
        ) == .seekMusic(52))

        #expect(IOSKeyboardCommandPolicy.seekDispatch(
            direction: .backward,
            hasCurrentSong: true,
            isLiveRadio: false,
            isSpokenWord: false,
            currentTime: 4,
            duration: 200
        ) == .seekMusic(0))

        #expect(IOSKeyboardCommandPolicy.seekDispatch(
            direction: .forward,
            hasCurrentSong: true,
            isLiveRadio: true,
            isSpokenWord: true,
            currentTime: 42,
            duration: 600
        ) == .ignore)

        #expect(IOSKeyboardCommandPolicy.seekDispatch(
            direction: .forward,
            hasCurrentSong: false,
            isLiveRadio: false,
            isSpokenWord: false,
            currentTime: 0,
            duration: 200
        ) == .ignore)
    }

    @Test("Repeat mode cycles off -> all -> one -> off")
    func repeatModeCycling() {
        #expect(IOSKeyboardCommandPolicy.nextRepeatMode(from: .off) == .all)
        #expect(IOSKeyboardCommandPolicy.nextRepeatMode(from: .all) == .one)
        #expect(IOSKeyboardCommandPolicy.nextRepeatMode(from: .one) == .off)
    }

    @Test("App volume commands appear in HUD and adjust volume only when applicationVolumeEnabled is on")
    func appVolumeAvailabilityAndAdjustment() {
        #expect(!IOSKeyboardCommandPolicy.showsVolumeCommands(applicationVolumeEnabled: false))
        #expect(IOSKeyboardCommandPolicy.showsVolumeCommands(applicationVolumeEnabled: true))

        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.5, delta: 0.05, applicationVolumeEnabled: false
        ) == nil)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.5, delta: 0.05, applicationVolumeEnabled: true
        ) == 0.55)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.98, delta: 0.05, applicationVolumeEnabled: true
        ) == 1.0)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 1.0, delta: 0.05, applicationVolumeEnabled: true
        ) == nil)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.02, delta: -0.05, applicationVolumeEnabled: true
        ) == 0.0)
    }

    @Test("Search shortcut skips programmatic field activation when the search tab hosts the search field")
    func searchActivationGuard() {
        #expect(!IOSKeyboardCommandPolicy.shouldActivateSearchField(searchTabHostsSearchField: true))
        #expect(IOSKeyboardCommandPolicy.shouldActivateSearchField(searchTabHostsSearchField: false))
    }

    @Test("Queue shortcut never flips to true while another modal is presented")
    func queuePresentationGuard() {
        #expect(IOSKeyboardCommandPolicy.nextKeyboardQueuePresentation(
            isCurrentlyPresented: false,
            hasQueueContent: true,
            hasOtherPresentedModal: false
        ))
        #expect(!IOSKeyboardCommandPolicy.nextKeyboardQueuePresentation(
            isCurrentlyPresented: false,
            hasQueueContent: true,
            hasOtherPresentedModal: true
        ))
        #expect(!IOSKeyboardCommandPolicy.nextKeyboardQueuePresentation(
            isCurrentlyPresented: false,
            hasQueueContent: false,
            hasOtherPresentedModal: false
        ))
        #expect(!IOSKeyboardCommandPolicy.nextKeyboardQueuePresentation(
            isCurrentlyPresented: true,
            hasQueueContent: true,
            hasOtherPresentedModal: true
        ))
    }

    @Test("Like shortcut requires a non-live current item")
    func likeAvailability() {
        #expect(IOSKeyboardCommandPolicy.canToggleLike(hasCurrentSong: true, isLiveRadio: false))
        #expect(!IOSKeyboardCommandPolicy.canToggleLike(hasCurrentSong: false, isLiveRadio: false))
        #expect(!IOSKeyboardCommandPolicy.canToggleLike(hasCurrentSong: true, isLiveRadio: true))
    }

    @Test("Bare space shortcut yields while a text editor is active")
    func bareSpaceTextEditingGuard() {
        #expect(IOSKeyboardCommandPolicy.allowsBareSpaceShortcut(isEditingText: false))
        #expect(!IOSKeyboardCommandPolicy.allowsBareSpaceShortcut(isEditingText: true))
    }

    @Test("Repeat gate filters held repeats for toggles and navigation while allowing volume and seek repeats")
    func repeatGateBehavior() {
        var gate = IOSKeyboardRepeatGate()
        func perform(_ action: IOSKeyboardCommandAction, held: Bool) -> Bool {
            gate.shouldPerform(action, isHardwareKeyHeld: held)
        }

        #expect(perform(.playPause, held: true))
        #expect(!perform(.playPause, held: true))
        #expect(!perform(.playPause, held: true))

        #expect(perform(.toggleLike, held: true))
        #expect(!perform(.toggleLike, held: true))

        gate.noteNonModifierKeyReleased()
        #expect(perform(.playPause, held: true))
        #expect(perform(.toggleLike, held: true))

        #expect(perform(.volumeUp, held: true))
        #expect(perform(.volumeUp, held: true))
        #expect(perform(.seekForward, held: true))
        #expect(perform(.seekForward, held: true))

        gate.reset()
        #expect(perform(.navigateBack, held: false))
        #expect(perform(.navigateBack, held: false))
    }

    @Test("Navigation back only inspects the selected tab and ignores hidden tabs")
    func navigationPopRespectsSelectedTab() {
        let selectedRoot = IOSKeyboardNavigationNode<String>.navigation(id: "home", canPop: false)
        let hiddenPushed = IOSKeyboardNavigationNode<String>.navigation(id: "library", canPop: true)
        let tabBar = IOSKeyboardNavigationNode<String>.tabBar(
            selectedChild: selectedRoot,
            otherChildren: [hiddenPushed]
        )

        #expect(IOSKeyboardCommandPolicy.popTarget(in: tabBar) == .none)

        let selectedPushedTab = IOSKeyboardNavigationNode<String>.tabBar(
            selectedChild: hiddenPushed,
            otherChildren: [selectedRoot]
        )
        #expect(IOSKeyboardCommandPolicy.popTarget(in: selectedPushedTab) == .pop("library"))
    }

    @Test("Navigation back never falls through behind a presented sheet without its own poppable stack")
    func navigationPopRespectsPresentedSheets() {
        let plainSheet = IOSKeyboardNavigationNode<String>.container()
        let tabBehindSheet = IOSKeyboardNavigationNode<String>.tabBar(
            selectedChild: .navigation(id: "library", canPop: true),
            presented: plainSheet
        )
        #expect(IOSKeyboardCommandPolicy.popTarget(in: tabBehindSheet) == .blockedByModal)
        #expect(IOSKeyboardCommandPolicy.hasActiveModal(in: tabBehindSheet))
        #expect(IOSKeyboardCommandPolicy.modalDepth(in: tabBehindSheet) == 1)

        let navSheet = IOSKeyboardNavigationNode<String>.navigation(id: "sheetNav", canPop: true)
        let tabBehindNavSheet = IOSKeyboardNavigationNode<String>.tabBar(
            selectedChild: .navigation(id: "library", canPop: true),
            presented: navSheet
        )
        #expect(IOSKeyboardCommandPolicy.popTarget(in: tabBehindNavSheet) == .pop("sheetNav"))

        let stackedSheet = IOSKeyboardNavigationNode<String>.navigation(
            id: "sheetNav",
            canPop: true,
            presented: .container()
        )
        let tabBehindStackedSheets = IOSKeyboardNavigationNode<String>.tabBar(
            selectedChild: .navigation(id: "library", canPop: true),
            presented: stackedSheet
        )
        #expect(IOSKeyboardCommandPolicy.popTarget(in: tabBehindStackedSheets) == .blockedByModal)
        #expect(IOSKeyboardCommandPolicy.modalDepth(in: tabBehindStackedSheets) == 2)

        let childPresentingSheet = IOSKeyboardNavigationNode<String>.navigation(
            id: "detailNav",
            canPop: true,
            topChild: .container(presented: plainSheet)
        )
        #expect(IOSKeyboardCommandPolicy.popTarget(in: childPresentingSheet) == .blockedByModal)
        #expect(IOSKeyboardCommandPolicy.hasActiveModal(in: childPresentingSheet))
    }

    @Test("Navigation back inspects visible split columns and ignores hidden columns")
    func navigationPopRespectsVisibleSplitColumns() {
        let hiddenPrimary = IOSKeyboardNavigationNode<String>.navigation(id: "sidebar", canPop: true)
        let visibleSecondaryAtRoot = IOSKeyboardNavigationNode<String>.navigation(id: "detail", canPop: false)
        let splitSecondaryOnly = IOSKeyboardNavigationNode<String>.split(
            visibleChildren: [visibleSecondaryAtRoot],
            hiddenChildren: [hiddenPrimary]
        )
        #expect(IOSKeyboardCommandPolicy.popTarget(in: splitSecondaryOnly) == .none)

        let visibleSecondaryPushed = IOSKeyboardNavigationNode<String>.navigation(id: "detail", canPop: true)
        let splitExpanded = IOSKeyboardNavigationNode<String>.split(
            visibleChildren: [visibleSecondaryPushed, hiddenPrimary]
        )
        #expect(IOSKeyboardCommandPolicy.popTarget(in: splitExpanded) == .pop("detail"))
    }
}
