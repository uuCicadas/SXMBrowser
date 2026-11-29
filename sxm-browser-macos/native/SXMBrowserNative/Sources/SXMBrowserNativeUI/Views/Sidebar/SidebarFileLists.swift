import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let sxmBrowserTagID = UTType(
        exportedAs: TagDropPayload.typeIdentifier
    )
}

internal struct TagScopedFileSelectionID: Hashable {
    let tagID: UUID
    let fileID: SXMMetadata.ID
}

internal enum SidebarTagPresentation {
    static func shortcutHint(forSlot index: Int) -> String? {
        guard (0..<9).contains(index) else { return nil }
        return "⌥\(index + 1)"
    }

    static func dotColor(
        forSlot index: Int,
        colorScheme: ColorScheme
    ) -> Color {
        let style = SpectrumVisualStyle.resolve(index: index)
        let rgb = style.color(forDarkCanvas: colorScheme == .dark)
        return Color(
            .sRGB,
            red: rgb.normalizedRed,
            green: rgb.normalizedGreen,
            blue: rgb.normalizedBlue,
            opacity: 1
        )
    }
}

internal enum SidebarListSelectionCoordinator {
    @MainActor
    static func applyListSelection(
        _ newSelectedIDs: Set<SXMMetadata.ID>,
        visibleIDs: [SXMMetadata.ID],
        to model: AppModel,
        tagContext: UUID? = nil,
        trigger: SelectionTrigger? = nil
    ) {
        let resolvedTrigger = trigger ?? defaultInteractionTrigger()
        if let tagContext {
            model.dataset.activateTagContextIfNeeded(tagContext)
        }
        let scopedVisibleIDs = tagContext.map { model.visibleFiles(forTagID: $0).map(\.id) }
            ?? visibleIDs
        let oldSelectedIDs = model.selectedIDs
        let added = newSelectedIDs.subtracting(oldSelectedIDs)
        let removed = oldSelectedIDs.subtracting(newSelectedIDs)

        var next = model.selectionController.selection
        if newSelectedIDs.isEmpty {
            next.clear()
        } else if newSelectedIDs.count == 1, let onlyID = newSelectedIDs.first {
            if scopedVisibleIDs.contains(onlyID) {
                next.selectOnly(onlyID, in: [onlyID])
            } else {
                next.selectOnly(onlyID, in: model.selectionController.visibleIDs)
            }
        } else if added.count == 1 && removed.isEmpty, let addedID = added.first {
            next.toggle(addedID, in: scopedVisibleIDs)
        } else if removed.count == 1 && added.isEmpty, let removedID = removed.first {
            next.toggle(removedID, in: scopedVisibleIDs)
        } else if newSelectedIDs == Set(scopedVisibleIDs) {
            next.selectAll(in: scopedVisibleIDs)
        } else {
            let orderedSelected = scopedVisibleIDs.filter { newSelectedIDs.contains($0) }
            let candidatePrimary = resolvedRangeTargetID(
                added: added,
                orderedSelected: orderedSelected,
                anchorID: next.anchorID ?? next.primaryID,
                scopedVisibleIDs: scopedVisibleIDs
            )
            var rangeCandidate = next
            if let candidatePrimary {
                rangeCandidate.selectRange(to: candidatePrimary, in: scopedVisibleIDs)
            }
            if rangeCandidate.selectedIDs == newSelectedIDs {
                next = rangeCandidate
            } else {
                var built = SelectionState<SXMMetadata.ID>()
                let existingPrimary = next.primaryID.flatMap {
                    newSelectedIDs.contains($0) ? $0 : nil
                }
                let finalPrimary = candidatePrimary ?? existingPrimary ?? orderedSelected.last
                for id in orderedSelected where id != finalPrimary {
                    built.toggle(id, in: scopedVisibleIDs)
                }
                if let finalPrimary {
                    built.toggle(finalPrimary, in: scopedVisibleIDs)
                }
                next = built
            }
        }

        model.selectionController.commitSelection(
            next,
            resetScale: true,
            trigger: resolvedTrigger,
            requestRevealIfUnchanged: false
        )
        if resolvedTrigger == .pointer && model.hasActiveTextInputFocus {
            model.requestFilenameSearchBlur()
        }
    }

