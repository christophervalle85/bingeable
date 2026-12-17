import SwiftUI

struct ShowDetailView: View {
    @EnvironmentObject private var appContainer: AppContainer
    @EnvironmentObject private var sessionManager: SessionManager
    @EnvironmentObject private var profileSettings: ProfileSettingsStore
    @StateObject private var viewModel: ShowDetailViewModel
    @State private var undo: ShowDetailShelfChange?

    private var profileScope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    private var selectedServices: Set<Int> {
        profileSettings.currentScope == profileScope ? profileSettings.currentSettings.subscribedProviderIDs : []
    }

    init(seedShow: Show) {
        _viewModel = StateObject(wrappedValue: ShowDetailViewModel(seedShow: seedShow))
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
                    if !viewModel.commitmentSeasons.isEmpty {
                        ShowDetailCommitmentSection(viewModel: viewModel)
                    }

                    if !viewModel.show.overview.isEmpty {
                        Text(viewModel.show.overview)
                            .font(.body)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        if !viewModel.releasedSeasons.isEmpty {
                            Divider()
                            ShowDetailSeasonGuideSection(viewModel: viewModel)
                        }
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
            await viewModel.loadWatchAvailability(using: appContainer.showRepository)
        }
        .refreshable {
            await viewModel.load(using: appContainer.showRepository, force: true)
            await viewModel.loadWatchAvailability(using: appContainer.showRepository, force: true)
        }
    }
}
