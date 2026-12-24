import Foundation
import Testing
@testable import PrimuseKit

@Suite("Notice delivery")
struct NoticeDeliveryPolicyTests {
    private func draft(
        _ category: NoticeCategory,
        userInitiated: Bool = true,
        items: Int? = nil,
        title: String = "Scan Stopped",
        body: String = "NAS: sign in again"
    ) -> NoticeDraft {
        NoticeDraft(
            category: category, reason: "r", sourceID: "nas",
            title: title, subtitle: "Library", body: body,
            whatHappened: "", why: "", whatNext: "",
            isUserInitiated: userInitiated, itemCount: items
        )
    }

    private func route(
        _ draft: NoticeDraft,
        active: Bool = false,
        completionsOn: Bool = true,
        inApp: Bool = true
    ) -> NoticeDeliveryPolicy.Route {
        NoticeDeliveryPolicy.route(
            for: draft,
            context: .init(
                isApplicationActive: active,
                completionNotificationsEnabled: completionsOn,
                inAppNoticesEnabled: inApp
            )
        )
    }

    @Test("Blank text is never shown or recorded")
    func blankText() {
        #expect(route(draft(.scanNeedsSignIn, title: " ")) == .skip(.blankContent))
        #expect(route(draft(.iCloudStorageFull, body: "")) == .skip(.blankContent))
    }

    @Test("A completion the listener asked for sounds like any other alert")
    func completionAlerts() {
        for category in [NoticeCategory.scanCompleted, .tagReadingFinished, .tagRereadFinished, .scrapeMissingFinished, .rescrapeFinished] {
            #expect(route(draft(category, items: 120)) == .systemNotification(isPassive: false))
            #expect(route(draft(category, items: 120), active: true, inApp: false) == .recordOnly)
        }
        #expect(route(draft(.scanCompleted, items: 120), active: true) == .inAppBanner)
        #expect(route(draft(.tagReadingFinished, items: 120), active: true) == .inAppBanner)
    }

    @Test("In front, results the app already shows are only recorded")
    func completionsShownByTheApp() {
        for category in [NoticeCategory.tagRereadFinished, .scrapeMissingFinished, .rescrapeFinished] {
            #expect(route(draft(category, items: 120), active: true) == .recordOnly)
        }
    }

    @Test("Completions nobody asked for are neither shown nor recorded")
    func completionSkips() {
        #expect(route(draft(.scanCompleted, items: 120), completionsOn: false) == .skip(.completionNotificationsOff))
        #expect(route(draft(.scanCompleted, userInitiated: false, items: 120)) == .skip(.notRequestedByUser))
        #expect(route(draft(.tagReadingFinished, items: 3)) == .skip(.tooFewItems))
        #expect(route(draft(.scanCompleted, items: 4), active: true) == .skip(.tooFewItems))
    }

    @Test("Problems that need the listener alert when they started the work")
    func needsActionFromTheListener() {
        #expect(route(draft(.scanNeedsSignIn)) == .systemNotification(isPassive: false))
        #expect(route(draft(.scanFolderMissing)) == .systemNotification(isPassive: false))
        #expect(route(draft(.scanFolderMissing), active: true) == .inAppBanner)
        #expect(route(draft(.scanFolderMissing), active: true, inApp: false) == .recordOnly)
    }

    @Test("In front, a sign-in problem leaves the banner to the sign-in sheet")
    func signInInFront() {
        #expect(route(draft(.scanNeedsSignIn), active: true) == .recordOnly)
        #expect(route(draft(.scanNeedsSignIn, userInitiated: false), active: true) == .recordOnly)
    }

    @Test("Automatic scans that need the listener go quietly to Notification Center")
    func needsActionFromAutomaticScans() {
        #expect(route(draft(.scanNeedsSignIn, userInitiated: false)) == .systemNotification(isPassive: true))
        #expect(route(draft(.scanFolderMissing, userInitiated: false)) == .systemNotification(isPassive: true))
        #expect(route(draft(.scanFolderMissing, userInitiated: false), active: true) == .recordOnly)
        #expect(route(draft(.scanFolderMissing, userInitiated: false), completionsOn: false) == .systemNotification(isPassive: true))
    }

