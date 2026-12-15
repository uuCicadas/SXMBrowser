import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import UniformTypeIdentifiers

private struct FocusedAppModelKey: FocusedValueKey {
    typealias Value = AppModel
}

private struct FocusedMenuCommandStateKey: FocusedValueKey {
    typealias Value = MenuCommandState
}

public extension FocusedValues {
    var appModel: AppModel? {
        get { self[FocusedAppModelKey.self] }
        set { self[FocusedAppModelKey.self] = newValue }
    }

    var menuCommandState: MenuCommandState? {
        get { self[FocusedMenuCommandStateKey.self] }
        set { self[FocusedMenuCommandStateKey.self] = newValue }
    }
}

public struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @SceneStorage("browser.mode") private var storedBrowserModeRawValue = BrowserMode.grid.rawValue
    @Bindable var model: AppModel
    private let appDelegate: AppTerminationDelegate?
    @State private var isDropTargeted = false
    @FocusState private var isFilenameSearchFocused: Bool

    public init(model: AppModel, appDelegate: AppTerminationDelegate? = nil) {
        self.model = model
        self.appDelegate = appDelegate
    }

    internal static func initialBrowserMode(
        storedSceneModeRawValue: String,
        hasExplicitFileURL: Bool
    ) -> BrowserMode? {
        guard !hasExplicitFileURL else { return nil }
        return BrowserMode(rawValue: storedSceneModeRawValue)
    }

    public var body: some View {
        workspaceContent
            .background {
                WindowAccessor(
                    model: model,
                    mode: model.mode,
                    actualSidebarVisible: model.actualSidebarVisible,
                    onWindowChange: { window in
                        model.bindHostWindow(window)
                    },
                    onFirstResponderChange: { responder in
                        model.updateFirstResponder(responder)
                    },
                    onWindowWillClose: {
                        model.tearDownWindowResources()
                        appDelegate?.detach(model: model)
                    }
                )
            }
            .overlay { dropTargetOverlay }
            .browserMotion(.feedback, value: isDropTargeted)
            .overlay(alignment: .bottom) { toastOverlay }
            .browserMotion(.disclosure, value: model.noticePresentation.toast)
            .frame(minWidth: 680, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
            .navigationTitle(model.selectedFile?.filename ?? "SXM Browser")
            .focusedSceneValue(\.appModel, model)
            .focusedSceneValue(\.menuCommandState, model.menuCommandState)
            .focusedValue(\.appModel, model)
            .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted) { providers in
                handleFileDrop(providers)
            }
            .sheet(
                isPresented: Binding(
                    get: { model.metadataImportWorkflow != nil },
                    set: { isPresented in
                        if !isPresented {
                            model.dismissMetadataImport()
                        }
                    }
                )
            ) {
                MetadataImportPreviewSheet(model: model)
            }
            .onAppear {
                appDelegate?.attach(model: model)
                if let restoredMode = Self.initialBrowserMode(
                    storedSceneModeRawValue: storedBrowserModeRawValue,
                    hasExplicitFileURL: model.dataset.didReceiveExplicitFileOpen
                ) {
                    model.setMode(restoredMode)
                }
                model.openStartupFolder()
            }
            .onChange(of: model.mode) { _, newMode in
                storedBrowserModeRawValue = newMode.rawValue
            }
            .onChange(of: model.selectedID) { _, _ in
                model.refreshQuickLookIfVisible()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSWindow.willStartLiveResizeNotification
                )
            ) { notification in
                guard model.matchesHostWindowNotification(notification) else { return }
                model.setViewportResizing(true)
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSWindow.didEndLiveResizeNotification
                )
            ) { notification in
                guard model.matchesHostWindowNotification(notification) else { return }
                model.setViewportResizing(false)
            }
            .onChange(
                of: model.filenameSearchFocusRequestID
            ) { _, requestID in
                guard requestID != nil else { return }
                DispatchQueue.main.async {
                    isFilenameSearchFocused = true
                }
            }
            .onChange(
                of: model.filenameSearchBlurRequestID
            ) { _, requestID in
                guard requestID != nil else { return }
                isFilenameSearchFocused = false
                let targetWindow = model.hostWindow ?? NSApp.keyWindow
                if AppModel.isTextInputResponder(targetWindow?.firstResponder) {
                    targetWindow?.makeFirstResponder(nil)
                }
            }
    }

    @ViewBuilder
    private var workspaceContent: some View {
        NativeBrowserSplitView(
            sidebarVisible: $model.isSidebarVisible,
            inspectorVisible: $model.isInspectorVisible,
            sidebarWidth: $model.sidebarWidth,
            inspectorWidth: $model.inspectorWidth,
            sidebarVisibilityRequestID: model.sidebarVisibilityRequestID,
            inspectorVisibilityRequestID: model.inspectorVisibilityRequestID,
            onVisibilityChanged: { sidebar, inspector in
                model.updatePaneVisibility(sidebar: sidebar, inspector: inspector)
            },
            onWidthsChanged: model.saveLayoutWidths,
            onLayoutInteractionChanged: { interacting in
                model.setSplitLayoutInteracting(interacting)
            },
            onToggleSidebarRequested: {
                model.toggleSidebar()
            },
            onToggleInspectorRequested: {
                model.toggleInspector()
            }
        ) {
            SidebarView(model: model, filenameSearchFocus: $isFilenameSearchFocused)
        } content: {
            MainImageView(model: model)
        } inspector: {
            InspectorView(model: model)
        }
    }

    @ViewBuilder
    private var dropTargetOverlay: some View {
        if isDropTargeted {
            ZStack {
                AppTheme.Radius.shape(AppTheme.Radius.card)
                    .fill(Color.accentColor.opacity(AppTheme.Opacity.subtleTint))
                    .overlay(
                        AppTheme.Radius.shape(AppTheme.Radius.card)
                            .stroke(
                                Color.accentColor.opacity(AppTheme.Opacity.emphasis),
                                lineWidth: 2.5
                            )
                    )
                    .padding(AppTheme.Spacing.sm)

                VStack(spacing: AppTheme.Spacing.sm) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Drop Folder or SXM File to Open")
                        .font(AppTheme.Typography.emptyTitle)
                        .foregroundStyle(AppTheme.textPrimary)
                }
                .padding(.horizontal, AppTheme.Spacing.lg)
                .padding(.vertical, AppTheme.Spacing.md)
                .background(.regularMaterial, in: AppTheme.Radius.shape(AppTheme.Radius.card))
                .overlay(
                    AppTheme.Radius.shape(AppTheme.Radius.card)
                        .stroke(
                            Color.accentColor.opacity(AppTheme.Opacity.borderMuted),
                            lineWidth: 1
                        )
                )
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = model.noticePresentation.toast {
            UserNoticeToast(
                notice: toast,
                onAction: { action in
                    model.performNoticeAction(action)
                    model.dismissNoticeToast(id: toast.id)
                },
                onDismiss: {
                    model.dismissNoticeToast(id: toast.id)
                }
            )
            .padding(.horizontal, AppTheme.Spacing.lg)
            .padding(.bottom, AppTheme.Spacing.lg)
            .transition(BrowserMotion.reveal(from: .bottom, reduceMotion: reduceMotion))
            .zIndex(10)
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard model.canOpenFolder else {
            return false
        }
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else {
                url = item as? URL
            }

            if let url {
                Task { @MainActor in
                    model.openDroppedURL(url)
                }
            }
        }
        return true
    }
}

