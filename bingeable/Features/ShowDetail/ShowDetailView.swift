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
                VStack(alignment: .leading, spacing: 20) {
                    if let sampleDate = viewModel.show.sampleSnapshotDate {
                        Text("Sample catalog · \(sampleDate.formatted(date: .abbreviated, time: .omitted))")
                            .font(.footnote)
                            .foregroundStyle(WatchGuide.muted)
                    }
                    ShowDetailCommitmentSection(viewModel: viewModel)

                    summary

                    VStack(alignment: .leading, spacing: 0) {
                        Divider()
                        ShowDetailSeasonGuideSection(viewModel: viewModel)
                        Divider()
                        ShowDetailWhereToWatchSection(viewModel: viewModel, selectedServices: selectedServices)
                    }

                    if viewModel.detailLookupFailed {
                        HStack {
                            Text("Show details couldn’t refresh.")
                                .foregroundStyle(WatchGuide.muted)
                            Spacer()
                            Button("Retry") {
                                Task { await viewModel.load(using: appContainer.showRepository, force: true) }
                            }
                        }
                        .font(.footnote)
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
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
    private var summary: some View {
        if !viewModel.show.overview.isEmpty {
            Text(viewModel.show.overview)
                .font(.body)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        } else if viewModel.isCheckingDetails {
            Text("A placeholder summary of typical length, standing in while the show's details load. It runs to about three lines.")
                .font(.body)
                .lineSpacing(4)
                .redacted(reason: .placeholder)
                .accessibilityLabel("Checking summary")
        } else {
            Text("No summary is listed.")
                .font(.body)
                .foregroundStyle(WatchGuide.muted)
        }
    }
}
