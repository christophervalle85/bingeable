import SwiftUI

/// A section heading on Show Detail's cream paper.
struct ShowDetailSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(WatchGuide.ink)
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}
