import Testing
import UIKit
@testable import bingeable

/// Show Detail hides the system back button, which turns UIKit's edge swipe off by default.
@MainActor
struct SwipeBackGestureTests {
    @Test("Swipe-back can start when there's a screen to go back to, not on the root")
    func swipeBackNeedsAScreenBehind() throws {
        let root = UINavigationController(rootViewController: UIViewController())
        root.loadViewIfNeeded()
        let gesture = try #require(root.interactivePopGestureRecognizer)
        #expect(gesture.delegate === root)
        #expect(!root.gestureRecognizerShouldBegin(gesture))

        root.setViewControllers([UIViewController(), UIViewController()], animated: false)
        #expect(root.gestureRecognizerShouldBegin(gesture))
    }
}