    @MainActor
    static func applyTagScopedListSelection(
        _ newScopedIDs: Set<TagScopedFileSelectionID>,
        to model: AppModel,
        trigger: SelectionTrigger? = nil
    ) {
        let resolvedTrigger = trigger ?? defaultInteractionTrigger()
        let oldScopedIDs: Set<TagScopedFileSelectionID>
        if let activeTagID = model.activeTagID {
            oldScopedIDs = Set(model.selectedIDs.map {
                TagScopedFileSelectionID(tagID: activeTagID, fileID: $0)
            })
        } else {
            oldScopedIDs = []
        }

        let added = newScopedIDs.subtracting(oldScopedIDs)
        let targetTagID = added.first?.tagID
            ?? newScopedIDs.first?.tagID
            ?? model.activeTagID

        guard let targetTagID else {
            applyListSelection([], visibleIDs: [], to: model, trigger: resolvedTrigger)
            return
        }

        let tagVisibleIDs = model.visibleFiles(forTagID: targetTagID).map(\.id)
        let validTagFileSet = Set(tagVisibleIDs)
        let mappedFileIDs = Set(newScopedIDs.map(\.fileID)).intersection(validTagFileSet)
        applyListSelection(
            mappedFileIDs,
            visibleIDs: tagVisibleIDs,
            to: model,
            tagContext: targetTagID,
            trigger: resolvedTrigger
        )
    }

    @MainActor
    private static func defaultInteractionTrigger() -> SelectionTrigger {
        if let event = NSApp?.currentEvent, event.type == .keyDown {
            return .keyboard(isRepeat: event.isARepeat)
        }
        return .pointer
    }

    private static func resolvedRangeTargetID(
        added: Set<SXMMetadata.ID>,
        orderedSelected: [SXMMetadata.ID],
        anchorID: SXMMetadata.ID?,
        scopedVisibleIDs: [SXMMetadata.ID]
    ) -> SXMMetadata.ID? {
        if added.count == 1 {
            return added.first
        }
        if let anchorID, let anchorIndex = scopedVisibleIDs.firstIndex(of: anchorID) {
            let candidates = added.isEmpty ? orderedSelected : Array(added)
            return candidates.max { lhs, rhs in
                let lhsDist = scopedVisibleIDs.firstIndex(of: lhs).map { abs($0 - anchorIndex) } ?? -1
                let rhsDist = scopedVisibleIDs.firstIndex(of: rhs).map { abs($0 - anchorIndex) } ?? -1
                return lhsDist < rhsDist
            }
        }
        return orderedSelected.last
    }
}

struct AllSidebarFileList: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: AppModel
    @Binding var lastHandledRevealRequestID: UUID

    private var selectionBinding: Binding<Set<SXMMetadata.ID>> {
        Binding(
            get: { model.selectedIDs },
            set: { newIDs in
                SidebarListSelectionCoordinator.applyListSelection(
                    newIDs,
                    visibleIDs: model.visibleFiles.map(\.id),
                    to: model
                )
            }
        )
    }

    private func revealSelectionIfRequested(with proxy: ScrollViewProxy) {
        let currentRequestID = model.selectionController.scrollRevealRequestID
        guard currentRequestID != lastHandledRevealRequestID else { return }
        lastHandledRevealRequestID = currentRequestID
        guard model.selectionController.lastSelectionTrigger != .pointer,
              let selectedID = model.selectedID else {
            return
        }
        DispatchQueue.main.async {
            withAnimation(BrowserMotion.navigation.animation(reduceMotion: reduceMotion)) {
                proxy.scrollTo(selectedID, anchor: nil)
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: selectionBinding) {
                ForEach(model.visibleFiles) { file in
                    SXMFileSidebarRow(model: model, file: file)
                        .id(file.id)
                        .tag(file.id)
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))

                    ForEach(model.spectra(for: file)) { spectrum in
                        SpectroscopySidebarRow(
                            model: model,
                            spectrum: spectrum
                        )
                        .padding(.leading, AppTheme.Spacing.lg)
                        .selectionDisabled(true)
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                    }
                }

                if !model.visibleUnassociatedSpectra.isEmpty {
                    Section {
                        ForEach(model.visibleUnassociatedSpectra) { spectrum in
                            SpectroscopySidebarRow(
                                model: model,
                                spectrum: spectrum
                            )
                            .padding(.leading, AppTheme.Spacing.xs)
                            .selectionDisabled(true)
                            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                        }
                    } header: {
                        Label("Unassociated spectra", systemImage: "link.badge.plus")
                            .font(AppTheme.Typography.meta.weight(.semibold))
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .onAppear {
                revealSelectionIfRequested(with: proxy)
            }
            .onChange(of: model.selectionController.scrollRevealRequestID) { _, _ in
                revealSelectionIfRequested(with: proxy)
            }
        }
    }
}

