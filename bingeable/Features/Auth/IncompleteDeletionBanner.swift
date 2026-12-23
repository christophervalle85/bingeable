import SwiftUI

/// Says once that an unfinished deletion was given up. It drops in over the top of the screen and
/// leaves by itself, or sooner with its close button or a swipe up. Only time with the app open
/// counts, so closing the app early shows it again. With VoiceOver or Switch Control on, it stays
/// until it is closed, because hearing it and reaching its button take longer.
struct IncompleteDeletionBanner: View {
    /// Where the screen under the message offers to delete the account again.
    enum DeleteAgain {
        case inSettings
        /// Settings can't be opened from "Choose your username", which has its own button.
        case below
    }

    let deleteAgain: DeleteAgain
    let dismiss: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlOn
    @State private var drag: CGFloat = 0

    static func text(_ deleteAgain: DeleteAgain) -> String {
        let place = switch deleteAgain {
        case .inSettings: "in Settings"
        case .below: "below"
        }
        return "Your account wasn\u{2019}t fully deleted, and some of your data may be missing. You can delete it again \(place)."
    }

    /// How long the message stays from now on, or nil if it doesn't leave by itself.
    static func timeLeft(isAppActive: Bool, usesAssistiveNavigation: Bool) -> Duration? {
        isAppActive && !usesAssistiveNavigation ? duration : nil
    }

    /// Enough to notice the message and read it at an unhurried pace.
    private static var duration: Duration {
#if DEBUG
        if AccountDeletionUITestScript(environment: ProcessInfo.processInfo.environment)?.options.contains("holdNotice") == true {
            return .seconds(120)
        }
#endif
        return .seconds(8)
    }

    private var timeLeft: Duration? {
        Self.timeLeft(isAppActive: scenePhase == .active, usesAssistiveNavigation: isVoiceOverOn || isSwitchControlOn)
    }

    var body: some View {
        DismissibleNotice(text: Self.text(deleteAgain), identifier: "incomplete-deletion", dismiss: dismiss)
            .background {
                // Only the card casts a shadow: on the whole view it would show through and gray it.
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(WatchGuide.paper)
                    .shadow(color: WatchGuide.ink.opacity(0.18), radius: 12, y: 4)
            }
            .foregroundStyle(WatchGuide.ink)
            // Any bigger, and it covers most of the screen.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .frame(maxWidth: 460)
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .offset(y: drag)
            .gesture(
                DragGesture()
                    .onChanged { drag = min($0.translation.height, 0) }
                    .onEnded { value in
                        if value.predictedEndTranslation.height < -30 {
                            dismiss()
                        } else {
                            withAnimation(.easeOut(duration: 0.2)) { drag = 0 }
                        }
                    }
            )
            .onAppear { AccessibilityNotification.Announcement.post(important: Self.text(deleteAgain)) }
            .task(id: timeLeft) {
                guard let timeLeft, (try? await Task.sleep(for: timeLeft)) != nil else { return }
                dismiss()
            }
    }
}
