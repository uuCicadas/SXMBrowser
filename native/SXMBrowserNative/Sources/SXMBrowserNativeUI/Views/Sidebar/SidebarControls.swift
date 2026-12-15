import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

internal enum SidebarSortPresentation {
    static func shortModeLabel(for mode: SortMode) -> String {
        switch mode {
        case .name:
            "File Name"
        case .modifiedTime:
            "Modified Date"
        case .recordedTime:
            "Recorded Date"
        }
    }

    static func buttonLabel(mode: SortMode, ascending: Bool) -> String {
        "\(shortModeLabel(for: mode)) \(ascending ? "↑" : "↓")"
    }

    static func directionLabel(mode: SortMode, ascending: Bool) -> String {
        switch mode {
        case .name:
            ascending ? "Ascending (A → Z)" : "Descending (Z → A)"
        case .modifiedTime, .recordedTime:
            ascending ? "Oldest First (↑)" : "Newest First (↓)"
        }
    }
}

struct NativeSidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    let isFocused: FocusState<Bool>.Binding
    let focusRequestID: UUID?
    let onSubmit: () -> Void
    let onClear: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let searchField = NSSearchField()
        searchField.placeholderString = "Search files (⌘F)"
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.controlSize = .regular
        searchField.bezelStyle = .roundedBezel
        searchField.focusRingType = .default
        searchField.delegate = context.coordinator
        searchField.target = context.coordinator
        searchField.action = #selector(Coordinator.searchFieldAction(_:))
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setAccessibilityLabel("Search SXM and associated DAT file names")
        searchField.setAccessibilityHelp("Type to filter files. Press Escape to clear.")
        return searchField
    }

    func updateNSView(_ nsView: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }

        let requestedFocus = isFocused.wrappedValue
        let requestChanged = focusRequestID != context.coordinator.lastFocusRequestID
        if requestChanged {
            context.coordinator.lastFocusRequestID = focusRequestID
        }
        let becameFocused = requestedFocus && !context.coordinator.lastRequestedFocus
        context.coordinator.lastRequestedFocus = requestedFocus

        if requestedFocus && (becameFocused || (requestChanged && focusRequestID != nil)) {
            DispatchQueue.main.async {
                guard let window = nsView.window,
                      window.firstResponder !== nsView.currentEditor() else {
                    return
                }
                window.makeFirstResponder(nsView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: NativeSidebarSearchField
        var lastRequestedFocus = false
        var lastFocusRequestID: UUID?

        init(_ parent: NativeSidebarSearchField) {
            self.parent = parent
        }

        @objc func searchFieldAction(_ sender: NSSearchField) {
            let value = sender.stringValue
            if value.isEmpty && !parent.text.isEmpty {
                parent.onClear()
            } else if parent.text != value {
                parent.text = value
            }
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused.wrappedValue = true
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused.wrappedValue = false
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
            }
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if let field = control as? NSSearchField, !field.stringValue.isEmpty {
                    parent.onClear()
                } else {
                    control.window?.makeFirstResponder(nil)
                }
                return true
            }
            return false
        }
    }
}

struct UnifiedSortMenu: View {
    @Bindable var model: AppModel