struct TagSidebarFileList: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: AppModel
    @Binding var lastHandledRevealRequestID: UUID

    private var selectionBinding: Binding<Set<TagScopedFileSelectionID>> {
        Binding(
            get: {
                guard let activeTagID = model.activeTagID else { return [] }
                return Set(model.selectedIDs.map {
                    TagScopedFileSelectionID(tagID: activeTagID, fileID: $0)
                })
            },
            set: { newScopedIDs in
                SidebarListSelectionCoordinator.applyTagScopedListSelection(
                    newScopedIDs,
                    to: model
                )
            }
        )
    }

    private func revealSelectionIfRequested(with proxy: ScrollViewProxy) {
        let currentRequestID = model.selectionController.scrollRevealRequestID
        guard currentRequestID != lastHandledRevealRequestID else { return }
        lastHandledRevealRequestID = currentRequestID
        guard model.selectionController.lastSelectionTrigger != .pointer,
              let selectedID = model.selectedID else {
            return
        }
        let targetTagID: UUID?
        if let activeTagID = model.activeTagID,
           model.expandedTagIDs.contains(activeTagID),
           model.visibleFiles(forTagID: activeTagID).contains(where: { $0.id == selectedID }) {
            targetTagID = activeTagID
        } else {
            targetTagID = model.tags.first(where: { tag in
                model.expandedTagIDs.contains(tag.id)
                    && model.visibleFiles(forTagID: tag.id).contains(where: { $0.id == selectedID })
            })?.id
        }
        guard let targetTagID else { return }
        let anchorID = TagScopedFileSelectionID(tagID: targetTagID, fileID: selectedID)
        DispatchQueue.main.async {
            withAnimation(BrowserMotion.navigation.animation(reduceMotion: reduceMotion)) {
                proxy.scrollTo(anchorID, anchor: nil)
            }
        }
    }

    var body: some View {
        if model.tags.isEmpty {
            Text("No tags")
                .font(AppTheme.Typography.secondary)
                .foregroundStyle(AppTheme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                List(selection: selectionBinding) {
                    ForEach(Array(model.tags.enumerated()), id: \.element.id) { slotIndex, tag in
                        TagGroupView(model: model, tag: tag, slotIndex: slotIndex)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .onAppear {
                    revealSelectionIfRequested(with: proxy)
                }
                .onChange(of: model.selectionController.scrollRevealRequestID) { _, _ in
                    revealSelectionIfRequested(with: proxy)
                }
            }
        }
    }
}

struct TagGroupView: View {
    @Environment(\.colorScheme) private var colorScheme
    let model: AppModel
    let tag: DatasetTagV1
    let slotIndex: Int
    @State private var isTagDropTargeted = false

    private var files: [SXMMetadata] {
        model.visibleFiles(forTagID: tag.id)
    }

    private var isExpanded: Bool {
        model.expandedTagIDs.contains(tag.id)
    }

    private var isActiveTag: Bool {
        model.activeTagID == tag.id
    }

    var body: some View {
        tagHeaderRow
            .selectionDisabled(true)
            .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))

        if isExpanded {
            if files.isEmpty {
                Text("No files")
                    .font(AppTheme.Typography.meta)
                    .foregroundStyle(AppTheme.textSecondary)
                    .padding(.leading, AppTheme.Spacing.xl)
                    .padding(.vertical, AppTheme.Spacing.xs)
                    .selectionDisabled(true)
                    .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
            } else {
                ForEach(files) { file in
                    let scopedID = TagScopedFileSelectionID(tagID: tag.id, fileID: file.id)
                    SXMFileSidebarRow(model: model, file: file, tagContext: tag.id)
                        .padding(.leading, AppTheme.Spacing.md)
                        .id(scopedID)
                        .tag(scopedID)
                        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))

                    ForEach(model.spectra(for: file)) { spectrum in
                        SpectroscopySidebarRow(
                            model: model,
                            spectrum: spectrum,
                            tagContext: tag.id
                        )
                        .padding(.leading, AppTheme.Spacing.xl)
                        .selectionDisabled(true)
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                    }
                }
            }
        }
    }

    private var tagHeaderRow: some View {
        HStack(spacing: AppTheme.Spacing.xs) {
            Button {
                model.toggleTagExpansion(tag.id)
            } label: {
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 16, height: 22)
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.textSecondary)
            .browserMotion(.disclosure, value: isExpanded)
            .accessibilityLabel(
                isExpanded
                    ? "Collapse \(tag.name)"
                    : "Expand \(tag.name)"
            )
            .accessibilityValue("\(files.count) files")

            Button {
                model.selectTag(tag.id)
            } label: {
                HStack(spacing: AppTheme.Spacing.xs) {
                    Circle()
                        .fill(SidebarTagPresentation.dotColor(forSlot: slotIndex, colorScheme: colorScheme))
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)

                    Text(tag.name)
                        .font(AppTheme.Typography.secondary.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)

                    Spacer(minLength: AppTheme.Spacing.xs)

                    if let shortcutHint = SidebarTagPresentation.shortcutHint(forSlot: slotIndex) {
                        Text(shortcutHint)
                            .font(AppTheme.Typography.plotAxis.monospacedDigit())
                            .foregroundStyle(AppTheme.textTertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                AppTheme.Radius.shape(AppTheme.Radius.badge)
                                    .fill(AppTheme.subtleFill)
                            )
                    }

                    Text("\(files.count)")
                        .font(AppTheme.Typography.meta.monospacedDigit())
                        .foregroundStyle(AppTheme.textSecondary)
                }
                .padding(.horizontal, AppTheme.Spacing.sm)
                .padding(.vertical, 5)
                .background(
                    AppTheme.Radius.shape(AppTheme.Radius.control)
                        .fill(isActiveTag ? AppTheme.bgSelected : AppTheme.subtleFill)
                )
                .overlay(
                    AppTheme.Radius.shape(AppTheme.Radius.control)
                        .stroke(
                            isTagDropTargeted || isActiveTag
                                ? Color.accentColor
                                : Color.clear,
                            lineWidth: isTagDropTargeted ? 1.6 : 1
                        )
                )
                .browserMotion(.feedback, value: isActiveTag)
                .browserMotion(.feedback, value: isTagDropTargeted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tag.name)
            .accessibilityValue(
                [
                    "\(files.count) files",
                    SidebarTagPresentation.shortcutHint(forSlot: slotIndex).map { "Shortcut \($0)" },
                    isActiveTag ? "Active tag" : "Inactive tag",
                ]
                .compactMap { $0 }
                .joined(separator: ", ")
            )
            .accessibilityAddTraits(
                isActiveTag ? .isSelected : []
            )
            .contextMenu {
                Button {
                    model.promptToRenameTag(tag.id)
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                .disabled(!model.canModifyTags)

                Divider()

                Button(role: .destructive) {
                    model.deleteTag(id: tag.id)
                } label: {
                    Label("Delete Tag", systemImage: "trash")
                }
                .disabled(!model.canModifyTags)
            }
            .onDrag {
                tagItemProvider()
            }
            .onDrop(
                of: [UTType.sxmBrowserTagID.identifier],
                isTargeted: $isTagDropTargeted
            ) { providers in
                handleTagDrop(providers)
            }
        }
    }

    private func tagItemProvider() -> NSItemProvider {
        guard model.canModifyTags else {
            return NSItemProvider()
        }
        let data = TagDropPayload(tagID: tag.id).encodedData
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.sxmBrowserTagID.identifier,
            visibility: .ownProcess
        ) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    private func handleTagDrop(_ providers: [NSItemProvider]) -> Bool {
        guard model.canModifyTags,
              let provider = providers.first(where: {
                  $0.hasItemConformingToTypeIdentifier(
                      UTType.sxmBrowserTagID.identifier
                  )
              }) else {
            return false
        }
        provider.loadDataRepresentation(
            forTypeIdentifier: UTType.sxmBrowserTagID.identifier
        ) { data, _ in
            guard let data else { return }
            Task { @MainActor in
                guard model.canModifyTags else { return }
                model.moveTag(
                    fromDropData: data,
                    typeIdentifier: UTType.sxmBrowserTagID.identifier,
                    toTargetID: tag.id
                )
            }
        }
        return true
    }
}

