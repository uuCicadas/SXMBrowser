import AppKit
import CoreGraphics
import Foundation
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private func makeIsolatedSidebarDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "WaveM4bSidebarToolbarTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

private func makeTestAFMFile(filename: String) -> SXMMetadata {
    SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-m4b-test/\(filename)"),
        filename: filename,
        header: [:],
        recordedTime: nil,
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        pixels: (width: 112, height: 112),
        scanRange: (x: 4e-9, y: 4e-9),
        scanOffset: (x: 0, y: 0),
        scanAngle: 0,
        scanDir: "down",
        zControllerOn: false,
        channels: [
            SXMChannel(
                name: "OC_M1_Freq._Shift",
                unit: "Hz",
                directions: [.fwd, .bwd],
                kind: .afm
            ),
        ],
        defaultChannel: "OC_M1_Freq._Shift"
    )
}

// MARK: - U-05 Full-Height Native Sidebar Split Configuration

@MainActor
@Test
func splitViewEnablesFullHeightSidebarWithHiddenTitlebarSeparator() {
    let controller = NativeBrowserSplitController()
    _ = controller.view

    #expect(controller.splitViewItems.count == 3)
    let sidebarItem = controller.splitViewItems[0]
    let inspectorItem = controller.splitViewItems[2]
    #expect(sidebarItem.allowsFullHeightLayout == true)
    #expect(sidebarItem.titlebarSeparatorStyle == .none)
    #expect(inspectorItem.allowsFullHeightLayout == false)
}

// MARK: - U-01 & U-05 Native Sidebar List Selection & Zero Click-Induced Scroll

@MainActor
@Test
func sidebarListPointerSelectionPreservesScrollRevealRequestIDAcrossSingleMultiAndTagScopedClicks() throws {
    let iso = makeIsolatedSidebarDefaults()
    defer { iso.cleanup() }

    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    model.dataset.sortMode = .name
    model.dataset.sortAscending = true

    let f1 = makeTestSXM(filename: "01_alpha.sxm", modifiedOffset: 10)
    let f2 = makeTestSXM(filename: "02_beta.sxm", modifiedOffset: 20)
    let f3 = makeTestSXM(filename: "03_gamma.sxm", modifiedOffset: 30)
    let f4 = makeTestSXM(filename: "04_delta.sxm", modifiedOffset: 40)
    model.dataset.files = [f1, f2, f3, f4]

    let visibleIDs = [f1.id, f2.id, f3.id, f4.id]
    let initialRevealID = model.selectionController.scrollRevealRequestID

    // 1. Single pointer click selects f2 without requesting scroll reveal.
    SidebarListSelectionCoordinator.applyListSelection(
        [f2.id],
        visibleIDs: visibleIDs,
        to: model,
        trigger: .pointer
    )
    #expect(model.selectedID == f2.id)
    #expect(model.selectedIDs == [f2.id])
    #expect(model.selectionController.lastSelectionTrigger == .pointer)
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    // 2. Re-clicking already selected f2 keeps scrollRevealRequestID unchanged.
    SidebarListSelectionCoordinator.applyListSelection(
        [f2.id],
        visibleIDs: visibleIDs,
        to: model,
        trigger: .pointer
    )
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    // 3. Cmd-click adds f4 to selection without changing scrollRevealRequestID.
    SidebarListSelectionCoordinator.applyListSelection(
        [f2.id, f4.id],
        visibleIDs: visibleIDs,
        to: model,
        trigger: .pointer
    )
    #expect(model.selectedIDs == [f2.id, f4.id])
    #expect(model.selectedID == f4.id)
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    // 4. Shift-range selection selects f1...f3 without changing scrollRevealRequestID.
    SidebarListSelectionCoordinator.applyListSelection(
        [f1.id, f2.id, f3.id],
        visibleIDs: visibleIDs,
        to: model,
        trigger: .pointer
    )
    #expect(model.selectedIDs == [f1.id, f2.id, f3.id])
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    // 5. Cmd-click removes f3 while keeping remaining items and preserving scrollRevealRequestID.
    SidebarListSelectionCoordinator.applyListSelection(
        [f1.id, f2.id],
        visibleIDs: visibleIDs,
        to: model,
        trigger: .pointer
    )
    #expect(model.selectedIDs == [f1.id, f2.id])
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    // 6. Keyboard navigation DOES increment scrollRevealRequestID so offscreen targets reveal minimally.
    model.mode = .single
    model.moveSelectionForArrow(.down)
    let afterKeyboardRevealID = model.selectionController.scrollRevealRequestID
    #expect(afterKeyboardRevealID != initialRevealID)

    // 7. Tag-scoped List selection switches activeTagID and selects file without requesting scroll reveal.
    let folderURL = URL(fileURLWithPath: "/tmp/sxm-test")
    let canonicalFolderPath = try DatasetMetadataStore.standardizedFolderPath(for: folderURL)
    let tagA = try DatasetTagV1(
        name: "Tag A",
        sxmPathStrings: ["01_alpha.sxm", "02_beta.sxm"]
    )
    let tagB = try DatasetTagV1(
        name: "Tag B",
        sxmPathStrings: ["02_beta.sxm", "03_gamma.sxm"]
    )
    let pathIndex = try DatasetPathIndex(
        folderURL: folderURL,
        sxmFiles: [f1, f2, f3, f4],
        spectroscopyFiles: []
    )
    let record = try DatasetRecordV1(
        lastKnownPath: canonicalFolderPath,
        tags: [tagA, tagB],
        updatedAt: Date()
    )
    model.dataset.activeDatasetSession = try ActiveDatasetSession(
        sessionID: UUID(),
        datasetID: record.id,
        folderURL: folderURL,
        verifiedRecord: record,
        pathIndex: pathIndex
    )
    model.dataset.tags = [tagA, tagB]
    model.dataset.sidebarMode = .tag
    model.dataset.activeTagID = tagA.id

    SidebarListSelectionCoordinator.applyTagScopedListSelection(
        [TagScopedFileSelectionID(tagID: tagB.id, fileID: f3.id)],
        to: model,
        trigger: .pointer
    )
    #expect(model.activeTagID == tagB.id)
    #expect(model.selectedID == f3.id)
    #expect(model.selectedIDs == [f3.id])
    #expect(model.selectionController.lastSelectionTrigger == .pointer)
    #expect(model.selectionController.scrollRevealRequestID == afterKeyboardRevealID)
}

