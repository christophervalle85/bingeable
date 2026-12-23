import SwiftUI

/// A message that drops in over the top of the screen and leaves by itself, or sooner with its
/// close button or a swipe up. Only time with the app open counts, so closing the app early shows
/// it again. With VoiceOver or Switch Control on, it stays until it is closed, because hearing it
/// and reaching its button take longer.
///
/// It would cover the Back button of a screen that has nothing else to leave it by, so such a
/// screen uses `keepsBackButtonClear()`.
struct DropInNotice: View {
    let text: String
    let identifier: String
    let dismiss: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlOn
    @State private var drag: CGFloat = 0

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
        DismissibleNotice(text: text, identifier: identifier, dismiss: dismiss)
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
            .onAppear { AccessibilityNotification.Announcement.post(important: text) }
            .task(id: timeLeft) {
                guard let timeLeft, (try? await Task.sleep(for: timeLeft)) != nil else { return }
                dismiss()
            }
    }
}

/// Whether a screen on top now has a Back button that a `DropInNotice` should stay below.
@Observable
final class NoticePlacement {
    fileprivate var screens = 0

    static let barHeight: CGFloat = 48

    /// Only an upright iPhone is so narrow that the message reaches the button.
    func topPadding(isNarrow: Bool) -> CGFloat {
        screens > 0 && isNarrow ? Self.barHeight : 0
    }
}

extension View {
    func keepsBackButtonClear() -> some View {
        modifier(BackButtonClearance())
    }
}

private struct BackButtonClearance: ViewModifier {
    @Environment(NoticePlacement.self) private var placement: NoticePlacement?

    func body(content: Content) -> some View {
        content
            .onAppear { placement?.screens += 1 }
            .onDisappear { placement?.screens -= 1 }
    }
}
