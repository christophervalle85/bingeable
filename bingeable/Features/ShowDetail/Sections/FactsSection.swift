import SwiftUI

/// Years aired, seasons, verified episodes and listed runtime, then the TMDB rating. Every slot
/// is present from the reveal, so nothing below moves when the seasons settle.
struct ShowDetailFactsSection: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var viewModel: ShowDetailViewModel

    var body: some View {
        let facts = ShowFacts(
            show: viewModel.show,
            releasedSeasons: viewModel.releasedSeasons,
            commitmentSeasons: viewModel.commitmentSeasons,
            isChecking: viewModel.isCheckingDetails
        )
        VStack(alignment: .leading, spacing: 16) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    cells(facts)
                }
            } else {
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 14) {
                    let cells = cellData(facts)
                    GridRow { cell(cells[0]); cell(cells[1]) }
                    GridRow { cell(cells[2]); cell(cells[3]) }
                }
            }
            if let rating = facts.rating {
                ratingLine(rating)
            }
        }
    }

    private struct Cell {
        let value: String?
        let label: String
        let checking: Bool
    }

    private func cellData(_ facts: ShowFacts) -> [Cell] {
        let commitment = facts.commitment.value
        return [
            Cell(value: facts.yearsAired.value, label: "Aired", checking: facts.yearsAired == .checking),
            Cell(value: facts.seasonCount.value.map { $0.formatted() }, label: facts.seasonCount.value == 1 ? "Season" : "Seasons",
                 checking: facts.seasonCount == .checking),
            Cell(value: commitment.map { $0.episodes.formatted() },
                 label: commitment.map { "Episodes · \($0.header)" } ?? "Verified episodes",
                 checking: facts.commitment == .checking),
            Cell(value: commitment?.runtimeMinutes.map { ShowDetailPresentation.runtime(minutes: $0) }, label: "Listed runtime",
                 checking: facts.commitment == .checking)
        ]
    }

    @ViewBuilder
    private func cells(_ facts: ShowFacts) -> some View {
        ForEach(Array(cellData(facts).enumerated()), id: \.offset) { _, data in
            cell(data)
        }
    }

    private func cell(_ data: Cell) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(data.value ?? "—")
                .font(.system(.title3, design: .serif))
                .monospacedDigit()
                .foregroundStyle(data.value == nil ? WatchGuide.muted : WatchGuide.ink)
                // Values change outside any animation (a refresh just publishes them), so the
                // transition needs its own. Reduce Motion gets a cross-fade instead of rolling digits.
                .contentTransition(reduceMotion ? .opacity : .numericText())
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.45), value: data.value)
            Text(data.label)
                .font(.caption)
                .foregroundStyle(WatchGuide.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(data.label)
        .accessibilityValue(data.value ?? (data.checking ? "Checking" : "Unknown"))
    }

    private func ratingLine(_ rating: RatingSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "star.fill")
                .imageScale(.small)
                .foregroundStyle(WatchGuide.muted)
            Text("\(Text(rating.score()).fontWeight(.semibold).foregroundStyle(WatchGuide.ink)) · TMDB user score · \(rating.compactCount()) \(rating.count == 1 ? "rating" : "ratings")")
                .foregroundStyle(WatchGuide.muted)
        }
        .font(.subheadline)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rating.accessibilityText())
    }
}