private struct UserNoticeToast: View {
    let notice: UserNotice
    let onAction: (NoticeAction) -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: AppTheme.Spacing.sm) {
            Image(systemName: notice.severity.symbolName)
                .foregroundStyle(notice.severity.statusColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title)
                    .font(AppTheme.Typography.body.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Text(notice.message)
                    .font(AppTheme.Typography.meta)
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
            }

            ForEach(notice.actions, id: \.self) { action in
                Button(action.label) {
                    onAction(action)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(action.helpText)
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(AppTheme.Typography.meta.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help("Dismiss notification")
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.horizontal, AppTheme.Spacing.md)
        .padding(.vertical, AppTheme.Spacing.sm)
        .background(.regularMaterial)
        .clipShape(AppTheme.Radius.shape(AppTheme.Radius.card))
        .overlay(
            AppTheme.Radius.shape(AppTheme.Radius.card)
                .stroke(AppTheme.borderSubtle, lineWidth: 1)
        )
        .shadow(color: .black.opacity(AppTheme.Opacity.elevatedShadow), radius: 10, y: 3)
        .accessibilityElement(children: .contain)
    }
}

extension NoticeSeverity {
    var symbolName: String {
        switch self {
        case .information: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    var statusColor: Color {
        switch self {
        case .information: AppTheme.statusInfo
        case .success: AppTheme.statusOk
        case .warning: AppTheme.statusWarn
        case .error: AppTheme.statusError
        }
    }

    var bannerTintColor: Color {
        switch self {
        case .information: AppTheme.statusInfoBackground
        case .success: AppTheme.statusOkBackground
        case .warning: AppTheme.statusWarnBackground
        case .error: AppTheme.statusErrorBackground
        }
    }
}

extension NoticeAction {
    var label: String {
        switch self {
        case .retryFolder, .retryRender:
            "Retry"
        case .showInFinder:
            "Show in Finder"
        case .showScanIssues, .showMetadataDetails:
            "Details"
        case .revealCorruptBackup:
            "Reveal Backup"
        case .undoLastDeletion:
            "Undo"
        }
    }

    var helpText: String {
        switch self {
        case .retryFolder:
            "Scan the current folder again"
        case .retryRender:
            "Render the selected file again"
        case .showInFinder:
            "Reveal the selected file in Finder"
        case .showScanIssues:
            "Review skipped or partially read files"
        case .showMetadataDetails:
            "Review metadata issues"
        case .revealCorruptBackup:
            "Reveal the backed-up corrupt metadata file in Finder"
        case .undoLastDeletion:
            "Undo the last file deletion and restore metadata"
        }
    }
}

private struct WindowAccessor: NSViewRepresentable {
    let model: AppModel
    let mode: BrowserMode
    let actualSidebarVisible: Bool
    let onWindowChange: @MainActor (NSWindow?) -> Void
    let onFirstResponderChange: @MainActor (NSResponder?) -> Void
    let onWindowWillClose: @MainActor () -> Void

    @MainActor
    final class Coordinator {
        let toolbarController: BrowserToolbarController

        init(model: AppModel) {
            self.toolbarController = BrowserToolbarController(model: model)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> WindowAccessorView {
        let view = WindowAccessorView()
        let toolbarController = context.coordinator.toolbarController
        view.onImmediateWindowAttach = { [weak toolbarController] window in
            toolbarController?.attach(to: window)
        }
        view.onImmediateWindowDetach = { [weak toolbarController] in
            toolbarController?.detach()
        }
        view.onWindowChange = onWindowChange
        view.onFirstResponderChange = onFirstResponderChange
        view.onWindowWillClose = { [weak toolbarController] in
            toolbarController?.detach()
            onWindowWillClose()
        }
        return view
    }

    func updateNSView(_ nsView: WindowAccessorView, context: Context) {
        let toolbarController = context.coordinator.toolbarController
        nsView.onImmediateWindowAttach = { [weak toolbarController] window in
            toolbarController?.attach(to: window)
        }
        nsView.onImmediateWindowDetach = { [weak toolbarController] in
            toolbarController?.detach()
        }
        nsView.onWindowChange = onWindowChange
        nsView.onFirstResponderChange = onFirstResponderChange
        nsView.onWindowWillClose = { [weak toolbarController] in
            toolbarController?.detach()
            onWindowWillClose()
        }
        if let window = nsView.window {
            toolbarController.attach(to: window)
        }
        toolbarController.sync()
    }

    static func dismantleNSView(_ nsView: WindowAccessorView, coordinator: Coordinator) {
        nsView.stopObserving()
        coordinator.toolbarController.detach()
    }
}

@MainActor
private final class WindowAccessorView: NSView {
    var onImmediateWindowAttach: (@MainActor (NSWindow) -> Void)?
    var onImmediateWindowDetach: (@MainActor () -> Void)?
    var onWindowChange: (@MainActor (NSWindow?) -> Void)?
    var onFirstResponderChange: (@MainActor (NSResponder?) -> Void)?
    var onWindowWillClose: (@MainActor () -> Void)?

    nonisolated(unsafe) private var responderObservation: NSKeyValueObservation?
    nonisolated(unsafe) private var closeObserver: NSObjectProtocol?

    deinit {
        responderObservation?.invalidate()
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObserving()
        guard let currentWindow = window else {
            onImmediateWindowDetach?()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window == nil else { return }
                self.onWindowChange?(nil)
            }
            return
        }

        onImmediateWindowAttach?(currentWindow)

        DispatchQueue.main.async { [weak self, weak currentWindow] in
            guard let self, let currentWindow, self.window === currentWindow else { return }
            self.onWindowChange?(currentWindow)
        }

        responderObservation = currentWindow.observe(
            \.firstResponder,
            options: [.initial, .new]
        ) { [weak self] observedWindow, _ in
            Task { @MainActor [weak self, weak observedWindow] in
                guard let self, let observedWindow, self.window === observedWindow else { return }
                self.onFirstResponderChange?(observedWindow.firstResponder)
            }
        }

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: currentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onWindowWillClose?()
            }
        }
    }

    func stopObserving() {
        responderObservation?.invalidate()
        responderObservation = nil
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
    }
}


