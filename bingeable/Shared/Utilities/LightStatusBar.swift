import ObjectiveC
import SwiftUI
import UIKit

/// White status-bar text while this view is in a window: Show Detail puts it behind its dark
/// cover and bar. When the view leaves the window (going back or switching tabs) the status bar
/// goes back to the app's dark text. The switch happens when the view joins or leaves the window,
/// so during a push or pop animation it changes at the end rather than with the slide.
///
/// Why it works this way: the app runs in light mode, and in this app only the window's root
/// SwiftUI controller decides the status bar style. It doesn't ask the tab or navigation
/// controllers below it, so `toolbarColorScheme` and a visible bar background leave the status
/// bar dark. SwiftUI offers no other way to set the style, so the first time an anchor joins a
/// window, `LightStatusBarRegistry` replaces the root controller class's `preferredStatusBarStyle`
/// getter with one that answers `.lightContent` for a window's root while an anchor is in that
/// window, and otherwise calls the original. Nothing about how the app starts changes.
struct LightStatusBar: UIViewRepresentable {
    func makeUIView(context: Context) -> LightStatusBarAnchor {
        LightStatusBarAnchor()
    }

    func updateUIView(_ anchor: LightStatusBarAnchor, context: Context) {}
}

/// An empty, non-interactive view whose presence in a window is the request.
final class LightStatusBarAnchor: UIView {
    private weak var previousWindow: UIWindow?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        LightStatusBarRegistry.anchors.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        previousWindow = window
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window { LightStatusBarRegistry.install(on: window) }
        if previousWindow !== window { LightStatusBarRegistry.refresh(previousWindow) }
        LightStatusBarRegistry.refresh(window)
    }
}

@MainActor
enum LightStatusBarRegistry {
    /// Weak, so an anchor that's gone stops counting without having to unregister.
    static let anchors = NSHashTable<LightStatusBarAnchor>.weakObjects()
    private static var patchedClasses: Set<ObjectIdentifier> = []

    /// Light only for a window's root controller, and only while an anchor is in that window.
    /// The replaced getter may also be reached by other hosting controllers (Swift generic
    /// classes can share one method list); this check is what keeps them on their own answer.
    static func wantsLight(_ controller: UIViewController) -> Bool {
        guard let window = controller.viewIfLoaded?.window, window.rootViewController === controller else {
            return false
        }
        return anchors.allObjects.contains { $0.window === window }
    }

    static func refresh(_ window: UIWindow?) {
        guard let root = window?.rootViewController else { return }
        UIView.animate(withDuration: 0.2) {
            root.setNeedsStatusBarAppearanceUpdate()
        }
    }

    /// Patches the root controller's class once. If the getter can't be found the status bar
    /// simply stays dark, as before.
    static func install(on window: UIWindow) {
        guard let root = window.rootViewController else { return }
        let rootClass: AnyClass = type(of: root)
        guard patchedClasses.insert(ObjectIdentifier(rootClass)).inserted else { return }
        let selector = #selector(getter: UIViewController.preferredStatusBarStyle)
        guard let method = class_getInstanceMethod(rootClass, selector) else { return }
        typealias Getter = @convention(c) (UIViewController, Selector) -> UIStatusBarStyle
        // The implementation the class uses today, its own or inherited; called for every
        // answer that isn't ours.
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let replacement: @convention(block) (UIViewController) -> UIStatusBarStyle = { controller in
            // UIKit asks on the main thread; anyone else gets the original answer, not a crash.
            guard Thread.isMainThread else { return original(controller, selector) }
            let light = MainActor.assumeIsolated { wantsLight(controller) }
            return light ? .lightContent : original(controller, selector)
        }
        class_replaceMethod(rootClass, selector, imp_implementationWithBlock(replacement), method_getTypeEncoding(method))
    }
}
