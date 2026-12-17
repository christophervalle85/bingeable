import SwiftUI

/// Show Detail, opened from Discover, Search and Library. Reads the snapshot store from the
/// container so the screen's view model can start from a recently loaded copy of the show.
struct ShowDetailView: View {
    @EnvironmentObject private var appContainer: AppContainer
    let seedShow: Show

    init(seedShow: Show) {
        self.seedShow = seedShow
    }

    var body: some View {
        ShowDetailScreen(seedShow: seedShow, snapshots: appContainer.showDetailSnapshots)
    }
}

private struct ShowDetailScreen: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettings: ProfileSettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewModel: ShowDetailViewModel
    @State private var undo: ShowDetailShelfChange?

    private var profileScope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    private var selectedServices: Set<Int> {
        profileSettings.currentScope == profileScope ? profileSettings.currentSettings.subscribedProviderIDs : []
    }

    /// The view model is made once per screen; a fresh snapshot, if any, is read at that moment.
    init(seedShow: Show, snapshots: ShowDetailSnapshotStore) {
        _viewModel = StateObject(wrappedValue: ShowDetailViewModel(seedShow: seedShow, snapshots: snapshots))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ShowDetailHeroSection(viewModel: viewModel, undo: $undo)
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
            }
        }
        .background(WatchGuide.paper.ignoresSafeArea())
        .foregroundStyle(WatchGuide.ink)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("Bingeable")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let undo { ShowDetailUndoBar(change: undo, undo: $undo) }
        }
        .refreshReadiness(for: [viewModel.show]) {
            await viewModel.load(using: appContainer.showRepository)
        }
        .task(id: sessionManager.profileScopeIdentifier) {
            _ = profileSettings.load(scope: profileScope)
            undo = nil
        }
        .task {
            await viewModel.holdForReveal()
        }
        .task {
            await viewModel.loadWatchAvailability(using: appContainer.showRepository)
        }
        .refreshable {
            await viewModel.load(using: appContainer.showRepository, force: true)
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
