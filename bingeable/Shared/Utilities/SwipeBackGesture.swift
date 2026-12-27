import SwiftUI
import UIKit

/// Keeps swipe-to-go-back working on screens that hide the system back button (Show Detail draws
/// its own). UIKit turns the edge swipe off when the back button is hidden; this lets it start
/// whenever there is a screen to go back to and no transition is already running.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === interactivePopGestureRecognizer else { return true }
        return viewControllers.count > 1 && transitionCoordinator == nil
    }
}

extension View {
    /// Turns swipe-to-go-back off while this page is on top, for one that must ask first.
    func swipeBackDisabled(_ isDisabled: Bool) -> some View {
        background(SwipeBackSwitch(isDisabled: isDisabled).accessibilityHidden(true))
    }
}

private struct SwipeBackSwitch: UIViewControllerRepresentable {
    let isDisabled: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.isDisabled = isDisabled
    }

    final class Controller: UIViewController {
        var isDisabled = false {
            didSet { if navigation != nil { apply(isDisabled) } }
        }
        /// Set while the page is on top.
        private weak var navigation: UINavigationController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            navigation = navigationController
            apply(isDisabled)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            apply(false)
            navigation = nil
        }

        private func apply(_ isDisabled: Bool) {
            navigation?.interactivePopGestureRecognizer?.isEnabled = !isDisabled
            navigation?.interactiveContentPopGestureRecognizer?.isEnabled = !isDisabled
        }
    }
}