struct SXMFileSidebarRow: View {
    let model: AppModel
    let file: SXMMetadata
    var tagContext: UUID? = nil
    @State private var isDropTargeted = false

    private var isSelected: Bool {
        model.selectedIDs.contains(file.id)
    }

    private var isCurrent: Bool {
        model.selectedID == file.id
    }

    var body: some View {
        FileRow(
            model: model,
            file: file,
            isSelected: isSelected,
            isCurrent: isCurrent,
            isMultiSelected: model.selectedIDs.count > 1,
            spectrumCount: model.spectra(for: file).count,
            isDropTargeted: isDropTargeted
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(file.filename)
        .accessibilityValue(
            [
                isCurrent
                    ? "Current file"
                    : (isSelected ? "Selected file" : "Not selected"),
                "\(file.pixels.width) by \(file.pixels.height) pixels",
                file.defaultChannel.map { "Channel \($0)" },
            ]
            .compactMap { $0 }
            .joined(separator: ", ")
        )
        .accessibilityAddTraits(
            isSelected ? .isSelected : []
        )
        .accessibilityHint(
            "Select to view. Use Command or Shift for multiple selection."
        )
        .contextMenu {
            FileContextMenu(model: model, file: file, tagContext: tagContext)
        }
        .onDrop(of: [UTType.plainText.identifier], isTargeted: $isDropTargeted) { providers in
            handleSpectrumDrop(providers)
        }
        .help("Drop spectra here to associate them with \(file.filename)")
    }

    private func handleSpectrumDrop(_ providers: [NSItemProvider]) -> Bool {
        guard model.canAssociateSpectra,
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
            let token: String?
            if let data = item as? Data {
                token = String(data: data, encoding: .utf8)
            } else if let value = item as? String {
                token = value
            } else if let value = item as? NSString {
                token = value as String
            } else {
                token = nil
            }

            if let token {
                Task { @MainActor in
                    _ = model.associateSpectra(
                        fromDragToken: token,
                        to: file,
                        tagContext: tagContext
                    )
                }
            }
        }
        return true
    }
}