// MARK: - U-05 & U-14 Unified Sort Menu & Tag Hints / Color Dots

@Test
func unifiedSortMenuAndTagShortcutPresentationMatchSpec() {
    #expect(SidebarSortPresentation.buttonLabel(mode: .recordedTime, ascending: false) == "Recorded Date ↓")
    #expect(SidebarSortPresentation.buttonLabel(mode: .recordedTime, ascending: true) == "Recorded Date ↑")
    #expect(SidebarSortPresentation.buttonLabel(mode: .modifiedTime, ascending: false) == "Modified Date ↓")
    #expect(SidebarSortPresentation.buttonLabel(mode: .name, ascending: true) == "File Name ↑")

    #expect(SidebarSortPresentation.directionLabel(mode: .name, ascending: true) == "Ascending (A → Z)")
    #expect(SidebarSortPresentation.directionLabel(mode: .name, ascending: false) == "Descending (Z → A)")
    #expect(SidebarSortPresentation.directionLabel(mode: .recordedTime, ascending: false) == "Newest First (↓)")
    #expect(SidebarSortPresentation.directionLabel(mode: .recordedTime, ascending: true) == "Oldest First (↑)")

    for slot in 0..<9 {
        #expect(SidebarTagPresentation.shortcutHint(forSlot: slot) == "⌥\(slot + 1)")
    }
    #expect(SidebarTagPresentation.shortcutHint(forSlot: 9) == nil)
    #expect(SidebarTagPresentation.shortcutHint(forSlot: -1) == nil)

    // First 7 tag color dots use distinct WCAG-validated Okabe-Ito colors in both light and dark modes.
    let lightDots = (0..<7).map { SidebarTagPresentation.dotColor(forSlot: $0, colorScheme: .light) }
    let darkDots = (0..<7).map { SidebarTagPresentation.dotColor(forSlot: $0, colorScheme: .dark) }
    #expect(Set(lightDots).count == 7)
    #expect(Set(darkDots).count == 7)
}

