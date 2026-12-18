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

    @ScaledMetric(relativeTo: .largeTitle) private var stampSize = 56.0

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    intro
                    Spacer(minLength: 36)
                    actions
                }
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 40)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .authScreenBackground()
        .toolbar(.hidden, for: .navigationBar)
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                StampMark()
                    .frame(width: stampSize, height: stampSize)
                    .accessibilityHidden(true)
                Text(verbatim: "Bingeable")
                    .font(.system(.largeTitle, design: .serif).weight(.semibold))
                    .tracking(-1.2)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("auth-wordmark")
            }

            Text(verbatim: "Know when a show is ready to binge, and where to watch it.")
                .font(.system(.title3, design: .serif))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 20)

            VStack(alignment: .leading, spacing: 0) {
                benefit("checkmark.seal", "See when a season, or the whole series, has fully aired.")
                benefit("tv", "Find which services carry it in your region.")
                benefit("bookmark", "Save shows for later and find them waiting.")
            }
            .padding(.top, 28)
        }
    }

    private func benefit(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(WatchGuide.green)
                .frame(minWidth: 24)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) {
            Rectangle().fill(AuthStyle.hairline).frame(height: 1)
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
