import SwiftUI
import UIKit

/// A plain account of what the app keeps and where. It has to agree with
/// `PrivacyInfo.xcprivacy` and with what the sync services write: update all three together.
struct StoredDataView: View {
    @EnvironmentObject private var seasonAlerts: SeasonAlerts
    @EnvironmentObject private var libraryStore: LibraryStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "What Bingeable stores")
                    .font(.system(.largeTitle, design: .serif).weight(.semibold))
                    .tracking(-1)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("stored-data-heading")
                paragraph("Here is what Bingeable keeps, and where. It has no advertising, no analytics and no tracking.")
                    .padding(.top, 12)

                heading("With your account")
                paragraph("When you sign in, these are stored on Bingeable\u{2019}s servers, which run on Google Firebase, and are tied to your account:")
                items([
                    "Your email address and an account ID",
                    "Your username, name, bio and profile photo",
                    "Your favorite genres and the streaming services you picked",
                    "The shows you saved and the shelf each one is on"
                ])
                paragraph("Your password is handled by Firebase Authentication, and the app doesn\u{2019}t keep it. When you reset it, the new password passes through Bingeable\u{2019}s server, which doesn\u{2019}t keep it either.")
                paragraph("When you confirm or change your email, Bingeable\u{2019}s servers keep a record of the code for about a day: your account ID, scrambled copies of the code and the addresses involved, and when you asked for it.")
                paragraph("A scrambled record of an address that got a code stays for up to 30 days, even if you delete your account. It limits how many of these emails one address can get.")

                heading("On this device")
                items([
                    "Your saved shows, and the shows you recently opened from Search",
                    "Your region and the streaming services you picked",
                    "A copy of your profile and photo, when you\u{2019}re signed in",
                    "Show details and artwork you\u{2019}ve already loaded, so pages open faster",
                    "Which shows you opened in the last 8 days, so your Library can list what\u{2019}s new",
                    "Suggestions based on the last show you saved",
                    "When you tapped \u{201C}Not now\u{201D} on the card that asks you to confirm your email, with your account ID",
                    "After you ask for a password reset link: a scrambled copy of the address for up to 30 days, and once you sign in, your account ID for up to 30 more"
                ] + (seasonAlerts.isAvailable
                    ? ["The season alerts that arrived in the last week, and a random key that stands for this device"] : []))
                paragraph("If saved shows can\u{2019}t be opened, they may stay in a file on this device that Bingeable no longer opens. That file is deleted when you delete the app, or when an account that\u{2019}s signed in on this device is deleted, here or on another device.")
                paragraph("As a guest, your library is kept on this device"
                    + (seasonAlerts.isAvailable ? ", apart from the list kept while season alerts are on" : "")
                    + ". The IDs of shows you open or save are sent to Bingeable\u{2019}s servers to get show information. The app gets an anonymous ID for that, with no name or email attached.")

                if seasonAlerts.isAvailable { seasonAlertsPart }

                heading("If you delete your account")
                paragraph("You can delete your account in Settings, under Account. That removes your account and everything listed under \u{201C}With your account\u{201D} from Bingeable\u{2019}s servers, right away and for good. Bingeable\u{2019}s servers keep the old account ID and the time it was deleted for about a day. This stops a device that\u{2019}s still signed in from saving to the deleted account. If the account\u{2019}s address got a code for confirming or changing an email, the scrambled record of it stays for up to 30 days.")
                paragraph("On this device, the account\u{2019}s saved shows, profile and photo are removed too. The last cached copies are cleared the next time you open the app. The shows you recently opened from Search stay on the device until you clear them in Search, and so does your region.")
                paragraph("If this device has a library that Bingeable couldn\u{2019}t open, deleting your account deletes that too, along with any shows in it from before you had an account. The app tells you before you delete. If the device was only too full to open it, or you deleted the account on another device, the library stays, and the account\u{2019}s shows are removed as soon as it opens.")
                paragraph("If a deletion stops partway, the app says \u{201C}Deletion didn\u{2019}t finish\u{201D} and lets you try again. If it still hasn\u{2019}t finished two hours after your last try, your account opens again once you\u{2019}re online, with whatever is left, and a short message says so. You can then delete it again in Settings.")

                heading("When you look something up")
                paragraph("Your searches, the shows you open or save, and your region are sent to Bingeable\u{2019}s servers to get show information. Those requests carry your account ID, or an anonymous ID when you\u{2019}re a guest. They also arrive with your network (IP) address, which is used to limit abuse. Bingeable\u{2019}s servers pass your search text and show IDs to TMDB, without your account ID or IP address. Artwork loads directly from TMDB\u{2019}s image servers, which see your IP address.")

                heading("Tracking")
                paragraph("None. Bingeable doesn\u{2019}t follow you across other apps or websites, and it includes no advertising or analytics software.")
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(WatchGuide.ink)
        .background(WatchGuide.paper.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "Your data"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(WatchGuide.paper, for: .navigationBar)
    }

    @ViewBuilder
    private var seasonAlertsPart: some View {
        heading("Season alerts")
        paragraph("While season alerts are on, Bingeable\u{2019}s servers also keep:")
        items([
            "An ID for reaching this device",
            "Your time zone, so alerts arrive at 10 AM, and when you last opened Bingeable",
            "The alerts sent in the last 60 days, so you don\u{2019}t get one twice",
            "As a guest, your saved shows and when you saved each one, with no name or email"
        ])
        paragraph("If you\u{2019}re signed in, this is tied to your account, along with the time you last signed in. Your list of saved shows is sent too while alerts are on, but it isn\u{2019}t kept a second time, because your account already has it.")
        paragraph("Google and Apple deliver the alerts, so both receive an ID for this device, the text of each alert and which shows it\u{2019}s about. Google also gets this device\u{2019}s model, iOS version, language and time zone. Alerts can appear on your lock screen.")
        paragraph("Turning season alerts off in Bingeable deletes this, along with the ID Google uses to deliver them. If you\u{2019}re offline, that happens the next time you open Bingeable with a connection. Signing out or deleting your account does the same. "
            + Self.scrambledCode(isGuest: libraryStore.activeScopeID == LibraryStore.guestScopeID, deviceName: UIDevice.current.model)
            + " Google keeps an ID for this copy of the app.")
        paragraph("If you leave guest mode, your list stays, and so do the alerts, until someone signs in on this device or alerts are turned off.")
        paragraph("If you turn alerts off in your device\u{2019}s Settings, it\u{2019}s deleted the next time you open Bingeable with a connection. If you delete the app or stop opening it, it\u{2019}s deleted within 6 months, or 12 with an account. A random key and your account ID can stay on this device after you delete the app.")
    }

    /// An account's list of shows is never deleted by turning alerts off, so it can't be put back.
    static func scrambledCode(isGuest: Bool, deviceName: String) -> String {
        "After you turn alerts off, sign in or sign out, a scrambled code stays for about two days. It stops a late message from this \(deviceName) from "
            + (isGuest ? "putting your list back." : "turning alerts back on.")
            + " Deleting your account doesn\u{2019}t add one."
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(.title3, design: .serif).weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 30)
            .padding(.bottom, 8)
    }

    private func paragraph(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 10)
    }

    private func items(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle()
                        .fill(WatchGuide.green)
                        .frame(width: 5, height: 5)
                        // Lifts the dot from the baseline to the middle of the first line.
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 5 }
                        .accessibilityHidden(true)
                    Text(verbatim: line)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.bottom, 12)
    }
}
