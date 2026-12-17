import SwiftUI

struct DiscoverBrowseRail<Card: View>: View {
    private struct Demand: Equatable {
        let generation: UUID
        let index: Int
        let shouldLoad: Bool
    }

    let row: DiscoverBrowseManifest.Row
    let generation: UUID
    let progress: DiscoverBrowseViewModel.RowProgress
    let cards: [DiscoverCatalogCard]
    let width: CGFloat
    let edge: CGFloat
    let indexFailed: Bool
    let visibilityChanged: (Bool) -> Void
    let load: (Bool) async -> Void
    @ViewBuilder let card: (DiscoverCatalogCard) -> Card

    @State private var isVisible = false
    @State private var visibleEndIndex: Int?

    var body: some View {
        let index = progress.nextPageIndex
        let canLoad = row.pages.indices.contains(index)
        let shouldLoad = isVisible && canLoad && (cards.isEmpty || visibleEndIndex == index)

        if !cards.isEmpty || canLoad {
            VStack(alignment: .leading, spacing: 10) {
                Text(row.title)
                    .font(.system(.title2, design: .serif))
                    .fontWeight(.medium)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, edge)

                if cards.isEmpty {
                    pageStatus
                        .frame(minHeight: width * 1.5, alignment: .center)
                        .padding(.horizontal, edge)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(cards, id: \.show.id) { rowCard in
                                card(rowCard)
                                    .frame(width: width, alignment: .topLeading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if canLoad {
                                pageStatus
                                    .frame(minWidth: 48, minHeight: width * 1.5, alignment: .center)
                                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                                        if visible {
                                            visibleEndIndex = index
                                        } else if visibleEndIndex == index {
                                            visibleEndIndex = nil
                                        }
                                    }
                                    .id("discover-page-end-\(index)")
                            }
                        }
                    }
                    .contentMargins(.horizontal, edge, for: .scrollContent)
                    .scrollIndicators(.hidden)
                    .accessibilityIdentifier("discover-rail-\(row.id)")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("discover-section-\(row.id)")
            .onScrollVisibilityChange(threshold: 0.05) { visible in
                isVisible = visible
                visibilityChanged(visible)
            }
            .onDisappear {
                isVisible = false
                visibilityChanged(false)
            }
            .task(id: Demand(generation: generation, index: index, shouldLoad: shouldLoad)) {
                if shouldLoad, !Task.isCancelled { await load(false) }
            }
        }
    }

    @ViewBuilder
    private var pageStatus: some View {
        if indexFailed || progress.errorMessage != nil {
            VStack(spacing: 8) {
                Text(cards.isEmpty ? "Couldn’t load shows." : "Couldn’t load more shows.")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                if !indexFailed {
                    Button("Retry") { Task { await load(true) } }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                        .accessibilityLabel("Retry \(row.title)")
                        .accessibilityIdentifier("discover-retry-\(row.id)")
                }
            }
            .frame(maxWidth: width)
        } else {
            ProgressView()
                .accessibilityLabel("Loading \(row.title)")
                .accessibilityIdentifier("discover-loading-\(row.id)")
        }
    }
}
