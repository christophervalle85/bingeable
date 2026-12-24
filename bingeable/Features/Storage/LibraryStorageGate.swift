import SwiftUI

/// Shows the app once saved shows have somewhere to be read from. Until then, the choices.
struct LibraryStorageGate: View {
    @EnvironmentObject private var storage: LibraryStorage
    @EnvironmentObject private var sessionManager: SessionManager

    var body: some View {
        switch Self.screen(
            isOpen: storage.place != nil, problem: storage.problem, for: sessionManager.authState,
            deletion: sessionManager.accountDeletion
        ) {
        case .app:
            LaunchGateView()
        case .problem:
            StorageProblemView()
        case .nothingYet:
            // Until the device's first unlock. Nobody sees this for long.
            WatchGuide.paper
                .ignoresSafeArea()
                .preferredColorScheme(.light)
        }
    }

    enum Screen { case app, problem, nothingYet }

    static func screen(
        isOpen: Bool, problem: LibraryStorage.Problem?, for state: SessionManager.AuthState,
        deletion: SessionManager.AccountDeletionState
    ) -> Screen {
        if isOpen { return .app }
        guard problem != nil else { return .nothingYet }
        // "Deletion didn't finish" needs no library, and comes first: until it is settled, nobody
        // knows what the account still has.
        if case .signedIn = state, deletion == .unfinished { return .app }
        return .problem
    }
}

/// In a guest's Library while the earlier shows are missing from it.
struct EarlierShowsCard: View {
    let isKept: Bool
    let seeChoices: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "Your earlier shows couldn\u{2019}t be opened, so they\u{2019}re not listed here. "
                + (isKept ? "Shows you save now are kept." : "Shows you save now won\u{2019}t be kept."))
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-earlier-shows")
            Button(action: seeChoices) {
                Text(verbatim: "See your choices")
            }
            .buttonStyle(AuthTextButtonStyle())
            .accessibilityIdentifier("library-see-choices")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 2)
        .background(Color.white.opacity(0.5), in: shape)
        .overlay { shape.strokeBorder(AuthStyle.hairline) }
    }
}

extension LibraryStore.FailedChange {
    func message(deviceName: String) -> String {
        let whatFailed = switch kind {
        case .save: "Couldn\u{2019}t save this show."
        case .move: "Couldn\u{2019}t move this show."
        case .remove: "Couldn\u{2019}t remove this show."
        case .addGuestShows: "Couldn\u{2019}t add your shows."
        case .deleteGuestShows: "Couldn\u{2019}t delete the shows."
        }
        if kind == .addGuestShows || kind == .deleteGuestShows {
            return whatFailed + (isDeviceFull ? " Your \(deviceName) may be full." : "")
                + " You\u{2019}ll be asked again the next time you open Bingeable."
        }
        return whatFailed + (isDeviceFull ? " Your \(deviceName) may be full." : " Try again.")
    }
}

extension LibraryStorage.Recovery {
    /// Said once, when the library opens again for a guest.
    var message: String {
        if lostNewerShows, !hasEarlierShows {
            return "The shows you saved in the meantime couldn\u{2019}t be opened."
        }
        if lostNewerShows {
            return "Your earlier shows are back, but the ones you saved in the meantime couldn\u{2019}t be opened."
        }
        return switch newerShows {
        case 0: "Your earlier shows are back."
        case 1: "Your earlier shows are back, along with the one you saved in the meantime."
        default: "Your earlier shows are back, along with the \(newerShows) you saved in the meantime."
        }
    }
}