// MARK: - U-04 Unified Toolbar Palette Menu, Scope Radio Options & sRGB Chip

@MainActor
@Test
func unifiedToolbarPaletteMenuSyncsScopeSelectionAndRendersSRGBSwatches() throws {
    let iso = makeIsolatedSidebarDefaults()
    defer { iso.cleanup() }

    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    let stmFile = makeTestSXM(filename: "stm_01.sxm")
    let afmFile = makeTestAFMFile(filename: "afm_01.sxm")
    model.dataset.files = [stmFile, afmFile]

    // With no file selected yet, active palette falls back to STM preview palette.
    #expect(ToolbarPalettePresentation.activePalette(for: model) == .duskViolet)
    #expect(
        ToolbarPalettePresentation.scopeOptionLabel(.currentImage, activeScope: model.paletteScope)
            == "◉ Current Image Only"
    )
    #expect(
        ToolbarPalettePresentation.scopeOptionLabel(.allSimilarChannels, activeScope: model.paletteScope)
            == "○ All Similar Channels"
    )

    // Selecting STM file shows its active palette; applying under `.currentImage` updates only selectedPalette.
    model.select(stmFile)
    let tokenBefore = model.thumbnails.invalidationToken(for: stmFile.id)
    model.viewer.applyPalette(.gwyddion)
    #expect(ToolbarPalettePresentation.activePalette(for: model) == .gwyddion)
    #expect(model.selectedPalette == .gwyddion)
    #expect(model.stmPreviewPalette == .duskViolet)
    #expect(model.thumbnails.invalidationToken(for: stmFile.id) == tokenBefore)

    // Toggling scope radio option to `.allSimilarChannels` syncs STM preview palette and updates radio glyph.
    model.viewer.setPaletteScope(.allSimilarChannels)
    #expect(model.paletteScope == .allSimilarChannels)
    #expect(model.stmPreviewPalette == .gwyddion)
    #expect(model.thumbnails.invalidationToken(for: stmFile.id) != tokenBefore)
    #expect(
        ToolbarPalettePresentation.scopeOptionLabel(.currentImage, activeScope: model.paletteScope)
            == "○ Current Image Only"
    )
    #expect(
        ToolbarPalettePresentation.scopeOptionLabel(.allSimilarChannels, activeScope: model.paletteScope)
            == "◉ All Similar Channels"
    )

    // Switching to AFM file displays AFM's palette and applies changes only to AFM preview palette.
    model.select(afmFile)
    #expect(ToolbarPalettePresentation.activePalette(for: model) == .gray)
    model.viewer.applyPalette(.coolwarm)
    #expect(ToolbarPalettePresentation.activePalette(for: model) == .coolwarm)
    #expect(model.selectedPalette == .coolwarm)
    #expect(model.afmPreviewPalette == .coolwarm)
    #expect(model.stmPreviewPalette == .gwyddion)

    // Every palette renders an explicit sRGB non-template 42x13 NSImage chip (84x26 backing pixels).
    for palette in PaletteName.allCases {
        let swatch = PaletteSwatchRenderer.image(for: palette)
        #expect(swatch.isTemplate == false)
        #expect(swatch.size == NSSize(width: 42, height: 13))
        let cgImage = try #require(swatch.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(cgImage.width == 84)
        #expect(cgImage.height == 26)
        #expect(cgImage.colorSpace?.name == CGColorSpace.sRGB)
    }
}

// MARK: - U-05 & Toolbar Watch Status Formatting

