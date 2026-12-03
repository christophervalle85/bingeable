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

private struct AuthEntryView: View {
    @EnvironmentObject private var sessionManager: SessionManager

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "sparkle")
                    .font(.system(size: 56))
                    .foregroundStyle(WatchGuide.green)

                Text("Bingeable")
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))

                Text("Find a finished series or a full season to watch. Save the shows you’re waiting for.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)

                Button("Continue as Guest") {
                    sessionManager.enterGuestLocal()
                }
                .buttonStyle(.borderedProminent)

                NavigationLink("Sign In") {
                    SignInView()
                }

                NavigationLink("Create Account") {
                    SignUpView()
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WatchGuide.paper.ignoresSafeArea())
            .foregroundStyle(WatchGuide.ink)
            .navigationTitle("Welcome")
        }
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
    }
}
