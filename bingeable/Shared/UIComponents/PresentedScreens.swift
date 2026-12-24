import UIKit

/// The sheets, covers and questions on top of the app's own screen, whoever opened them.
@MainActor
enum PresentedScreens {
    static var count: Int {
        windows.map { window in
            var count = 0
            var top = window.rootViewController?.presentedViewController
            while let screen = top {
                count += 1
                top = screen.presentedViewController
            }
            return count
        }.max() ?? 0
    }

    static var isTyping: Bool { windows.contains(where: isTyping) }

    private static var windows: [UIWindow] {
        UIApplication.shared.connectedScenes.flatMap { ($0 as? UIWindowScene)?.windows ?? [] }
    }

    private static func isTyping(in view: UIView) -> Bool {
        view.isFirstResponder && view is UITextInput || view.subviews.contains(where: isTyping)
    }
}
