import SwiftUI

struct LaunchGateView: View {
    @EnvironmentObject private var sessionManager: SessionManager

    var body: some View {
        switch sessionManager.authState {
        case .guestLocal, .signedIn:
            MainTabView()
        case .signedOut:
            AuthEntryView()
        }
    }
}

enum AuthRoute: Hashable {
    case signIn
    case signUp
}

/// The welcome screen: what the app does, then create an account, sign in, or go on as a guest.
private struct AuthEntryView: View {
    @State private var path: [AuthRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            WelcomeView(path: $path)
                .navigationDestination(for: AuthRoute.self) { route in
                    switch route {
                    case .signIn:
                        SignInView { path = [.signUp] }
                    case .signUp:
                        SignUpView { path = [.signIn] }
                    }
                }
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
    }
}

private struct WelcomeView: View {
    @EnvironmentObject private var sessionManager: SessionManager
    @Binding var path: [AuthRoute]

    @ScaledMetric(relativeTo: .title2) private var stampSize = 34.0

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    wordmark
                    WelcomePosterFan(width: min(proxy.size.width - 48, 460))
                        .padding(.top, 28)
                    headline
                        .padding(.top, 30)
                    Spacer(minLength: 32)
                    actions
                }
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .authScreenBackground()
        .toolbar(.hidden, for: .navigationBar)
    }

    /// The same stamp and wordmark as the app's header.
    private var wordmark: some View {
        HStack(spacing: 8) {
            StampMark()
                .frame(width: stampSize, height: stampSize)
                .accessibilityHidden(true)
            Text(verbatim: "Bingeable")
                .font(.title2.bold())
                .tracking(-1)
                .accessibilityIdentifier("auth-wordmark")
        }
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Is it ready to binge?")
                .font(.system(.largeTitle, design: .serif).weight(.semibold))
                .tracking(-1.2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("auth-headline")
            Text(verbatim: "See when a season or a whole series has aired, where it streams near you, and keep the rest waiting.")
                .font(.body)
                .foregroundStyle(WatchGuide.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                path = [.signUp]
            } label: {
                Text(verbatim: "Create account")
            }
            .buttonStyle(AuthPillButtonStyle(kind: .primary))
            .accessibilityIdentifier("auth-create-account")

            Button {
                path = [.signIn]
            } label: {
                Text(verbatim: "Sign in")
            }
            .buttonStyle(AuthPillButtonStyle(kind: .secondary))
            .accessibilityIdentifier("auth-sign-in")

            Button {
                sessionManager.enterGuestLocal()
            } label: {
                Text(verbatim: "Continue without an account")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WatchGuide.ink)
                    .underline(color: WatchGuide.ink.opacity(0.35))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("auth-guest")
        }
    }
}

/// Three sample posters fanned like cards on a table; the front one carries the caption the
/// app would show for it.
private struct WelcomePosterFan: View {
    let width: CGFloat

    private struct Card {
        let asset: String
        let angle: Double
        let offset: CGFloat
    }

    private let cards = [
        Card(asset: "sample-house-of-the-dragon", angle: -9, offset: -0.30),
        Card(asset: "sample-arcane", angle: 8, offset: 0.30),
        Card(asset: "sample-breaking-bad", angle: 0, offset: 0)
    ]

    private var posterWidth: CGFloat { min(width * 0.48, 210) }
    private var posterHeight: CGFloat { posterWidth * 1.5 }

    var body: some View {
        ZStack {
            ForEach(cards.indices, id: \.self) { index in
                poster(cards[index], isFront: index == cards.count - 1)
            }
        }
        .frame(width: width, height: posterHeight + 56)
        .accessibilityHidden(true)
    }

    private func poster(_ card: Card, isFront: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Image(card.asset)
            .resizable()
            .scaledToFill()
            .frame(width: posterWidth, height: posterHeight)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.5), lineWidth: 1) }
            .overlay(alignment: .bottomLeading) {
                if isFront {
                    caption
                }
            }
            .shadow(color: WatchGuide.ink.opacity(isFront ? 0.28 : 0.18), radius: isFront ? 16 : 10, y: 8)
            .rotationEffect(.degrees(card.angle))
            .offset(x: width * card.offset * 0.62, y: isFront ? -6 : 10)
    }

    private var caption: some View {
        Label {
            Text(verbatim: "Full series")
        } icon: {
            Image(systemName: "checkmark")
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(WatchGuide.green)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(WatchGuide.paper, in: Capsule())
        .padding(10)
    }
}
