import SwiftUI

/// The show's summary, clamped to four lines with More when it runs longer.
struct ShowDetailSynopsisSection: View {
    @ObservedObject var viewModel: ShowDetailViewModel

    var body: some View {
        let overview = viewModel.show.overview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overview.isEmpty {
            ClampedText(text: overview, lineLimit: 4)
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

private struct ClampedText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String
    let lineLimit: Int
    @State private var isExpanded = false
    @State private var clampedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    private var isTruncated: Bool { fullHeight > clampedHeight + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            styled(Text(text))
                .lineLimit(isExpanded ? nil : lineLimit)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                    if !isExpanded { clampedHeight = height }
                }
                // The same text unclamped, measured out of sight, tells whether More is needed.
                .background(alignment: .topLeading) {
                    styled(Text(text))
                        .hidden()
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { fullHeight = $0 }
                }
            if isTruncated && !isExpanded {
                Button("More") {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { isExpanded = true }
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .accessibilityLabel("More summary")
            }
        }
    }

    private func styled(_ text: Text) -> some View {
        text
            .font(.body)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
    }
}