struct SpectroscopySidebarRow: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let model: AppModel
    let spectrum: SpectroscopyFile
    var tagContext: UUID? = nil

    var body: some View {
        HStack(spacing: AppTheme.Spacing.xs) {
            Toggle(
                "Show \(spectrum.filename)",
                isOn: Binding(
                    get: {
                        model.isSpectrumVisible(spectrum)
                    },
                    set: {
                        model.setSpectrum(
                            spectrum,
                            visible: $0
                        )
                    }
                )
            )
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 16)
            .disabled(!model.canModifySpectrumVisibility)

            Button {
                model.selectSpectrumRow(
                    spectrum,
                    modifiers: NSEvent.modifierFlags,
                    tagContext: tagContext
                )
            } label: {
                HStack(spacing: AppTheme.Spacing.xs) {
                    SpectrumStyleGlyph(spectrum: spectrum)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(spectrum.filename)
                            .font(AppTheme.Typography.secondary.weight(.medium))
                            .foregroundStyle(AppTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(spectrum.kind.label)
                            .font(AppTheme.Typography.meta)
                            .foregroundStyle(AppTheme.textSecondary)
                        if let missingTargetFilename {
                            Text("Missing target: \(missingTargetFilename)")
                                .font(AppTheme.Typography.meta)
                                .foregroundStyle(AppTheme.statusWarn)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 0)

                    if isFocused {
                        Image(systemName: "scope")
                            .font(AppTheme.Typography.meta)
                            .foregroundStyle(Color.accentColor)
                    } else if isSelected {
                        Image(systemName: "checkmark")
                            .font(AppTheme.Typography.meta.bold())
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(spectrum.filename)
            .accessibilityValue(
                [
                    SidebarSpectrumAccessibility.description(for: spectrum),
                    isFocused
                        ? "Focused spectrum"
                        : (
                            isSelected
                                ? "Selected spectrum"
                                : "Spectrum"
                        ),
                ].joined(separator: ", ")
            )
            .accessibilityAddTraits(
                isSelected ? .isSelected : []
            )
        }
        .padding(.horizontal, AppTheme.Spacing.sm)
        .padding(.vertical, AppTheme.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AppTheme.Radius.shape(AppTheme.Radius.control)
                .fill(isSelected ? AppTheme.bgSelected : Color.clear)
        )
        .overlay(alignment: .leading) {
            if isSelected {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(
                        width: colorSchemeContrast == .increased ? 5 : 3
                    )
                    .padding(.vertical, AppTheme.Spacing.xs)
            }
        }
        .onDrag {
            NSItemProvider(object: model.dragToken(for: spectrum) as NSString)
        }
        .contextMenu {
            if associationResolution != .automaticAllowed {
                Button {
                    model.resetManualSpectrumAssociations(for: [spectrum])
                } label: {
                    Label("Reset to Automatic Association", systemImage: "arrow.uturn.backward")
                }
                .disabled(!model.canAssociateSpectra)
            }
        }
        .help("\(spectrum.filename) — Drag to associate with an SXM file")
    }

    private var associationResolution: ManualSpectrumAssociationResolution {
        model.manualAssociationResolution(for: spectrum)
    }

    private var missingTargetFilename: String? {
        guard case .missingManualTarget(let sxmPath) = associationResolution else {
            return nil
        }
        return URL(fileURLWithPath: sxmPath.rawValue).lastPathComponent
    }

    private var isFocused: Bool {
        model.singleSpectroscopyState.focusedSpectrumID
            == spectrum.id
    }

    private var isSelected: Bool {
        model.sidebarSelectedSpectrumIDs.contains(
            spectrum.id
        )
    }
}

private enum SidebarSpectrumAccessibility {
    static func description(for spectrum: SpectroscopyFile) -> String {
        let style = SpectrumVisualStyle.resolve(index: spectrum.colorIndex)
        let colorNames = [
            "Blue",
            "Vermilion",
            "Bluish green",
            "Reddish purple",
            "Orange",
            "Sky blue",
            "Black",
        ]
        let colorName = colorNames[style.paletteIndex]
        let patternName: String
        switch style.pattern {
        case .solid:
            patternName = "solid line"
        case .dashed:
            patternName = "dashed line"
        case .dotted:
            patternName = "dotted line"
        case .dashDot:
            patternName = "dash-dot line"
        }
        return "\(colorName), \(patternName)"
    }
}

struct SpectrumStyleGlyph: View {
    @Environment(\.colorScheme) private var colorScheme
    let style: SpectrumVisualStyle
    let width: CGFloat
    let lineWidth: CGFloat

    init(
        spectrum: SpectroscopyFile,
        width: CGFloat = 32,
        lineWidth: CGFloat = 2.2
    ) {
        style = SpectrumVisualStyle.resolve(index: spectrum.colorIndex)
        self.width = width
        self.lineWidth = lineWidth
    }

    init(
        style: SpectrumVisualStyle,
        width: CGFloat = 32,
        lineWidth: CGFloat = 2.2
    ) {
        self.style = style
        self.width = width
        self.lineWidth = lineWidth
    }

    private var strokeColor: Color {
        let rgb = style.color(forDarkCanvas: colorScheme == .dark)
        return Color(
            .sRGB,
            red: rgb.normalizedRed,
            green: rgb.normalizedGreen,
            blue: rgb.normalizedBlue,
            opacity: 1
        )
    }

    private var haloColor: Color {
        let opacity = colorScheme == .dark
            ? AppTheme.Opacity.borderMuted
            : AppTheme.Opacity.selectedDark
        return Color.primary.opacity(opacity)
    }

    private func strokeStyle(lineWidth: CGFloat, lineCap: CGLineCap) -> StrokeStyle {
        let compactScale: CGFloat = 0.62
        return StrokeStyle(
            lineWidth: lineWidth,
            lineCap: lineCap,
            lineJoin: .round,
            dash: style.pattern.dashPattern.map { CGFloat($0) * compactScale }
        )
    }

    var body: some View {
        Canvas { context, size in
            var path = Path()
            path.move(
                to: CGPoint(x: 1, y: size.height / 2)
            )
            path.addLine(
                to: CGPoint(
                    x: max(1, size.width - 1),
                    y: size.height / 2
                )
            )
            context.stroke(
                path,
                with: .color(haloColor),
                style: strokeStyle(
                    lineWidth: lineWidth + 1.8,
                    lineCap: .butt
                )
            )
            context.stroke(
                path,
                with: .color(strokeColor),
                style: strokeStyle(
                    lineWidth: lineWidth,
                    lineCap: .round
                )
            )
        }
        .frame(
            width: width,
            height: max(10, lineWidth + 5)
        )
        .accessibilityHidden(true)
    }
}