@Test
func watchStatusAndToolbarSummaryFormatAcrossAllStates() {
    // Sidebar status footer formatting across watch states and file counts.
    #expect(
        SidebarWatchStatusPresentation.summaryText(
            watchState: .watching,
            isLoading: false,
            hasFolder: true,
            fileCount: 9,
            fallbackStatus: "Ready"
        ) == "Watching · 9 files"
    )
    #expect(
        SidebarWatchStatusPresentation.dotTone(for: .watching) == .ok
    )

    #expect(
        SidebarWatchStatusPresentation.summaryText(
            watchState: .watching,
            isLoading: false,
            hasFolder: true,
            fileCount: 1,
            fallbackStatus: "Ready"
        ) == "Watching · 1 file"
    )

    #expect(
        SidebarWatchStatusPresentation.summaryText(
            watchState: .degraded,
            isLoading: false,
            hasFolder: true,
            fileCount: 3,
            fallbackStatus: "Ready"
        ) == "Watch degraded · 3 files"
    )
    #expect(
        SidebarWatchStatusPresentation.dotTone(for: .degraded) == .warn
    )

    #expect(
        SidebarWatchStatusPresentation.summaryText(
            watchState: .idle,
            isLoading: true,
            hasFolder: true,
            fileCount: 0,
            fallbackStatus: "Scanning folder..."
        ) == "Scanning…"
    )
    #expect(
        SidebarWatchStatusPresentation.dotTone(for: .idle) == .neutral
    )

    #expect(
        SidebarWatchStatusPresentation.summaryText(
            watchState: .idle,
            isLoading: false,
            hasFolder: false,
            fileCount: 0,
            fallbackStatus: "Choose a folder with .sxm files."
        ) == "Choose a folder with .sxm files."
    )

    // Leading toolbar item folder title & subtitle formatting.
    let folder = URL(fileURLWithPath: "/Users/example/Au111-runs")
    #expect(ToolbarPresentation.folderTitle(folder: nil) == "SXM Browser")
    #expect(ToolbarPresentation.folderTitle(folder: folder) == "Au111-runs")

    #expect(
        ToolbarPresentation.folderSubtitle(
            folder: nil,
            loadState: .idle,
            watchState: .idle,
            sxmCount: 0,
            datCount: 0
        ) == "No folder open"
    )
    #expect(
        ToolbarPresentation.folderSubtitle(
            folder: folder,
            loadState: .loading,
            watchState: .idle,
            sxmCount: 0,
            datCount: 0
        ) == "Scanning folder…"
    )
    #expect(
        ToolbarPresentation.folderSubtitle(
            folder: folder,
            loadState: .failed(message: "Permission denied"),
            watchState: .idle,
            sxmCount: 0,
            datCount: 0
        ) == "Folder unavailable"
    )
    #expect(
        ToolbarPresentation.folderSubtitle(
            folder: folder,
            loadState: .ready,
            watchState: .watching,
            sxmCount: 9,
            datCount: 18
        ) == "9 SXM · 18 DAT · Watching"
    )
    #expect(
        ToolbarPresentation.folderSubtitle(
            folder: folder,
            loadState: .ready,
            watchState: .degraded,
            sxmCount: 9,
            datCount: 18
        ) == "9 SXM · 18 DAT · Watch paused"
    )
    #expect(
        ToolbarPresentation.folderSubtitle(
            folder: folder,
            loadState: .ready,
            watchState: .idle,
            sxmCount: 9,
            datCount: 18
        ) == "9 SXM · 18 DAT · Ready"
    )
}

