import SwiftUI

/// A plain account of what the app keeps and where. It has to agree with
/// `PrivacyInfo.xcprivacy` and with what the sync services write: update all three together.
struct StoredDataView: View {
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

                heading("On this device")
                items([
                    "Your saved shows, and the shows you recently opened from Search",
                    "Your region and the streaming services you picked",
                    "A copy of your profile and photo, when you\u{2019}re signed in",
                    "Show details and artwork you\u{2019}ve already loaded, so pages open faster"
                ])
                paragraph("If your saved shows ever can\u{2019}t be opened and you choose Start fresh, the old ones stay in a file on this device that Bingeable no longer opens. That file is deleted when you delete the app, or when an account that\u{2019}s signed in on this device is deleted, here or on another device.")
                paragraph("As a guest, your saved shows and choices stay on this device. The app still gets an anonymous ID, with no name or email attached, so it can ask Bingeable\u{2019}s servers for show information.")

                heading("If you delete your account")
                paragraph("You can delete your account in Settings, under Account. That removes your account and everything listed under \u{201C}With your account\u{201D} from Bingeable\u{2019}s servers, right away and for good. Bingeable\u{2019}s servers keep the old account ID and the time it was deleted for about a day. This stops a device that\u{2019}s still signed in from saving to the deleted account.")
                paragraph("On this device, the account\u{2019}s saved shows, profile and photo are removed too. The last cached copies are cleared the next time you open the app. The shows you recently opened from Search stay on the device until you clear them in Search, and so does your region.")
                paragraph("If this device has a library that Bingeable couldn\u{2019}t open, deleting your account deletes that too, along with any shows in it from before you had an account. The app tells you before you delete. If the device was only too full to open it, or you deleted the account on another device, the library stays, and the account\u{2019}s shows are removed as soon as it opens.")
                paragraph("If a deletion stops partway, the app says \u{201C}Deletion didn\u{2019}t finish\u{201D} and lets you try again. If it still hasn\u{2019}t finished two hours after your last try, your account opens again once you\u{2019}re online, with whatever is left, and a short message says so. You can then delete it again in Settings.")

                heading("When you look something up")
                paragraph("Your searches, and the show and region for each page you open, are sent to Bingeable\u{2019}s servers to get the answer. Those requests carry your account ID, or an anonymous ID when you\u{2019}re a guest. They also arrive with your network (IP) address, which is used to limit abuse. To find shows by name, Bingeable\u{2019}s servers pass your search text to TMDB, without your account ID or IP address. Artwork loads from TMDB\u{2019}s image servers.")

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
