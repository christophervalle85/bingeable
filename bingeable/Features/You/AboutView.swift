import SwiftUI

/// Credits. TMDB's terms ask for its logo and notice in an About or Credits section; JustWatch
/// is credited under Where to watch.
struct AboutView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: "About Bingeable")
                    .font(.system(.largeTitle, design: .serif))
                    .tracking(-1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("about-heading")

                Text(verbatim: "Credits")
                    .font(.system(.title2, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 10)

                Image("tmdb-credit-logo")
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 116)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(WatchGuide.ink, in: RoundedRectangle(cornerRadius: 3))
                    .accessibilityLabel(Text(verbatim: "The Movie Database"))
                    .accessibilityIdentifier("about-tmdb-logo")

                Text("This product uses the [TMDB API](https://www.themoviedb.org/) but is not endorsed or certified by TMDB.")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
                    .tint(WatchGuide.green)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("about-catalog-credit")
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
    }
}