@MainActor
@Test
func hostedWorkspaceLaysOutSidebarBannersAndTogglesZoomToolbarItemBetweenGridAndSingle() async throws {
    let iso = makeIsolatedSidebarDefaults()
    defer { iso.cleanup() }

    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    model.dataset.markExternalOpenReceived(isFileURL: false)
    let folderURL = URL(fileURLWithPath: "/tmp/sxm-test")
    let canonicalFolderPath = try DatasetMetadataStore.standardizedFolderPath(for: folderURL)
    let f1 = makeTestSXM(filename: "hosted_01.sxm", modifiedOffset: 10)
    let f2 = makeTestAFMFile(filename: "hosted_02.sxm")
    let afmURL = URL(fileURLWithPath: "/tmp/sxm-test/hosted_02.sxm")
    let afmFile = SXMMetadata(
        id: f2.id,
        path: afmURL,
        filename: f2.filename,
        header: f2.header,
        recordedTime: f2.recordedTime,
        modifiedTime: f2.modifiedTime,
        pixels: f2.pixels,
        scanRange: f2.scanRange,
        scanOffset: f2.scanOffset,
        scanAngle: f2.scanAngle,
        scanDir: f2.scanDir,
        zControllerOn: f2.zControllerOn,
        channels: f2.channels,
        defaultChannel: f2.defaultChannel
    )
    let tag1 = try DatasetTagV1(name: "Good", sxmPathStrings: ["hosted_01.sxm"])
    let pathIndex = try DatasetPathIndex(
        folderURL: folderURL,
        sxmFiles: [f1, afmFile],
        spectroscopyFiles: []
    )
    let record = try DatasetRecordV1(
        lastKnownPath: canonicalFolderPath,
        tags: [tag1],
        updatedAt: Date()
    )
    model.dataset.folder = folderURL
    model.dataset.files = [f1, afmFile]
    model.dataset.activeDatasetSession = try ActiveDatasetSession(
        sessionID: UUID(),
        datasetID: record.id,
        folderURL: folderURL,
        verifiedRecord: record,
        pathIndex: pathIndex
    )
    model.dataset.tags = [tag1]
    model.dataset.expandedTagIDs = [tag1.id]
    model.dataset.datasetLoadState = .ready
    model.dataset.watchState = .watching
    model.dataset.presentBanner(
        title: "Notice",
        message: "Translucent banner check",
        severity: .warning
    )
    model.select(f1, trigger: .pointer)
    model.setMode(.grid)
    #expect(!BrowserToolbar.showsZoomControls(for: model.mode))

    let host = NSHostingController(rootView: ContentView(model: model))
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    let savedSidebarVisible = UserDefaults.standard.object(forKey: BrowserDefaults.sidebarVisible)
    let savedInspectorVisible = UserDefaults.standard.object(forKey: BrowserDefaults.inspectorVisible)
    window.toolbarStyle = .unifiedCompact
    window.contentViewController = host
    defer {
        model.tearDownWindowResources()
        window.contentViewController = nil
        window.orderOut(nil)
        window.close()
        if let savedSidebarVisible {
            UserDefaults.standard.set(savedSidebarVisible, forKey: BrowserDefaults.sidebarVisible)
        } else {
            UserDefaults.standard.removeObject(forKey: BrowserDefaults.sidebarVisible)
        }
        if let savedInspectorVisible {
            UserDefaults.standard.set(savedInspectorVisible, forKey: BrowserDefaults.inspectorVisible)
        } else {
            UserDefaults.standard.removeObject(forKey: BrowserDefaults.inspectorVisible)
        }
    }

    host.view.layoutSubtreeIfNeeded()
    if !model.isSidebarVisible {
        model.toggleSidebar()
        host.view.layoutSubtreeIfNeeded()
        try await settleMainLoop {
            model.actualSidebarVisible
                && (window.toolbar?.items.contains(where: { $0.itemIdentifier == BrowserToolbar.ItemID.sidebarOpen }) ?? false)
        }
    }

    let toolbar = try #require(window.toolbar)
    #expect(toolbar.identifier == BrowserToolbar.identifier)
    #expect(toolbar.identifier == "SXM Browser.MainToolbar.v3_1")
    #expect(window.titleVisibility == .hidden)
    #expect(window.toolbarStyle == .unifiedCompact)
    #expect(toolbar.allowsUserCustomization)
    #expect(toolbar.autosavesConfiguration)

    let gridIDs = toolbar.items.map(\.itemIdentifier)
    #expect(!gridIDs.contains(NSToolbarItem.Identifier("stm-palette")))
    #expect(!gridIDs.contains(BrowserToolbar.ItemID.imageZoom))
    #expect(!gridIDs.contains(.inspectorTrackingSeparator))

    let toggleIndex = try #require(gridIDs.firstIndex(of: .toggleSidebar))
    let openIndex = try #require(gridIDs.firstIndex(of: BrowserToolbar.ItemID.sidebarOpen))
    let separatorIndex = try #require(gridIDs.firstIndex(of: .sidebarTrackingSeparator))
    #expect(toggleIndex < separatorIndex)
    #expect(openIndex < separatorIndex)
    #expect(toggleIndex < openIndex)

    for expectedID in [
        BrowserToolbar.ItemID.folderSummary,
        BrowserToolbar.ItemID.viewMode,
        BrowserToolbar.ItemID.previousFile,
        BrowserToolbar.ItemID.nextFile,
        BrowserToolbar.ItemID.palette,
        BrowserToolbar.ItemID.exportPNG,
        BrowserToolbar.ItemID.browserActions,
        BrowserToolbar.ItemID.inspector,
    ] {
        let index = try #require(gridIDs.firstIndex(of: expectedID))
        #expect(index > separatorIndex)
    }

    model.setMode(.single)
    #expect(BrowserToolbar.showsZoomControls(for: model.mode))
    host.view.layoutSubtreeIfNeeded()
    let singleIDs = toolbar.items.map(\.itemIdentifier)
    #expect(singleIDs.contains(BrowserToolbar.ItemID.imageZoom))

    let splitController = try #require(findSplitController(in: host.view))
    splitController.toggleSidebar(nil)
    host.view.layoutSubtreeIfNeeded()
    try await settleMainLoop {
        !model.actualSidebarVisible
            && !toolbar.items.contains(where: { $0.itemIdentifier == BrowserToolbar.ItemID.sidebarOpen })
    }
    let collapsedIDs = toolbar.items.map(\.itemIdentifier)
    let collapsedToggleIndex = try #require(collapsedIDs.firstIndex(of: .toggleSidebar))
    let collapsedSeparatorIndex = try #require(collapsedIDs.firstIndex(of: .sidebarTrackingSeparator))
    #expect(!model.actualSidebarVisible)
    #expect(collapsedToggleIndex < collapsedSeparatorIndex)
    #expect(!collapsedIDs.contains(BrowserToolbar.ItemID.sidebarOpen))

    splitController.toggleSidebar(nil)
    host.view.layoutSubtreeIfNeeded()
    try await settleMainLoop {
        model.actualSidebarVisible
            && toolbar.items.contains(where: { $0.itemIdentifier == BrowserToolbar.ItemID.sidebarOpen })
    }
    let reopenedIDs = toolbar.items.map(\.itemIdentifier)
    #expect(model.actualSidebarVisible)
    #expect(reopenedIDs.contains(BrowserToolbar.ItemID.sidebarOpen))

    model.setSidebarMode(.tag)
    host.view.layoutSubtreeIfNeeded()
    #expect(model.sidebarMode == .tag)
}