    @Test("Full iCloud storage alerts whoever started the sync")
    func iCloudStorageFull() {
        #expect(route(draft(.iCloudStorageFull, userInitiated: false)) == .systemNotification(isPassive: false))
        #expect(route(draft(.iCloudStorageFull, userInitiated: false), active: true) == .inAppBanner)
        #expect(route(draft(.iCloudStorageFull, userInitiated: false), completionsOn: false) == .systemNotification(isPassive: false))
    }

    @Test("A source deleted on another device is explained on the spot, and quietly in the background")
    func sourceRemovedElsewhere() {
        #expect(route(draft(.sourceRemovedElsewhere, userInitiated: false), active: true) == .inAppBanner)
        #expect(route(draft(.sourceRemovedElsewhere, userInitiated: false), active: true, inApp: false) == .recordOnly)
        #expect(route(draft(.sourceRemovedElsewhere, userInitiated: false)) == .systemNotification(isPassive: true))
        #expect(route(draft(.sourceRemovedElsewhere, userInitiated: false), completionsOn: false) == .systemNotification(isPassive: true))
        #expect(NoticeDeliveryPolicy.repeatInterval(for: draft(.sourceRemovedElsewhere)) == 5 * 60)
    }

    @Test("A failed scan is only recorded unless the listener is watching it")
    func failures() {
        #expect(route(draft(.scanFailed)) == .recordOnly)
        #expect(route(draft(.scanFailed, userInitiated: false)) == .recordOnly)
        #expect(route(draft(.scanFailed, userInitiated: false), active: true) == .recordOnly)
        #expect(route(draft(.scanFailed), active: true) == .inAppBanner)
        #expect(route(draft(.scanFailed), active: true, inApp: false) == .recordOnly)
    }

    @Test("A paused scan is only recorded")
    func paused() {
        #expect(route(draft(.scanPaused)) == .recordOnly)
        #expect(route(draft(.scanPaused), active: true) == .recordOnly)
    }

    @Test("Problems that need the listener repeat once a day, everything else after five minutes")
    func repeatIntervals() {
        #expect(NoticeDeliveryPolicy.repeatInterval(for: draft(.scanNeedsSignIn)) == 24 * 3600)
        #expect(NoticeDeliveryPolicy.repeatInterval(for: draft(.iCloudStorageFull)) == 24 * 3600)
        #expect(NoticeDeliveryPolicy.repeatInterval(for: draft(.scanCompleted)) == 5 * 60)
        #expect(NoticeDeliveryPolicy.repeatInterval(for: draft(.scanFailed)) == 5 * 60)
    }

    @Test("Log names")
    func logNames() {
        #expect(NoticeDeliveryPolicy.Route.systemNotification(isPassive: true).logName == "system(passive)")
        #expect(NoticeDeliveryPolicy.Route.systemNotification(isPassive: false).logName == "system")
        #expect(NoticeDeliveryPolicy.Route.inAppBanner.logName == "inApp")
        #expect(NoticeDeliveryPolicy.Route.recordOnly.logName == "record")
        #expect(NoticeDeliveryPolicy.Route.skip(.tooFewItems).logName == "skip:tooFewItems")
    }

    @Test("Every category belongs to one thread")
    func threads() {
        #expect(NoticeCategory.scanPaused.threadIdentifier == NoticeCategory.scanNeedsSignIn.threadIdentifier)
        #expect(NoticeCategory.tagReadingFinished.threadIdentifier != NoticeCategory.rescrapeFinished.threadIdentifier)
        #expect(NoticeCategory.tagRereadFinished.threadIdentifier == NoticeCategory.tagReadingFinished.threadIdentifier)
        #expect(Set(NoticeCategory.allCases.map(\.threadIdentifier)).count == 4)
    }
}
