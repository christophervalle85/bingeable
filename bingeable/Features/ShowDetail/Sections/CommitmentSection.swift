import SwiftUI

/// Verified episodes and listed runtime for the seasons the status line describes. Always
/// present, so nothing below it moves when the seasons settle.
struct ShowDetailCommitmentSection: View {
    @ObservedObject var viewModel: ShowDetailViewModel

    var body: some View {
        let slot = ShowDetailPresentation.commitment(viewModel.commitmentSeasons, isChecking: viewModel.isCheckingDetails)
        let summary = slot.value
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(header(for: slot))
                .font(.caption.weight(.semibold))
                .foregroundStyle(WatchGuide.muted)
            HStack(alignment: .top, spacing: 18) {
                metric(summary.map { $0.episodes.formatted() }, label: "Episodes", slot: slot)
                metric(summary?.runtimeMinutes.map(ShowDetailPresentation.runtime(minutes:)), label: "Listed runtime", slot: slot)
            }
            Divider()
        }
    }

    private func header(for slot: ShowDetailSlot<ShowDetailPresentation.Commitment>) -> String {
        switch slot {
        case .checking: "Checking seasons…"
        case let .known(summary): summary.header
        case .unknown: "Seasons not confirmed"
        }
    }

    private func metric(_ value: String?, label: String, slot: ShowDetailSlot<ShowDetailPresentation.Commitment>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value ?? "—")
                .font(.system(.title2, design: .serif))
                .foregroundStyle(value == nil ? WatchGuide.muted : WatchGuide.ink)
                .accessibilityHidden(true)
            Text(label).font(.caption).foregroundStyle(WatchGuide.muted)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? (slot == .checking ? "Checking" : "Unknown"))
    }
}
