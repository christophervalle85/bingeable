import SwiftUI

/// Season chips and the selected season's episodes, open on the page.
struct ShowDetailSeasonsSection: View {
    @EnvironmentObject private var appContainer: AppContainer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var viewModel: ShowDetailViewModel
    let focusedSeason: AccessibilityFocusState<Int?>.Binding
    /// Seasons whose full list was asked for with "Show all".
    @State private var showAllSeasons: Set<Int> = []

    private var chips: [ShowDetailPresentation.SeasonChip] {
        ShowDetailPresentation.seasonChips(
            show: viewModel.show,
            episodesBySeason: viewModel.seasonEpisodesByNumber,
            verifiedSeasons: Set(viewModel.verifiedSeasons.map(\.number)),
            failedSeasons: viewModel.failedSeasons
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ShowDetailSectionTitle("Seasons")
            let chips = chips
            if chips.isEmpty {
                Text(viewModel.isCheckingDetails ? "Checking seasons…" : "No seasons are listed.")
                    .font(.subheadline)
                    .foregroundStyle(WatchGuide.muted)
            } else {
                SeasonChipRow(chips: chips, selected: viewModel.selectedSeasonNumber, focused: focusedSeason) { number in
                    Task { await viewModel.selectSeason(number, using: appContainer.showRepository) }
                }
                if let number = viewModel.selectedSeasonNumber,
                   let season = WatchGuideRelease.regularSeasons(for: viewModel.show).first(where: { $0.seasonNumber == number }) {
                    seasonContent(season)
                }
            }
        }
    }

    @ViewBuilder
    private func seasonContent(_ season: ShowSeason) -> some View {
        let number = season.seasonNumber
        let episodes = viewModel.seasonEpisodesByNumber[number]
        VStack(alignment: .leading, spacing: 4) {
            if let summary = ShowDetailPresentation.seasonSummary(season, episodes: episodes) {
                Text(summary)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WatchGuide.ink)
                    // The chip above shows the season; VoiceOver still hears which one.
                    .accessibilityLabel("Season \(number), \(summary)")
            }

            if viewModel.failedSeasons.contains(number) {
                HStack(spacing: 8) {
                    Text("Couldn’t load Season \(number)")
                        .foregroundStyle(WatchGuide.muted)
                    Text("·").foregroundStyle(WatchGuide.muted).accessibilityHidden(true)
                    Button("Retry") {
                        Task { await viewModel.selectSeason(number, using: appContainer.showRepository) }
                    }
                    .fontWeight(.semibold)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Retry Season \(number)")
                }
                .font(.subheadline)
            } else if let episodes {
                episodeList(episodes, season: number)
            } else {
                VStack(spacing: 0) {
                    ForEach(0..<ShowDetailPresentation.reservedRows(for: season), id: \.self) { _ in
                        EpisodeRowView.placeholder
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading Season \(number) episodes")
            }
        }
    }

    @ViewBuilder
    private func episodeList(_ episodes: [ShowEpisode], season: Int) -> some View {
        if episodes.isEmpty {
            Text("No episodes are listed yet.")
                .font(.subheadline)
                .foregroundStyle(WatchGuide.muted)
                .frame(minHeight: 44, alignment: .leading)
        } else {
            let rows = episodes.map { ShowDetailPresentation.episodeRow($0) }
            let visible = ShowDetailPresentation.visibleRows(rows, showAll: showAllSeasons.contains(season))
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.rows.enumerated()), id: \.element.id) { index, row in
                    VStack(spacing: 0) {
                        EpisodeRowView(row: row)
                        // The section's own divider follows the last row.
                        if row.id != visible.rows.last?.id || visible.hiddenCount > 0 {
                            Divider()
                        }
                    }
                    .id("\(season)-\(row.id)")
                    .transition(dropIn(at: index - ShowDetailPresentation.episodeRowLimit))
                }
            }
            if visible.hiddenCount > 0 {
                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.35)) {
                        _ = showAllSeasons.insert(season)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("Show all \(rows.count) episodes")
                        Image(systemName: "chevron.down")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .font(.subheadline.weight(.semibold))
                .transition(.opacity)
            }
        }
    }

    /// The rows past the first `episodeRowLimit` drop in one after another, as if unfolding from
    /// the button; the first rows (`position` < 0) never animate. Under Reduce Motion they fade.
    private func dropIn(at position: Int) -> AnyTransition {
        guard position >= 0 else { return .identity }
        guard !reduceMotion else { return .opacity }
        let delay = Double(min(position, 12)) * 0.03
        return AnyTransition.opacity
            .combined(with: .offset(y: -16))
            .animation(.smooth(duration: 0.35).delay(delay))
    }
}

