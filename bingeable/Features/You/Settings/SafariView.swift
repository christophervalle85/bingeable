import SafariServices
import SwiftUI

/// A web page shown over Settings in Safari's in-app browser, which has its own Done button
/// and shares nothing with the app.
struct SafariView: UIViewControllerRepresentable {
    /// Lets a page be the item of a `fullScreenCover`.
    struct Page: Identifiable {
        let url: URL
        var id: URL { url }
    }

    let url: URL
    /// Called when Safari's Done is tapped, so the presenter can clear what it is showing.
    let onDone: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDone: onDone)
    }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .done
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {
        context.coordinator.onDone = onDone
    }

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        var onDone: () -> Void

        init(onDone: @escaping () -> Void) {
            self.onDone = onDone
        }

        /// Safari dismisses itself when Done is tapped. Clearing the presenter's state while
        /// that is still under way would dismiss the screen underneath as well, so it waits
        /// for the transition to end.
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            guard let transition = controller.transitionCoordinator else {
                onDone()
                return
            }
            transition.animate(alongsideTransition: nil) { [onDone] _ in onDone() }
        }
    }
}
