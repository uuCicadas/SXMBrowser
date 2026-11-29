import AppKit
import Foundation
import QuickLookUI
import SXMBrowserAppCore
import SXMBrowserCore

private final class QuickLookPreviewItem: NSObject, QLPreviewItem, @unchecked Sendable {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        self.previewItemURL = url
        self.previewItemTitle = title
        super.init()
    }
}

/// Manages the shared `QLPreviewPanel` lifecycle, rendering temporary lossless
/// PNG files for `.sxm` scans and deleting temporary files on close.
@MainActor
public final class QuickLookCoordinator: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public static let shared = QuickLookCoordinator()

    private weak var activeModel: AppModel?
    private var currentItem: QuickLookPreviewItem?
    private var loadTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    public var isPanelVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    internal var canAcceptPreviewPanelControl: Bool {
        activeModel != nil || currentItem != nil
    }

    @discardableResult
    public func togglePreview(for model: AppModel) -> Bool {
        guard !model.hasActiveTextInputFocus else { return false }
        if isPanelVisible {
            QLPreviewPanel.shared().orderOut(nil)
            return true
        }
        guard hasPreviewTarget(in: model) else { return false }
        presentPreview(for: model)
        return true
    }

    public func refreshIfVisible(for model: AppModel) {
        guard activeModel === model, isPanelVisible else { return }
        guard hasPreviewTarget(in: model) else {
            QLPreviewPanel.shared().orderOut(nil)
            return
        }
        presentPreview(for: model)
    }

    public func tearDownIfActive(for model: AppModel) {
        guard activeModel === model else { return }
        loadTask?.cancel()
        loadTask = nil
        if isPanelVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
        model.viewer.cleanupQuickLookTempFiles()
        currentItem = nil
        activeModel = nil
    }

    internal func beginControl(_ panel: QLPreviewPanel?) {
        panel?.dataSource = self
        panel?.delegate = self
    }

    internal func endControl(_ panel: QLPreviewPanel?) {
        loadTask?.cancel()
        loadTask = nil
        panel?.dataSource = nil
        panel?.delegate = nil
        currentItem = nil
        activeModel?.viewer.cleanupQuickLookTempFiles()
        activeModel = nil
    }

    private func hasPreviewTarget(in model: AppModel) -> Bool {
        if model.selectedFile != nil { return true }
        return selectedUnassociatedSpectrum(in: model) != nil
    }

    private func selectedUnassociatedSpectrum(in model: AppModel) -> SpectroscopyFile? {
        guard model.selectedFile == nil,
              model.sidebarSelectedSpectrumIDs.count == 1,
              let spectrumID = model.sidebarSelectedSpectrumIDs.first else {
            return nil
        }
        return model.spectra.first { $0.id == spectrumID }
    }

    private func presentPreview(for model: AppModel) {
        loadTask?.cancel()
        loadTask = nil
        if activeModel !== model {
            activeModel?.viewer.cleanupQuickLookTempFiles()
        }
        activeModel = model

        if let file = model.selectedFile {
            if let immediateURL = try? model.viewer.writeQuickLookPNGFromRenderedFrame(for: file) {
                currentItem = QuickLookPreviewItem(url: immediateURL, title: file.filename)
                showOrReloadPanel()
                return
            }
            let expectedID = file.id
            loadTask = Task { @MainActor [weak self, weak model] in
                guard let self, let model else { return }
                do {
                    let pngURL = try await model.viewer.prepareQuickLookPNGURL(for: file)
                    guard !Task.isCancelled,
                          self.activeModel === model,
                          model.selectedID == expectedID else {
                        return
                    }
                    self.currentItem = QuickLookPreviewItem(url: pngURL, title: file.filename)
                    self.showOrReloadPanel()
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.activeModel === model else { return }
                    model.dataset.presentToast(
                        title: "Quick Look unavailable",
                        message: error.localizedDescription,
                        severity: .warning
                    )
                }
            }
            return
        }

        if let spectrum = selectedUnassociatedSpectrum(in: model) {
            currentItem = QuickLookPreviewItem(url: spectrum.path, title: spectrum.filename)
            showOrReloadPanel()
        }
    }

    private func showOrReloadPanel() {
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.updateController()
        if panel.dataSource !== self {
            panel.dataSource = self
            panel.delegate = self
        }
        if !panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        }
        panel.reloadData()
    }

    private func handlePreviewPanelKeyDown(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        isRepeat: Bool
    ) -> Bool {
        guard let model = activeModel,
              let command = BrowserKeyboardRouting.command(
                  forMacVirtualKeyCode: keyCode,
                  hasCommandModifiers: !modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  isShiftPressed: modifierFlags.contains(.shift),
                  interactiveControlHasFocus: false,
                  isRepeat: isRepeat
              ) else {
            return false
        }
        switch command {
        case .move(let direction, let extendingSelection, let isRepeat):
            model.moveSelectionForArrow(
                direction,
                extendingSelection: extendingSelection,
                isRepeat: isRepeat
            )
            return true
        case .jumpToStart:
            model.jumpToBoundary(start: true)
            return true
        case .jumpToEnd:
            model.jumpToBoundary(start: false)
            return true
        case .pageUp:
            model.stepPage(forward: false)
            return true
        case .pageDown:
            model.stepPage(forward: true)
            return true
        case .quickLook:
            QLPreviewPanel.shared().orderOut(nil)
            return true
        case .openSelection, .showGrid:
            return false
        }
    }

    nonisolated public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated {
            currentItem == nil ? 0 : 1
        }
    }

    nonisolated public func previewPanel(
        _ panel: QLPreviewPanel!,
        previewItemAt index: Int
    ) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            currentItem
        }
    }

    nonisolated public func previewPanel(
        _ panel: QLPreviewPanel!,
        handle event: NSEvent!
    ) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let keyCode = event.keyCode
        let modifierFlags = event.modifierFlags
        let isRepeat = event.isARepeat
        return MainActor.assumeIsolated {
            handlePreviewPanelKeyDown(
                keyCode: keyCode,
                modifierFlags: modifierFlags,
                isRepeat: isRepeat
            )
        }
    }
}

