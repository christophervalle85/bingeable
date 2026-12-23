import SwiftUI

/// Says once that an unfinished deletion was given up.
struct IncompleteDeletionBanner: View {
    /// Where the screen under the message offers to delete the account again.
    enum DeleteAgain {
        case inSettings
        /// Settings can't be opened from "Choose your username", which has its own button.
        case below
    }

    let deleteAgain: DeleteAgain
    let dismiss: () -> Void

    static func text(_ deleteAgain: DeleteAgain) -> String {
        let place = switch deleteAgain {
        case .inSettings: "in Settings"
        case .below: "below"
        }
        return "Your account wasn\u{2019}t fully deleted, and some of your data may be missing. You can delete it again \(place)."
    }

    var body: some View {
        DropInNotice(text: Self.text(deleteAgain), identifier: "incomplete-deletion", dismiss: dismiss)
    }
}
