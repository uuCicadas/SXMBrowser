import Foundation
import Testing
@testable import SXMBrowserAppCore

@Test
func noticePresentationReplacesEachSurfaceIndependently() {
    var presentation = NoticePresentationState()
    let banner = UserNotice(
        title: "Could not open folder",
        message: "Permission denied",
        severity: .error,
        actions: [.retryFolder]
    )
    let toast = UserNotice(
        title: "Export complete",
        message: "image.png",
        severity: .success
    )

    presentation.presentBanner(banner)
    presentation.presentToast(toast)

    #expect(presentation.banner == banner)
    #expect(presentation.toast == toast)
}

@Test
func staleDismissalCannotClearAReplacementBanner() {
    var presentation = NoticePresentationState()
    let first = UserNotice(
        title: "First",
        message: "First failure",
        severity: .error,
        category: "folder"
    )
    let replacement = UserNotice(
        title: "Replacement",
        message: "New failure",
        severity: .warning,
        category: "folder"
    )

    presentation.presentBanner(first)
    presentation.presentBanner(replacement)

    let dismissedStaleBanner = presentation.dismissBanner(id: first.id)
    #expect(!dismissedStaleBanner)
    #expect(presentation.banner == replacement)
    #expect(presentation.bannerQueue == [replacement])
    let dismissedCurrentBanner = presentation.dismissBanner(
        id: replacement.id
    )
    #expect(dismissedCurrentBanner)
    #expect(presentation.banner == nil)
    #expect(presentation.bannerQueue.isEmpty)
}

@Test
func noticeSeverityRanksErrorHighestAndSuccessLowest() {
    #expect(NoticeSeverity.error > .warning)
    #expect(NoticeSeverity.warning > .information)
    #expect(NoticeSeverity.information > .success)
    let sorted = [
        NoticeSeverity.success,
        .error,
        .information,
        .warning,
    ].sorted(by: >)
    #expect(sorted == [.error, .warning, .information, .success])
}

@Test
func lowerSeverityBannerDoesNotOverwriteHigherSeverityAndDismissAdvancesQueue() {
    var presentation = NoticePresentationState()
    let error = UserNotice(
        title: "Render failed",
        message: "Corrupt payload",
        severity: .error,
        actions: [.retryRender]
    )
    let warning = UserNotice(
        title: "Partial scan",
        message: "1 file skipped",
        severity: .warning,
        actions: [.showScanIssues]
    )
    let info = UserNotice(
        title: "Watcher paused",
        message: "Waiting for permissions",
        severity: .information
    )
    let success = UserNotice(
        title: "Recovered",
        message: "Metadata rebuilt",
        severity: .success
    )

    presentation.presentBanner(warning)
    presentation.presentBanner(success)
    presentation.presentBanner(error)
    presentation.presentBanner(info)

    #expect(presentation.banner == error)
    #expect(presentation.bannerQueue == [error, warning, info, success])

    let dismissedError = presentation.dismissBanner(id: error.id)
    #expect(dismissedError)
    #expect(presentation.banner == warning)
    #expect(presentation.bannerQueue == [warning, info, success])

    let dismissedInfo = presentation.dismissBanner(id: info.id)
    #expect(dismissedInfo)
    #expect(presentation.banner == warning)
    #expect(presentation.bannerQueue == [warning, success])

    let dismissedWarning = presentation.dismissBanner(id: warning.id)
    #expect(dismissedWarning)
    #expect(presentation.banner == success)

    let dismissedSuccess = presentation.dismissBanner(id: success.id)
    #expect(dismissedSuccess)
    #expect(presentation.banner == nil)
    #expect(presentation.bannerQueue.isEmpty)
}

@Test
func bannerQueueDeduplicatesByCategoryAndTitleFallback() {
    var presentation = NoticePresentationState()
    let oldRenderWarning = UserNotice(
        title: "Slow render",
        message: "First frame slow",
        severity: .warning,
        category: "render"
    )
    let metadataWarning = UserNotice(
        title: "Metadata warning",
        message: "Salvaged 1 entry",
        severity: .warning
    )
    let escalatedRenderError = UserNotice(
        title: "Image could not be rendered",
        message: "Second frame failed",
        severity: .error,
        category: "render"
    )
    let updatedMetadataWarning = UserNotice(
        title: "Metadata warning",
        message: "Salvaged 2 entries",
        severity: .warning
    )
    let distinctCategorizedWarning = UserNotice(
        title: "Metadata warning",
        message: "Separate category",
        severity: .warning,
        category: "transfer"
    )

    presentation.presentBanner(oldRenderWarning)
    presentation.presentBanner(metadataWarning)
    presentation.presentBanner(escalatedRenderError)
    presentation.presentBanner(updatedMetadataWarning)
    presentation.presentBanner(distinctCategorizedWarning)

    #expect(
        presentation.bannerQueue == [
            escalatedRenderError,
            updatedMetadataWarning,
            distinctCategorizedWarning,
        ]
    )
    let dismissedOldRenderWarning = presentation.dismissBanner(
        id: oldRenderWarning.id
    )
    let dismissedOldMetadataWarning = presentation.dismissBanner(
        id: metadataWarning.id
    )
    #expect(!dismissedOldRenderWarning)
    #expect(!dismissedOldMetadataWarning)
    #expect(
        UserNotice(
            title: "Blank category",
            message: "Message",
            severity: .information,
            category: "   "
        ).category == nil
    )
}

@Test
func undoLastDeletionActionHasExpectedRawValue() {
    #expect(NoticeAction.undoLastDeletion.rawValue == "undoLastDeletion")
    let notice = UserNotice(
        title: "Moved to Trash",
        message: "2 files",
        severity: .success,
        actions: [.undoLastDeletion]
    )
    #expect(notice.actions == [.undoLastDeletion])
}

@Test
func staleToastTimerCannotClearANewerToast() {
    var presentation = NoticePresentationState()
    let first = UserNotice(
        title: "First",
        message: "Old success",
        severity: .success
    )
    let replacement = UserNotice(
        title: "Replacement",
        message: "New success",
        severity: .success
    )

    presentation.presentToast(first)
    presentation.presentToast(replacement)

    let dismissedStaleToast = presentation.dismissToast(id: first.id)
    #expect(!dismissedStaleToast)
    #expect(presentation.toast == replacement)
    let dismissedCurrentToast = presentation.dismissToast(
        id: replacement.id
    )
    #expect(dismissedCurrentToast)
    #expect(presentation.toast == nil)
}

@Test
func clearingOneNoticeSurfacePreservesTheOther() {
    let banner = UserNotice(
        title: "Warning",
        message: "Skipped one file",
        severity: .warning,
        actions: [.showScanIssues]
    )
    let toast = UserNotice(
        title: "Saved",
        message: "Metadata exported",
        severity: .success
    )
    var presentation = NoticePresentationState(
        banner: banner,
        toast: toast
    )

    presentation.clearBanner()
    #expect(presentation.banner == nil)
    #expect(presentation.toast == toast)

    presentation.clearToast()
    #expect(presentation.toast == nil)
}

@Test
func noticeActionsRemainOrderedAndDeduplicatableByCallers() {
    let notice = UserNotice(
        title: "Render failed",
        message: "Truncated payload",
        severity: .error,
        actions: [.retryRender, .showInFinder]
    )

    #expect(notice.actions == [.retryRender, .showInFinder])
    #expect(Set(notice.actions).count == 2)
}
