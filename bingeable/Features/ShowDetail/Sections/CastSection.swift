import SwiftUI

/// Top-billed cast in a horizontal row. Only shown when the detail lists cast.
struct ShowDetailCastSection: View {
    @ScaledMetric(relativeTo: .subheadline) private var cardWidth = 92.0
    let cast: [CastMember]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ShowDetailSectionTitle("Cast")
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(cast) { member in
                        card(member)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func card(_ member: CastMember) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            portrait(member)
                .frame(width: cardWidth, height: cardWidth * 1.3)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            Text(member.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WatchGuide.ink)
                .lineLimit(2)
            if let character = member.character {
                Text(character)
                    .font(.caption)
                    .foregroundStyle(WatchGuide.muted)
                    .lineLimit(2)
            }
        }
        .frame(width: cardWidth, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(member.character.map { "\(member.name), as \($0)" } ?? member.name)
    }

    @ViewBuilder
    private func portrait(_ member: CastMember) -> some View {
        if let path = member.profilePath {
            // w185 is one of TMDB's profile sizes.
            WatchGuideArtwork(path: path, pixelWidth: 185)
        } else {
            ZStack {
                Rectangle().fill(WatchGuide.green.opacity(0.12))
                Image(systemName: "person.fill")
                    .font(.title2)
                    .foregroundStyle(WatchGuide.muted)
            }
        }
    }
}
