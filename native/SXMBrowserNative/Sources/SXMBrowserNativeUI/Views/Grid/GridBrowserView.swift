import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

@MainActor
internal final class GridCardSummaryCache {
    private(set) var cachedInventoryRevisionID: UUID?
    private(set) var cachedInventoryRevision: UInt64?
    private(set) var computeCount = 0
    private var summariesByFileID: [SXMMetadata.ID: SXMCardSummary] = [:]

    func summary(
        for file: SXMMetadata,
        inventoryRevisionID: UUID?,
        inventoryRevision: UInt64
    ) -> SXMCardSummary {
        if cachedInventoryRevisionID != inventoryRevisionID
            || cachedInventoryRevision != inventoryRevision {
            cachedInventoryRevisionID = inventoryRevisionID
            cachedInventoryRevision = inventoryRevision
            summariesByFileID.removeAll(keepingCapacity: true)
        }
        if let cached = summariesByFileID[file.id] {
            return cached
        }
        computeCount += 1
        let summary = SXMCardSummary(metadata: file)
        summariesByFileID[file.id] = summary
        return summary
    }
}

struct GridBrowserView: View {
    let model: AppModel
    @State private var summaryCache = GridCardSummaryCache()

    var body: some View {
        // Build the grid model once per data change, not once per layout pass.
        // GeometryReader re-runs its closure on every animation frame, and the
        // display-item projection is O(files + spectra).
        let displayItems = model.visibleDisplayItems
        let selectedID = model.selectedID
        let selectedIDs = model.selectedIDs
        let inventoryRevisionID = model.dataset.datasetInventoryRevisionID
        let inventoryRevision = model.dataset.inventoryRevision

        GeometryReader { geometry in
            let metrics = AdaptiveGridMetrics(
                containerWidth: Double(geometry.size.width),
                density: model.gridDensity,
                horizontalPadding: Double(AppTheme.Spacing.lg),
                spacing: Double(AppTheme.Spacing.md)
            )

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(
                        columns: columns(for: metrics),
                        spacing: CGFloat(metrics.spacing)
                    ) {
                        ForEach(displayItems) { item in
                            switch item {
                            case .sxm(let file):
                                let previewChannel = file.defaultChannel
                                    ?? file.channels.first?.name
                                    ?? ""
                                let previewPalette = model.viewer.previewPalette(for: previewChannel)
                                let invalidationToken = Self.packedInvalidationToken(
                                    from: model.thumbnails.invalidationToken(for: file.id)
                                )
                                let cardSummary = summaryCache.summary(
                                    for: file,
                                    inventoryRevisionID: inventoryRevisionID,
                                    inventoryRevision: inventoryRevision
                                )
                                let spectrumCount = model.spectra(for: file).count
                                let markers = Self.markers(for: file, model: model)

                                ThumbnailCard(
                                    file: file,
                                    cardSummary: cardSummary,
                                    isSelected: selectedIDs.contains(file.id),
                                    isCurrent: selectedID == file.id,
                                    spectrumCount: spectrumCount,
                                    markers: markers,
                                    previewPalette: previewPalette,
                                    invalidationToken: invalidationToken,
                                    onAction: { disposition in
                                        model.requestFilenameSearchBlur()
                                        switch disposition {
                                        case .select(let modifiers):
                                            model.select(
                                                file,
                                                modifiers: modifiers.eventModifierFlags,
                                                trigger: .pointer
                                            )
                                        case .selectAndOpenSingle:
                                            model.select(file, trigger: .pointer)
                                            model.setMode(.single)
                                        case .ignore:
                                            break
                                        }
                                    },
                                    onSelectAccessibility: {
                                        model.requestFilenameSearchBlur()
                                        model.select(file)
                                    },
                                    onOpenSingleAccessibility: {
                                        model.requestFilenameSearchBlur()
                                        model.select(file)
                                        model.setMode(.single)
                                    },
                                    onLoadThumbnail: {
                                        await model.thumbnail(for: file, usingSelection: false)
                                    },
                                    contextMenuContent: {
                                        FileContextMenu(model: model, file: file)
                                    }
                                )
                                .equatable()
                                .id(item.id)
                            case .spectroscopy(let presentation):
                                SpectroscopyPlotCard(
                                    model: model,
                                    presentation: presentation
                                )
                                .id(item.id)
                            }
                        }
                    }
                    .padding(CGFloat(metrics.horizontalPadding))
                }
                .scrollContentBackground(.hidden)
                .onAppear {
                    model.setGridNavigationColumnCount(metrics.columnCount)
                }
                .onChange(of: metrics.columnCount) { _, newCount in
                    model.setGridNavigationColumnCount(newCount)
                }
                .onChange(of: model.selectionController.scrollRevealRequestID) { _, _ in
                    scrollToSelection(with: proxy)
                }
            }
        }
        .background(AppTheme.bgStage)
    }

    private func columns(
        for metrics: AdaptiveGridMetrics
    ) -> [GridItem] {
        Array(
            repeating: GridItem(
                .flexible(
                    minimum: CGFloat(metrics.minimumCardWidth)
                ),
                spacing: CGFloat(metrics.spacing)
            ),
            count: metrics.columnCount
        )
    }

    private func scrollToSelection(with proxy: ScrollViewProxy) {
        guard let selectedID = model.selectedID else { return }
        let targetID = "sxm-\(selectedID.uuidString)"
        DispatchQueue.main.async {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(targetID, anchor: nil)
            }
        }
    }

    internal static func packedInvalidationToken(from rawToken: String) -> UInt64 {
        let parts = rawToken.split(separator: ":", maxSplits: 1)
        if parts.count == 2,
           let global = UInt64(parts[0]),
           let fileVersion = UInt64(parts[1]) {
            return ((global & 0xFFFF_FFFF) << 32) | (fileVersion & 0xFFFF_FFFF)
        }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in rawToken.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    internal static func markers(
        for file: SXMMetadata,
        model: AppModel
    ) -> [SpectroscopyMarker] {
        let markerSpectra = model.spectraForMarkers(on: file)
        guard !markerSpectra.isEmpty else { return [] }
        let indexMap = SpectroscopyMarkerIndexing.indexMap(for: file, model: model)
        return markerSpectra.enumerated().compactMap { index, spectrum in
            guard let point = model.normalizedMarkerPosition(for: spectrum, on: file) else {
                return nil
            }
            return SpectroscopyMarker(
                id: spectrum.id,
                normalizedPosition: point,
                visualStyle: SpectrumVisualStyle.resolve(index: spectrum.colorIndex),
                displayIndex: indexMap[spectrum.id] ?? (index + 1)
            )
        }
    }
}

extension GridDensity {
    var label: String {
        switch self {
        case .compact:
            "Compact"
        case .comfortable:
            "Comfortable"
        case .large:
            "Large"
        }
    }
}