    var body: some View {
        Menu {
            Section("Sort By") {
                Picker("Sort By", selection: $model.sortMode) {
                    ForEach(SortMode.allCases) { mode in
                        Text(SidebarSortPresentation.shortModeLabel(for: mode)).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Divider()

            Section("Order") {
                Picker("Order", selection: $model.sortAscending) {
                    Text(SidebarSortPresentation.directionLabel(mode: model.sortMode, ascending: false))
                        .tag(false)
                    Text(SidebarSortPresentation.directionLabel(mode: model.sortMode, ascending: true))
                        .tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            Text(SidebarSortPresentation.buttonLabel(mode: model.sortMode, ascending: model.sortAscending))
                .font(AppTheme.Typography.meta.weight(.medium))
                .foregroundStyle(AppTheme.textPrimary)
                .lineLimit(1)
        }
        .menuStyle(.borderedButton)
        .menuIndicator(.hidden)
        .controlSize(.regular)
        .fixedSize()
        .help("Sort files")
        .accessibilityLabel("Sort files")
        .accessibilityValue(
            "\(SidebarSortPresentation.shortModeLabel(for: model.sortMode)), "
                + SidebarSortPresentation.directionLabel(mode: model.sortMode, ascending: model.sortAscending)
        )
    }
}

struct SidebarRowThumbnail: View {
    let model: AppModel
    let file: SXMMetadata
    @State private var image: NSImage?

    private var previewChannelName: String {
        file.defaultChannel ?? file.channels.first?.name ?? ""
    }

    private var thumbnailTaskID: String {
        let modifiedBits = String(file.modifiedTime.timeIntervalSince1970.bitPattern, radix: 16)
        let invalidationToken = model.thumbnails.invalidationToken(for: file.id)
        let palette = model.previewPalette(for: previewChannelName)
        return "\(file.id.uuidString)|\(modifiedBits)|\(invalidationToken)|sidebar|\(palette.rawValue)"
    }

    var body: some View {
        ZStack {
            AppTheme.bgRaised
            if let image {
                MissingDataBackdrop(tileSize: 4)
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo")
                    .font(AppTheme.Typography.plotAxis)
                    .foregroundStyle(AppTheme.textTertiary)
            }
        }
        .frame(width: 28, height: 28)
        .clipShape(AppTheme.Radius.shape(AppTheme.Radius.badge))
        .overlay(
            AppTheme.Radius.shape(AppTheme.Radius.badge)
                .strokeBorder(AppTheme.borderSubtle, lineWidth: 0.5)
        )
        .accessibilityHidden(true)
        .task(id: thumbnailTaskID) {
            let loaded = await model.thumbnail(for: file, usingSelection: false)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

struct FileRow: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let model: AppModel
    let file: SXMMetadata
    let isSelected: Bool
    let isCurrent: Bool
    let isMultiSelected: Bool
    var spectrumCount: Int = 0
    var isDropTargeted = false

    private var isEmphasizedSelection: Bool {
        backgroundProminence == .increased
    }

    private var primaryTextColor: Color {
        isEmphasizedSelection ? .white : AppTheme.textPrimary
    }

    private var secondaryTextColor: Color {
        isEmphasizedSelection ? .white : AppTheme.textSecondary
    }

    private var compactChannelLabel: String? {
        guard let raw = file.defaultChannel ?? file.channels.first?.name,
              !raw.isEmpty else {
            return nil
        }
        if isFrequencyShiftChannel(raw) {
            return "Δf"
        }
        return raw
    }

    private var metadataSummary: String {
        var parts: [String] = []
        if let compactChannelLabel {
            parts.append(compactChannelLabel)
        }
        if let footprint = AppTheme.formattedScanFootprint(file.scanRange) {
            parts.append(footprint)
        }
        let pixels = file.pixels.width == file.pixels.height
            ? "\(file.pixels.width)²"
            : "\(file.pixels.width)×\(file.pixels.height)"
        parts.append(pixels)
        if file.scanRange == nil, !file.channels.isEmpty {
            parts.append("\(file.channels.count) ch")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: AppTheme.Spacing.sm) {
            SidebarRowThumbnail(model: model, file: file)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: AppTheme.Spacing.xs) {
                    Text(file.filename)
                        .font(AppTheme.Typography.body.weight(.medium))
                        .foregroundStyle(primaryTextColor)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 0)

                    if spectrumCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.system(size: 9, weight: .semibold))
                            Text("\(spectrumCount)")
                                .font(AppTheme.Typography.plotAxis.weight(.semibold).monospacedDigit())
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule()
                                .fill(
                                    isEmphasizedSelection
                                        ? Color.white.opacity(AppTheme.Opacity.selectedDark)
                                        : AppTheme.subtleFill
                                )
                        )
                        .foregroundStyle(secondaryTextColor)
                    }

                    if isMultiSelected && isCurrent {
                        Image(systemName: "checkmark.circle.fill")
                            .font(AppTheme.Typography.meta.weight(.bold))
                            .foregroundStyle(isEmphasizedSelection ? Color.white : Color.accentColor)
                            .accessibilityHidden(true)
                    }
                }

                Text(metadataSummary)
                    .font(AppTheme.Typography.meta.monospacedDigit())
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .overlay(
            AppTheme.Radius.shape(AppTheme.Radius.control)
                .stroke(
                    isDropTargeted ? Color.accentColor : Color.clear,
                    lineWidth: colorSchemeContrast == .increased ? 2.5 : 2
                )
        )
        .browserMotion(.feedback, value: isDropTargeted)
    }
}

struct FileContextMenu: View {
    let model: AppModel
    let file: SXMMetadata
    var tagContext: UUID? = nil

    var body: some View {
        Button {
            model.openFilesForContext(containing: file, tagContext: tagContext)
        } label: {
            Label("Open", systemImage: "arrow.up.forward.app")
        }

        Button(role: .destructive) {
            model.deleteFilesForContext(containing: file, tagContext: tagContext)
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(
            !model.canDeleteFilesForContext(
                containing: file,
                tagContext: tagContext
            )
        )

        Menu {
            if model.tags.isEmpty {
                Button("New Tag...") {
                    model.promptForNewTag(toContextContaining: file, tagContext: tagContext)
                }
            } else {
                ForEach(model.tags) { tag in
                    Button(tag.name) {
                        model.addTag(tag.id, toContextContaining: file, tagContext: tagContext)
                    }
                }
                Divider()
                Button("New Tag...") {
                    model.promptForNewTag(toContextContaining: file, tagContext: tagContext)
                }
            }
        } label: {
            Label("Add Tag", systemImage: "tag")
        }
        .disabled(!model.canModifyTags)

        Menu {
            let removableTags = model.removableTagsForContext(
                containing: file,
                tagContext: tagContext
            )
            if removableTags.isEmpty {
                Text("No Tags")
            } else {
                ForEach(removableTags) { tag in
                    Button(tag.name) {
                        model.removeTag(
                            tag.id,
                            fromContextContaining: file,
                            tagContext: tagContext
                        )
                    }
                }
            }
        } label: {
            Label("Remove Tag", systemImage: "tag.slash")
        }
        .disabled(!model.canModifyTags)

        Button {
            model.revealInFinderForContext(containing: file, tagContext: tagContext)
        } label: {
            Label("Open in Finder", systemImage: "folder")
        }
    }
}
