import AppKit
import SXMBrowserAppCore
import SXMBrowserNativeUI
import SwiftUI

private struct WindowRootView: View {
    @Environment(\.openWindow) private var openWindow
    let appDelegate: AppTerminationDelegate
    @State private var model = AppModel()

    var body: some View {
        ContentView(model: model, appDelegate: appDelegate)
            .onAppear {
                appDelegate.openNewWindowHandler = { [openWindow] in
                    openWindow(id: "browser")
                }
                appDelegate.attach(model: model)
            }
            .onDisappear {
                model.tearDownWindowResources()
                appDelegate.detach(model: model)
            }
            .onOpenURL { url in
                appDelegate.handleSwiftUIOpenURL(url, for: model)
            }
    }
}

@main
struct SXMBrowserNativeApp: App {
    @NSApplicationDelegateAdaptor(AppTerminationDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(id: "browser") {
            WindowRootView(appDelegate: appDelegate)
        }
        .handlesExternalEvents(matching: [])
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            ToolbarCommands()
            BrowserCommands(appDelegate: appDelegate)
        }
    }
}

private struct BrowserCommands: Commands {
    let appDelegate: AppTerminationDelegate
    @FocusedValue(\.appModel) private var focusedModel
    @FocusedValue(\.menuCommandState) private var focusedMenuState

    private var activeModel: AppModel? {
        focusedModel ?? appDelegate.activeModel()
    }

    private var menuState: MenuCommandState {
        focusedMenuState ?? activeModel?.menuCommandState ?? MenuCommandState()
    }

    private var isTextInputFocused: Bool {
        activeModel?.hasActiveTextInputFocus ?? false
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Folder…") {
                activeModel?.chooseFolder()
            }
            .keyboardShortcut("o")
            .disabled(!menuState.canOpenFolder || activeModel == nil)

            openRecentMenu

            Divider()

            Button("Refresh") {
                activeModel?.refreshCurrentFolder()
            }
            .keyboardShortcut("r", modifiers: [.command])
            .disabled(!(activeModel?.dataset.canRefreshCurrentFolder ?? false))

            Button("Show in Finder") {
                activeModel?.revealSelectedFilesInFinder()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!menuState.hasSelection)