/// Coordinates application termination, Finder/Dock external URL opens (including cold-start
/// buffering before the first window attaches), responder-chain Select All, and Quick Look control.
@MainActor
public final class AppTerminationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private struct WeakModelEntry {
        weak var model: AppModel?
    }

    public private(set) var pendingOpenURLs: [URL] = []
    public var openNewWindowHandler: (() -> Void)?

    private var attachedModels: [WeakModelEntry] = []
    private var recentlyDispatchedPaths: [String: Date] = [:]

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        receiveOpenURLs(urls)
    }

    public func attach(model: AppModel) {
        pruneAttachedModels()
        if !attachedModels.contains(where: { $0.model === model }) {
            attachedModels.append(WeakModelEntry(model: model))
        }
        if !pendingOpenURLs.isEmpty {
            drainPendingOpenURLs(into: model)
        }
    }

    public func detach(model: AppModel) {
        attachedModels.removeAll { $0.model == nil || $0.model === model }
    }

    public func activeModel() -> AppModel? {
        pruneAttachedModels()
        if let keyWindow = NSApp?.keyWindow,
           let match = attachedModels.last(where: { $0.model?.hostWindow === keyWindow })?.model {
            return match
        }
        if let mainWindow = NSApp?.mainWindow,
           let match = attachedModels.last(where: { $0.model?.hostWindow === mainWindow })?.model {
            return match
        }
        return attachedModels.last?.model
    }

    public func receiveOpenURLs(_ urls: [URL]) {
        let normalized = Self.normalizedUniqueFileURLs(urls)
        guard !normalized.isEmpty else { return }
        recordRecentDispatch(for: normalized)

        guard let targetModel = activeModel() else {
            appendPendingURLs(normalized)
            return
        }

        let split = Self.splitByFirstFolder(normalized)
        if let primaryURL = Self.preferredOpenURL(in: split.firstBatch) {
            targetModel.openExternalURL(primaryURL)
            targetModel.hostWindow?.makeKeyAndOrderFront(nil)
        }
        if !split.remaining.isEmpty, let openNewWindowHandler {
            appendPendingURLs(split.remaining)
            openNewWindowHandler()
        }
    }

    public func handleSwiftUIOpenURL(_ url: URL, for model: AppModel) {
        guard url.isFileURL else { return }
        let standardized = url.standardizedFileURL
        if let lastDispatched = recentlyDispatchedPaths[standardized.path],
           Date().timeIntervalSince(lastDispatched) < 1.0 {
            return
        }
        recordRecentDispatch(for: [standardized])
        model.openExternalURL(standardized)
    }

    @objc public func selectAll(_ sender: Any?) {
        activeModel()?.selectAll()
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(selectAll(_:)) {
            guard let model = activeModel(), !model.hasActiveTextInputFocus else {
                return false
            }
            return !model.visibleFiles.isEmpty
        }
        return true
    }

    override nonisolated public func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated {
            QuickLookCoordinator.shared.canAcceptPreviewPanelControl
        }
    }

    override nonisolated public func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookCoordinator.shared.beginControl(panel)
        }
    }

    override nonisolated public func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookCoordinator.shared.endControl(panel)
        }
    }

    private func drainPendingOpenURLs(into model: AppModel) {
        let queued = pendingOpenURLs
        pendingOpenURLs.removeAll()
        let split = Self.splitByFirstFolder(queued)
        if let primaryURL = Self.preferredOpenURL(in: split.firstBatch) {
            model.openExternalURL(primaryURL)
        }
        if !split.remaining.isEmpty, let openNewWindowHandler {
            appendPendingURLs(split.remaining)
            openNewWindowHandler()
        }
    }

    private func appendPendingURLs(_ urls: [URL]) {
        var existingPaths = Set(pendingOpenURLs.map(\.standardizedFileURL.path))
        for url in urls {
            let standardized = url.standardizedFileURL
            if existingPaths.insert(standardized.path).inserted {
                pendingOpenURLs.append(standardized)
            }
        }
    }

    private func recordRecentDispatch(for urls: [URL]) {
        let now = Date()
        recentlyDispatchedPaths = recentlyDispatchedPaths.filter {
            now.timeIntervalSince($0.value) < 5.0
        }
        for url in urls {
            recentlyDispatchedPaths[url.standardizedFileURL.path] = now
        }
    }

    private func pruneAttachedModels() {
        attachedModels.removeAll { $0.model == nil }
    }

    private static func normalizedUniqueFileURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        for url in urls where url.isFileURL {
            let standardized = url.standardizedFileURL
            if seen.insert(standardized.path).inserted {
                result.append(standardized)
            }
        }
        return result
    }

    private static func splitByFirstFolder(
        _ urls: [URL]
    ) -> (firstBatch: [URL], remaining: [URL]) {
        guard let first = urls.first else {
            return ([], [])
        }
        let targetFolder = folderURL(for: first)
        var firstBatch: [URL] = []
        var remaining: [URL] = []
        for url in urls {
            if folderURL(for: url) == targetFolder {
                firstBatch.append(url)
            } else {
                remaining.append(url)
            }
        }
        return (firstBatch, remaining)
    }

    private static func folderURL(for url: URL) -> URL {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return url.standardizedFileURL
        }
        if ["sxm", "dat"].contains(url.pathExtension.lowercased()) {
            return url.deletingLastPathComponent().standardizedFileURL
        }
        return url.standardizedFileURL
    }

    private static func preferredOpenURL(in batch: [URL]) -> URL? {
        batch.first(where: {
            ["sxm", "dat"].contains($0.pathExtension.lowercased())
        }) ?? batch.first
    }
}
