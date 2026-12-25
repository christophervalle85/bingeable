import SwiftUI

/// What Bingeable is, its version, and where its data comes from. TMDB's terms ask for its logo
/// and notice in an About or Credits section; JustWatch is also credited under Where to watch.
struct AboutView: View {
    @ScaledMetric(relativeTo: .largeTitle) private var stampSize = 52.0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                identity
                    .padding(.bottom, 26)

                Text(verbatim: "Where the data comes from")
                    .font(.system(.title3, design: .serif).weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 4)

                tmdbCredit
                    .padding(.vertical, 18)
                    .overlay(alignment: .bottom) { hairline }

                justWatchCredit
                    .padding(.vertical, 18)
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "About"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
    }

    // MARK: Sections

    private var identity: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                StampMark()
                    .frame(width: stampSize, height: stampSize)
                    .accessibilityHidden(true)
                Text(verbatim: "Bingeable")
                    .font(.system(.largeTitle, design: .serif).weight(.semibold))
                    .tracking(-1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("about-heading")
            }
            Text(verbatim: "Know whether a show is ready to binge, and where it streams where you are.")
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: Self.versionText)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(WatchGuide.muted)
                .accessibilityIdentifier("about-version")
        }
    }

    private var tmdbCredit: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image("tmdb-credit-logo")
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
                .frame(width: 104)
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .background(WatchGuide.ink, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityLabel(Text(verbatim: "The Movie Database"))
                .accessibilityIdentifier("about-tmdb-logo")
            Text(verbatim: "Show details, seasons and artwork.")
                .font(.subheadline.weight(.semibold))
            Text("This product uses [TMDB](https://www.themoviedb.org/) and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB.")
                .font(.footnote)
                .foregroundStyle(WatchGuide.muted)
                .tint(WatchGuide.green)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("about-catalog-credit")
        }
    }

    private var justWatchCredit: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "JustWatch")
                .font(.headline)
            Text(verbatim: "Streaming availability in Where to watch.")
                .font(.subheadline.weight(.semibold))
            Link(destination: URL(string: "https://www.justwatch.com/")!) {
                Text(verbatim: "justwatch.com")
                    .font(.footnote)
            }
            .tint(WatchGuide.green)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("about-justwatch-credit")
    }

    private var hairline: some View {
        Rectangle().fill(WatchGuide.ink.opacity(0.16)).frame(height: 1)
    }

    // MARK: Version

    static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        guard let build = info?["CFBundleVersion"] as? String, !build.isEmpty else {
            return "Version \(version)"
        }
        return "Version \(version) (\(build))"
    }
}