            Button("Quick Look") {
                _ = activeModel?.toggleQuickLookPreview()
            }
            .disabled(!menuState.hasSelection || isTextInputFocused)
        }

        CommandGroup(replacing: .importExport) {
            Button("Export PNG…") {
                activeModel?.exportPNG()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!menuState.hasSelectedImage)

            Divider()

            Button("Export Metadata…") {
                activeModel?.exportMetadata()
            }
            .disabled(!menuState.canExportMetadata)

            Button("Import Metadata…") {
                activeModel?.importMetadata()
            }
            .disabled(!menuState.canImportMetadata)
        }

        CommandGroup(after: .pasteboard) {
            Button("Copy Image") {
                _ = activeModel?.copySelectedImageFromCommand()
            }
            .keyboardShortcut("c", modifiers: [.command])
            .disabled(!menuState.hasSelectedImage || isTextInputFocused)

            Button("Move Selected SXM Files to Trash…") {
                activeModel?.deleteSelectedFilesFromCommand()
            }
            .keyboardShortcut(.delete, modifiers: [.command])
            .disabled(!menuState.canDeleteSelection || isTextInputFocused)

            Divider()

            Button("Find Files…") {
                activeModel?.requestFilenameSearchFocus()
            }
            .keyboardShortcut("f", modifiers: [.command])
            .disabled(activeModel == nil)
        }

        CommandGroup(before: .toolbar) {
            Toggle(
                "Grid",
                isOn: Binding(
                    get: { menuState.mode == .grid },
                    set: { isOn in
                        if isOn { activeModel?.setMode(.grid) }
                    }
                )
            )
            .keyboardShortcut("1", modifiers: [.command])
            .disabled(activeModel == nil)

            Toggle(
                "Single Image",
                isOn: Binding(
                    get: { menuState.mode == .single },
                    set: { isOn in
                        if isOn { activeModel?.setMode(.single) }
                    }
                )
            )
            .keyboardShortcut("2", modifiers: [.command])
            .disabled(activeModel == nil)

            Divider()

            Button("Previous File") {
                activeModel?.stepSelection(-1)
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(!menuState.canStepBackward)

            Button("Next File") {
                activeModel?.stepSelection(1)
            }
            .keyboardShortcut("]", modifiers: [.command])
            .disabled(!menuState.canStepForward)

            Divider()

            imageZoomMenu

            Toggle(
                "Lock Color Scale Across Files",
                isOn: Binding(
                    get: { menuState.isScaleLockedAcrossFiles },
                    set: { activeModel?.viewer.setScaleLockedAcrossFiles($0) }
                )
            )
            .keyboardShortcut("l", modifiers: [.command])
            .disabled(activeModel == nil)

            Picker(
                "Grid Density",
                selection: Binding(
                    get: { activeModel?.gridDensity ?? .comfortable },
                    set: { activeModel?.gridDensity = $0 }
                )
            ) {
                Text("Compact").tag(GridDensity.compact)
                Text("Comfortable").tag(GridDensity.comfortable)
                Text("Large").tag(GridDensity.large)
            }
            .disabled(menuState.mode != .grid || activeModel == nil)

            Button(
                menuState.showsGridSpectroscopyCards
                    ? "Hide Spectrum Cards in Grid"
                    : "Show Spectrum Cards in Grid"
            ) {
                activeModel?.toggleGridSpectroscopyCards()
            }
            .disabled(menuState.mode != .grid || !menuState.hasSpectra)

            Divider()
        }

        CommandGroup(replacing: .sidebar) {
            Button(menuState.actualSidebarVisible ? "Hide File List" : "Show File List") {
                activeModel?.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(activeModel == nil)

            Button(menuState.actualInspectorVisible ? "Hide Inspector" : "Show Inspector") {
                activeModel?.toggleInspector()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(activeModel == nil)

            Divider()

            Button("Reset Layout") {
                activeModel?.resetLayout()
            }
            .keyboardShortcut("0", modifiers: [.command, .option])
            .disabled(activeModel == nil)
        }

        CommandMenu("Tags") {
            let tags = activeModel?.tags ?? []
            ForEach(0..<9, id: \.self) { slot in
                let title = tags.indices.contains(slot)
                    ? "Toggle “\(tags[slot].name)”"
                    : "Tag Slot \(slot + 1)"
                Button(title) {
                    activeModel?.toggleTagFromCommand(atSlot: slot)
                }
                .keyboardShortcut(
                    KeyEquivalent(Character("\(slot + 1)")),
                    modifiers: [.option]
                )
                .disabled(!menuState.hasSelection || isTextInputFocused)
            }
        }
    }

    private var openRecentMenu: some View {
        Menu("Open Recent") {
            let recents = activeModel?.dataset.recentFolderURLs ?? []
            if recents.isEmpty {
                Text("No Recent Folders")
            } else {
                ForEach(recents, id: \.self) { url in
                    Button(recentFolderMenuTitle(for: url, allURLs: recents)) {
                        activeModel?.openFolder(url)
                    }
                    .disabled(!menuState.canOpenFolder)
                }
                Divider()
                Button("Clear Menu") {
                    activeModel?.dataset.clearRecentFolders()
                }
            }
        }
    }

    private func recentFolderMenuTitle(for url: URL, allURLs: [URL]) -> String {
        let name = url.lastPathComponent
        let hasDuplicateName = allURLs.count { $0.lastPathComponent == name } > 1
        guard hasDuplicateName else { return name }
        let parent = url.deletingLastPathComponent().lastPathComponent
        return parent.isEmpty ? url.path : "\(name) — \(parent)"
    }

    private var imageZoomMenu: some View {
        Menu("Image Zoom") {
            Button("Fit Image to Window") {
                activeModel?.fitViewer()
            }
            .keyboardShortcut("9", modifiers: [.command])
            .disabled(!menuState.canAdjustViewerTransform)

            Button("Actual Size (100%)") {
                activeModel?.showViewerActualSize()
            }
            .keyboardShortcut("0", modifiers: [.command])
            .disabled(!menuState.canAdjustViewerTransform)

            Divider()

            Button("Zoom In") {
                activeModel?.zoomViewerIn()
            }
            .keyboardShortcut("=", modifiers: [.command])
            .disabled(!menuState.canZoomViewerIn)

            Button("Zoom Out") {
                activeModel?.zoomViewerOut()
            }
            .keyboardShortcut("-", modifiers: [.command])
            .disabled(!menuState.canZoomViewerOut)

            Divider()

            ForEach([0.25, 0.5, 1, 2, 4, 8, 16], id: \.self) { scale in
                Button("\(Int(scale * 100))%") {
                    activeModel?.setViewerScale(scale)
                }
                .disabled(!menuState.canAdjustViewerTransform)
            }
        }
    }
}
