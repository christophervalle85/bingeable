import SwiftUI
import Testing
import UIKit
@testable import bingeable

@MainActor
struct DiscoverBrowseRailLifecycleTests {
    @Test func returningToAVisibleRailRestoresDemandWithoutScrolling() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let row = DiscoverBrowseManifest.Row(id: "genre-18", title: "Drama", count: 1,
                                             pages: [String(repeating: "a", count: 64)])
        var visible = false
        var requests = 0
        // Keep the page empty so returning to the same rail still requires a load.
        let host = UIHostingController(rootView: ScrollView {
            LazyVStack {
                DiscoverBrowseRail(row: row, generation: UUID(), progress: .init(), cards: [],
                                   width: 136, edge: 16, indexFailed: false,
                                   visibilityChanged: { visible = $0 },
                                   load: { _ in requests += 1 }) { _ in EmptyView() }
                Color.clear.frame(height: 1600)
            }
        })
        let navigation = UINavigationController(rootViewController: host)
        window.rootViewController = navigation
        window.isHidden = false
        try await waitFor { visible && requests > 0 }
        try #require(visible && requests > 0)

        navigation.pushViewController(UIViewController(), animated: false)
        try await waitFor { !visible }
        try #require(!visible)
        let requestsBeforeReturn = requests

        navigation.popViewController(animated: false)
        try await waitFor { visible && requests > requestsBeforeReturn }
        #expect(visible)
        #expect(requests > requestsBeforeReturn)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
    }
}
