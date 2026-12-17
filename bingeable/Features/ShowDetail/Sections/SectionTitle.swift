import SwiftUI

/// A section heading on Show Detail's cream paper, in the WatchGuide serif.
struct ShowDetailSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(.title3, design: .serif))
            .multilineTextAlignment(.leading)
            .foregroundStyle(WatchGuide.ink)
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}
