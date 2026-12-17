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
