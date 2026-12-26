import SwiftUI

/// The app's way of telling someone that something happened: a message that drops in over the top
/// of the screen, moves nothing, and leaves by itself, or sooner with its close button or a swipe
/// up. Only time with the app open counts, so closing the app early shows it again.
///
/// It would cover the Back button of a screen that has nothing else to leave it by, so such a
/// screen uses `keepsBackButtonClear()`.
struct DropInNotice: View {
    let text: String
    let identifier: String
    /// Says something the person can't see on the screen. It stays until it is closed with
    /// VoiceOver or Switch Control on, because hearing it and reaching its button take longer.
    var isImportant = true
    let dismiss: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlOn
    @State private var drag: CGFloat = 0

    /// A line or two. Longer messages stay longer.
    static let shortLength = 80

    /// How long the message stays from now on, or nil if it doesn't leave by itself.
    static func timeLeft(
        for text: String, isImportant: Bool = true, isAppActive: Bool, usesAssistiveNavigation: Bool
    ) -> Duration? {
        guard isAppActive, !(isImportant && usesAssistiveNavigation) else { return nil }
#if DEBUG
        if AccountDeletionUITestScript(environment: ProcessInfo.processInfo.environment)?.options.contains("holdNotice") == true {
            return .seconds(120)
        }
#endif
        return .seconds(text.count > shortLength ? 8 : 5)
    }

    private var timeLeft: Duration? {
        Self.timeLeft(
            for: text, isImportant: isImportant,
            isAppActive: scenePhase == .active, usesAssistiveNavigation: isVoiceOverOn || isSwitchControlOn
        )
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

extension AnyTransition {
    /// How a message comes and goes. On its way out it can cross a Back button, so by then it no
    /// longer takes taps.
    static func dropIn(reduceMotion: Bool) -> AnyTransition {
        let look: AnyTransition = reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
        return look.combined(with: .modifier(active: TakesTaps(isOn: false), identity: TakesTaps(isOn: true)))
    }
}

private struct TakesTaps: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        content.allowsHitTesting(isOn)
    }
}

/// The message about what the person has just done, and where messages go on the screen on top now.
@Observable
final class AppNotices {
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        let text: String
    }

    /// One at a time: a new message takes the place of the last.
    private(set) var current: Notice?
    /// How many screens on top now have a Back button that a message should stay below.
    fileprivate var screens = 0

    static let barHeight: CGFloat = 48

    func show(_ text: String) {
        current = Notice(text: text)
    }

    func dismiss() {
        current = nil
    }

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
    @Environment(AppNotices.self) private var notices: AppNotices?

    func body(content: Content) -> some View {
        content
            .onAppear { notices?.screens += 1 }
            .onDisappear { notices?.screens -= 1 }
    }
}
