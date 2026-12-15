import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

internal enum SidebarWatchStatusPresentation {
    enum DotTone: Equatable {
        case ok
        case warn
        case neutral
    }

    static func fileCountText(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count) files"
    }

    static func summaryText(
        watchState: DatasetWatchState,
        isLoading: Bool,
        hasFolder: Bool,
        fileCount: Int,
        fallbackStatus: String
    ) -> String {
        let files = fileCountText(fileCount)
        switch watchState {
        case .watching:
            return "Watching · \(files)"
        case .degraded:
            return "Watch degraded · \(files)"
        case .idle:
            if isLoading {
                return "Scanning…"
            }
            if hasFolder || fileCount > 0 {
                return "Idle · \(files)"
            }
            return fallbackStatus
        }
    }

    static func dotTone(for watchState: DatasetWatchState) -> DotTone {
        switch watchState {
        case .watching:
            .ok
        case .degraded:
            .warn
        case .idle:
            .neutral
        }
    }
}

struct SidebarView: View {
    let model: AppModel
    let filenameSearchFocus: FocusState<Bool>.Binding
    @State private var lastHandledRevealRequestID: UUID

    init(model: AppModel, filenameSearchFocus: FocusState<Bool>.Binding) {
        self.model = model
        self.filenameSearchFocus = filenameSearchFocus
        _lastHandledRevealRequestID = State(initialValue: model.selectionController.scrollRevealRequestID)
    }

    private var hasActiveSearch: Bool {
        !model.filenameSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showsCompactStatusRow: Bool {
        model.isLoading || !model.scanIssues.isEmpty || hasActiveSearch
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
                HStack(spacing: AppTheme.Spacing.xs) {
                    NativeSidebarSearchField(
                        text: Binding(
                            get: { model.filenameSearch },
                            set: { model.setFilenameSearch($0) }
                        ),
                        isFocused: filenameSearchFocus,
                        focusRequestID: model.filenameSearchFocusRequestID,
                        onSubmit: {
                            model.jumpToFilenameSearch()
                        },
                        onClear: {
                            model.clearFilenameSearch()
                        }
                    )
                    .frame(minWidth: 80, maxWidth: .infinity)

                    UnifiedSortMenu(model: model)
                }

                Picker("File grouping", selection: Binding(
                    get: { model.sidebarMode },
                    set: { model.setSidebarMode($0) }
                )) {
                    ForEach(SidebarMode.allCases) { mode in
                        let title: String = switch mode {
                        case .all:
                            model.files.isEmpty ? "All" : "All (\(model.files.count))"
                        case .tag:
                            "Tags"
                        }
                        Text(title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: .infinity)

                if showsCompactStatusRow {
                    HStack(spacing: AppTheme.Spacing.xs) {
                        if model.isLoading {
                            ProgressView()
                                .controlSize(.small)
                            Text("Scanning…")
                                .font(AppTheme.Typography.meta)
                                .foregroundStyle(AppTheme.textSecondary)
                        } else if !model.scanIssues.isEmpty {
                            Button {
                                model.showScanIssues()
                            } label: {
                                Label(
                                    "\(model.scanIssues.count)",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .font(AppTheme.Typography.meta.monospacedDigit().weight(.medium))
                                .labelStyle(.titleAndIcon)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(AppTheme.statusWarn)
                            .help("Show scan issues")
                            .accessibilityLabel("Show scan issues")
                            .accessibilityValue("\(model.scanIssues.count) issues")
                        }

                        Spacer(minLength: 0)

                        if hasActiveSearch {
                            Text(model.searchResultCountText)
                                .font(AppTheme.Typography.meta.monospacedDigit().weight(.medium))
                                .foregroundStyle(AppTheme.textSecondary)
                                .padding(.horizontal, AppTheme.Spacing.sm)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(AppTheme.subtleFill)
                                        .overlay(
                                            Capsule()
                                                .stroke(AppTheme.borderSubtle, lineWidth: 1)
                                        )
                                )
                                .accessibilityLabel("Search results")
                                .accessibilityValue(model.searchResultCountText)
                        }
                    }
                }

                if model.sidebarMode == .tag {
                    HStack(spacing: AppTheme.Spacing.xs) {
                        Text(model.tags.count == 1 ? "1 tag" : "\(model.tags.count) tags")
                            .font(AppTheme.Typography.meta.monospacedDigit())
                            .foregroundStyle(AppTheme.textSecondary)

                        Spacer(minLength: 0)

                        Button {
                            model.promptForNewTag()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!model.canModifyTags)
                        .help("Create tag")

                        Menu {
                            Button {
                                model.sortTagsByName()
                            } label: {
                                Label(
                                    "Sort A–Z",
                                    systemImage: "textformat.abc"
                                )
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(!model.canModifyTags)
                        .help("Tag actions")
                    }
                }
            }
            .padding(.horizontal, AppTheme.Spacing.md)
            .padding(.top, AppTheme.Spacing.xs)

            Group {
                if model.isLoading {
                    ProgressView("Scanning...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.files.isEmpty
                            && model.unassociatedSpectrumIDs.isEmpty {
                    Text("No SXM files")
                        .font(AppTheme.Typography.secondary)
                        .foregroundStyle(AppTheme.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.sidebarMode == .all {
                    AllSidebarFileList(
                        model: model,
                        lastHandledRevealRequestID: $lastHandledRevealRequestID
                    )
                } else {
                    TagSidebarFileList(
                        model: model,
                        lastHandledRevealRequestID: $lastHandledRevealRequestID
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 0) {
                Divider()
                SidebarStatusFooter(dataset: model.dataset)
                    .padding(.horizontal, AppTheme.Spacing.md)
                    .padding(.vertical, AppTheme.Spacing.sm)
            }
        }
    }
}

private struct SidebarStatusFooter: View {
    let dataset: DatasetSessionController

    private var summaryText: String {
        SidebarWatchStatusPresentation.summaryText(
            watchState: dataset.watchState,
            isLoading: dataset.isLoading,
            hasFolder: dataset.folder != nil,
            fileCount: dataset.files.count,
            fallbackStatus: dataset.status
        )
    }

    private var dotColor: Color {
        switch SidebarWatchStatusPresentation.dotTone(for: dataset.watchState) {
        case .ok:
            AppTheme.statusOk
        case .warn:
            AppTheme.statusWarn
        case .neutral:
            AppTheme.textTertiary
        }
    }

    var body: some View {
        HStack(spacing: AppTheme.Spacing.xs) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            Text(summaryText)
                .font(AppTheme.Typography.meta.monospacedDigit())
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: AppTheme.Spacing.xs)

            Button {
                dataset.refreshCurrentFolder()
            } label: {
                Text("⌘R")
                    .font(AppTheme.Typography.plotAxis.weight(.medium))
                    .foregroundStyle(
                        dataset.canRefreshCurrentFolder
                            ? AppTheme.textSecondary
                            : AppTheme.textTertiary
                    )
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        AppTheme.Radius.shape(AppTheme.Radius.badge)
                            .fill(AppTheme.subtleFill)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!dataset.canRefreshCurrentFolder)
            .help("Refresh current folder (⌘R)")
            .accessibilityLabel("Refresh folder")
        }
    }
}