/// Horizontally scrolling season chips. The selected chip is filled with ink.
private struct SeasonChipRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let chips: [ShowDetailPresentation.SeasonChip]
    let selected: Int?
    let focused: AccessibilityFocusState<Int?>.Binding
    let select: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(chips) { chip in
                        chipButton(chip)
                            .id(chip.number)
                            .accessibilityFocused(focused, equals: chip.number)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onAppear {
                if let selected { proxy.scrollTo(selected) }
            }
            // One that was only partly in sight moves all the way in.
            .onChange(of: selected) {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                    if let selected { proxy.scrollTo(selected) }
                }
            }
        }
    }

    private func chipButton(_ chip: ShowDetailPresentation.SeasonChip) -> some View {
        let isSelected = chip.number == selected
        // Side by side, the largest text would make the chip wider than the screen.
        let isStacked = dynamicTypeSize.isAccessibilitySize && chip.badge != nil
        let layout = isStacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 6))
        let shape = isStacked ? AnyShape(RoundedRectangle(cornerRadius: 24)) : AnyShape(Capsule())
        return Button {
            select(chip.number)
        } label: {
            layout {
                Text(chip.title)
                if let badge = chip.badge {
                    // A word rather than an icon, so it needs no explaining. VoiceOver hears it
                    // through the chip's value.
                    Text(badge)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(isSelected ? WatchGuide.paper.opacity(0.85) : WatchGuide.ink.opacity(0.7))
                }
                if let symbol = symbol(for: chip.state) {
                    Image(systemName: symbol)
                        .imageScale(.small)
                        .foregroundStyle(isSelected ? WatchGuide.paper : WatchGuide.muted)
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isSelected ? WatchGuide.paper : WatchGuide.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, isStacked ? 8 : 0)
            .frame(minHeight: 44)
            .background(isSelected ? WatchGuide.ink : Color.clear, in: shape)
            .overlay {
                let color = WatchGuide.ink.opacity(isSelected ? 0 : 0.22)
                if isStacked {
                    RoundedRectangle(cornerRadius: 24).strokeBorder(color)
                } else {
                    Capsule().strokeBorder(color)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(chip.title)
        .accessibilityValue(chip.stateDescription ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func symbol(for state: ShowDetailPresentation.SeasonChip.State) -> String? {
        switch state {
        // Complete and airing seasons carry no mark (VoiceOver still reads their state); upcoming
        // seasons say so in words.
        case .complete, .released, .airing, .upcoming: nil
        case .failed: "exclamationmark.triangle"
        }
    }
}

/// One episode: 16:9 still, "E3 · Title", air date and runtime. The summary stays hidden until
/// the row is tapped, so nothing is spoiled by scrolling past.
private struct EpisodeRowView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: ShowDetailPresentation.EpisodeRow
    @State private var isExpanded = false

    static let stillSize = CGSize(width: 112, height: 63)

    static var placeholder: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(WatchGuide.ink.opacity(0.08))
                .frame(width: stillSize.width, height: stillSize.height)
            VStack(alignment: .leading, spacing: 3) {
                Text("E1 · An episode title").font(.subheadline.weight(.semibold))
                Text("Jan 1, 2024 · 45 min").font(.caption)
            }
            .redacted(reason: .placeholder)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
    }

    var body: some View {
        if row.overview.isEmpty {
            content
                .accessibilityElement(children: .combine)
        } else {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { isExpanded.toggle() }
            } label: {
                content.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(isExpanded ? "Hides the episode summary" : "Shows the episode summary")
        }
    }

    private var content: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return layout {
            still
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(row.isAired ? WatchGuide.ink : WatchGuide.muted)
                    Text(row.detail)
                        .font(.caption)
                        .foregroundStyle(WatchGuide.muted)
                    if isExpanded {
                        Text(row.overview)
                            .font(.footnote)
                            .foregroundStyle(WatchGuide.ink)
                            .lineSpacing(2)
                            .padding(.top, 6)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !row.overview.isEmpty {
                    Image(systemName: "chevron.down")
                        .imageScale(.small)
                        .foregroundStyle(WatchGuide.muted)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.vertical, 10)
        .frame(minHeight: 44, alignment: .leading)
    }

    @ViewBuilder
    private var still: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        if row.isAired {
            // TMDB stills come in w92, w185 and w300; 185 px keeps the request on a listed size.
            WatchGuideArtwork(path: row.stillPath, pixelWidth: 185)
                .frame(width: Self.stillSize.width, height: Self.stillSize.height)
                .clipShape(shape)
                .accessibilityHidden(true)
        } else {
            // Unaired: a labelled empty frame keeps the titles aligned, with no image to suggest
            // it's out. VoiceOver hears "Airs …" from the row's date line instead.
            shape
                .strokeBorder(WatchGuide.ink.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .overlay {
                    VStack(spacing: 1) {
                        Text("Upcoming")
                            .font(.caption.weight(.bold))
                        if let date = row.upcomingDate {
                            Text(date)
                                .font(.caption2.weight(.bold))
                                .monospacedDigit()
                        }
                    }
                    .foregroundStyle(WatchGuide.ink.opacity(0.7))
                    .minimumScaleFactor(0.8)
                }
                .frame(width: Self.stillSize.width, height: Self.stillSize.height)
                .accessibilityHidden(true)
        }
    }
}