@MainActor
private func findSplitController(in view: NSView) -> NativeBrowserSplitController? {
    if let split = view.nextResponder as? NativeBrowserSplitController {
        return split
    }
    for subview in view.subviews {
        if let found = findSplitController(in: subview) {
            return found
        }
    }
    return nil
}

@MainActor
private func settleMainLoop(until condition: () -> Bool) async throws {
    for _ in 0..<50 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
@Test
func splitControllerToggleActionsAndToolbarValidationRouteThroughCallbacks() {
    let splitController = NativeBrowserSplitController()
    _ = splitController.view

    var sidebarToggleCount = 0
    var inspectorToggleCount = 0
    splitController.update(
        sidebar: AnyView(EmptyView()),
        content: AnyView(EmptyView()),
        inspector: AnyView(EmptyView()),
        wantsSidebar: true,
        wantsInspector: true,
        sidebarWidth: AppModel.defaultSidebarWidth,
        inspectorWidth: AppModel.defaultInspectorWidth,
        sidebarRequest: nil,
        inspectorRequest: nil,
        onVisibilityChanged: { _, _ in },
        onUserSidebarChange: { _ in },
        onUserInspectorChange: { _ in },
        onWidthsChanged: { _, _ in },
        onLayoutInteractionChanged: { _ in },
        onToggleSidebarRequested: { sidebarToggleCount += 1 },
        onToggleInspectorRequested: { inspectorToggleCount += 1 }
    )

    splitController.toggleSidebar(nil)
    splitController.toggleInspector(nil)
    #expect(sidebarToggleCount == 1)
    #expect(inspectorToggleCount == 1)

    let toggleItem = NSToolbarItem(itemIdentifier: .toggleSidebar)
    toggleItem.action = #selector(NativeBrowserSplitController.toggleSidebar(_:))
    #expect(splitController.validateUserInterfaceItem(toggleItem))

    let inspectorItem = NSToolbarItem(itemIdentifier: BrowserToolbar.ItemID.inspector)
    inspectorItem.action = #selector(NativeBrowserSplitController.toggleInspector(_:))
    #expect(splitController.validateUserInterfaceItem(inspectorItem))
}

