import SwiftUI

/// Show Detail, opened from Discover, Search and Library. Reads the snapshot store from the
/// container so the screen's view model can start from a recently loaded copy of the show.
struct ShowDetailView: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var regionSettings: RegionSettings
    let seedShow: Show

    init(seedShow: Show) {
        self.seedShow = seedShow
    }

    var body: some View {
        ShowDetailScreen(
            seedShow: seedShow,
            snapshots: appContainer.showDetailSnapshots,
            region: regionSettings.effectiveRegion
        )
    }
}

private struct ShowDetailScreen: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettings: ProfileSettingsStore
    @EnvironmentObject private var regionSettings: RegionSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel: ShowDetailViewModel
    @State private var undo: ShowDetailShelfChange?
    /// The scroll view's height and the bars' height above it, for sizing the cover.
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss
    @State private var viewport = Viewport()
    /// The cover's laid-out height (it grows past its minimum at large text sizes).
    @State private var heroHeight: CGFloat = 0
    /// True once the cover has scrolled under the navigation bar, which then turns solid and
    /// shows the show's name.
    @State private var barProgress: CGFloat = 0
    /// How far the cover colour runs below the navigation bar, so the back button isn't sitting
    /// on the bar's bottom edge.
    private static let barExtension: CGFloat = 6
    /// The cover's bottom-edge colour, which the bar takes on past the cover. Ink until known.
    @State private var barColor: Color?
    /// The system refresh spinner sits behind the cover, so the cover shows its own.
    @State private var isRefreshing = false

    private nonisolated struct Viewport: Equatable {
        var width: CGFloat = 0
        var height: CGFloat = 0
        var topInset: CGFloat = 0
    }

    /// The cover's picture, as the cover itself loads it.
    private var coverSource: WatchGuideArtwork.Source {
        ShowDetailCoverImage.source(
            path: viewModel.heroArtworkPath,
            isBackdrop: viewModel.heroArtworkIsBackdrop,
            width: viewport.width,
            scale: displayScale
        )
    }

    /// About 0.6 of the screen, within limits that keep phones in landscape and iPads sensible.
    private var coverHeight: CGFloat {
        min(max(viewport.height * 0.6, 380), 720)
    }

    private var profileScope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    private var selectedServices: Set<Int> {
        profileSettings.currentScope == profileScope ? profileSettings.currentSettings.subscribedProviderIDs : []
    }

    /// The view model is made once per screen; a fresh snapshot, if any, is read at that moment.
    /// `region` seeds it once; later changes reach it through `regionDidChange`.
    init(seedShow: Show, snapshots: ShowDetailSnapshotStore, region: String) {
        _viewModel = StateObject(wrappedValue: ShowDetailViewModel(seedShow: seedShow, snapshots: snapshots, region: region))
    }

    /// Loads with the app-wide Retry-After hold, shared with the Library's refreshes.
    private func load(force: Bool = false) async {
        viewModel.retryHold = appContainer.retryAfterHold
        await viewModel.load(using: appContainer.showRepository, force: force)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ShowDetailHeroSection(
                    viewModel: viewModel,
                    undo: $undo,
                    coverHeight: coverHeight,
                    topInset: viewport.topInset,
                    isRefreshing: isRefreshing
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heroHeight = $0 }
                let order = ShowDetailPresentation.sectionOrder(
                    hasCast: viewModel.show.cast?.isEmpty == false,
                    hasFooter: ShowDetailFooterSection.hasContent(viewModel)
                )
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(order, id: \.self) { section in
                        sectionView(section)
                            .padding(.vertical, section == .whereToWatch ? 6 : 18)
                        if section != order.last {
                            Divider()
                        }
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
                // The opening hold: everything below the cover stays invisible, untappable and
                // out of VoiceOver until the data is in (or the time limit passes), then appears
                // at once. Only the opacity animates, so no section slides into place.
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25)) { content in
                    content.opacity(viewModel.isRevealed ? 1 : 0)
                }
                .allowsHitTesting(viewModel.isRevealed)
                .accessibilityHidden(!viewModel.isRevealed)
                // Outside the hold's fade, so the dark screen background never shows through.
                .background(WatchGuide.paper)
            }
        }
        .onGeometryChange(for: Viewport.self) { proxy in
            Viewport(
                width: proxy.size.width,
                height: proxy.size.height + proxy.safeAreaInsets.top,
                topInset: proxy.safeAreaInsets.top
            )
        } action: { viewport = $0 }
        // Follows the finger rather than animating on its own: the bar's colour builds up as the
        // cover's dark bottom edge slides under it.
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            ShowDetailCoverTint.barProgress(
                scrolled: geometry.contentOffset.y + geometry.contentInsets.top,
                coverHeight: heroHeight
            )
        } action: { _, progress in
            barProgress = progress
        }
        // Over the cover the bar is clear: no title, light controls, and no edge blur on the
        // image. Past it, the bar takes the colour of the cover's bottom edge with the show's name
        // in white, so the cover seems to scroll straight into the bar.
        .scrollEdgeEffectHidden(true, for: .top)
        // The bar's colour carries on a few points below it.
        .safeAreaInset(edge: .top, spacing: 0) {
            (barColor ?? WatchGuide.ink)
                .opacity(barProgress)
                .frame(height: Self.barExtension)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // Dark above the middle, so pulling down past the cover shows the cover's colour (and the
        // clear bar's light back button stays readable); paper below for the end of the page.
        .background {
            VStack(spacing: 0) {
                WatchGuide.ink
                WatchGuide.paper
            }
            .ignoresSafeArea()
        }
        .foregroundStyle(WatchGuide.ink)
        // The clock and icons sit on the dark cover, then on the dark bar: white for the whole
        // screen, back to dark when it's left.
        .background(LightStatusBar().frame(width: 0, height: 0).accessibilityHidden(true))
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground((barColor ?? WatchGuide.ink).opacity(barProgress), for: .navigationBar)
        .toolbarBackgroundVisibility(barProgress > 0 ? .visible : .hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        // The system's glass back button stood out as a pale disc on the dark bar; this one is a
        // white chevron that blends in (swipe-back stays on, see SwipeBackGesture.swift).
        .navigationBarBackButtonHidden(true)
        .keepsBackButtonClear()
        // The screen keeps its name for VoiceOver and the back menu; only the visible title waits
        // until the cover has scrolled away.
        .navigationTitle(viewModel.show.name)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                ShowDetailBackButton(coverShade: 1 - barProgress) { dismiss() }
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .principal) {
                Text(viewModel.show.name)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .opacity(barProgress)
                    .accessibilityHidden(barProgress < 1)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let undo { ShowDetailUndoBar(change: undo, undo: $undo) }
        }
        .refreshReadiness(for: [viewModel.show]) {
            await load()
        }
        .task(id: sessionManager.profileScopeIdentifier) {
            _ = profileSettings.load(scope: profileScope)
            undo = nil
        }
        .task {
            await viewModel.holdForReveal()
        }
        .task(id: coverSource) {
            barColor = await ShowDetailCoverTint.barColor(for: coverSource)
        }
        .task {
            await viewModel.loadWatchAvailability(using: appContainer.showRepository)
        }
        // Picking another region in the You tab while this screen is open (it stays in the
        // navigation stack) updates Where to watch without reopening the show. The first run
        // matches the region the screen opened with and does nothing.
        .task(id: regionSettings.effectiveRegion) {
            await viewModel.regionDidChange(to: regionSettings.effectiveRegion, using: appContainer.showRepository)
        }
        .refreshable {
            isRefreshing = true
            defer { isRefreshing = false }
            await load(force: true)
            await viewModel.loadWatchAvailability(using: appContainer.showRepository, force: true)
        }
    }

    @ViewBuilder
    private func sectionView(_ section: ShowDetailSection) -> some View {
        switch section {
        case .facts:
            ShowDetailFactsSection(viewModel: viewModel)
        case .synopsis:
            ShowDetailSynopsisSection(viewModel: viewModel)
        case .whereToWatch:
            ShowDetailWhereToWatchSection(viewModel: viewModel, selectedServices: selectedServices)
        case .seasons:
            ShowDetailSeasonsSection(viewModel: viewModel)
        case .cast:
            ShowDetailCastSection(cast: viewModel.show.cast ?? [])
        case .footer:
            ShowDetailFooterSection(viewModel: viewModel)
        }
    }
}

/// A white chevron. Over the cover it sits on a small dark circle so it reads on bright pictures;
/// the circle fades out (`coverShade` 1 → 0) as the bar takes on the cover's colour.
private struct ShowDetailBackButton: View {
    let coverShade: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(.black.opacity(0.32 * coverShade)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back")
    }
}
