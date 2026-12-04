import SwiftUI

extension View {
    func refreshReadiness(for shows: [Show], perform update: @escaping @MainActor () async -> Void) -> some View {
        refreshReadiness(
            at: Set(shows.compactMap { WatchGuideRelease.evidenceExpiry($0) }),
            onActivation: update,
            onDeadline: update
        )
    }

    func refreshReadiness(
        at deadlines: Set<Date>,
        onActivation: @escaping @MainActor () async -> Void,
        onDeadline: @escaping @MainActor () async -> Void
    ) -> some View {
        modifier(ReadinessRefresh(deadlines: deadlines, onActivation: onActivation, onDeadline: onDeadline))
    }
}

private struct ReadinessRefresh: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false
    @State private var elapsedDeadline: Date?
    @State private var handledDeadline: Date?

    let deadlines: Set<Date>
    let onActivation: @MainActor () async -> Void
    let onDeadline: @MainActor () async -> Void

    private struct Schedule: Equatable {
        let active: Bool
        let deadlines: Set<Date>
    }

    private struct Check: Equatable {
        let active: Bool
        let elapsedDeadline: Date?
    }

    func body(content: Content) -> some View {
        let active = isVisible && scenePhase == .active
        content
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .task(id: Check(active: active, elapsedDeadline: elapsedDeadline)) {
                guard active else { return }
                if let elapsedDeadline, elapsedDeadline != handledDeadline {
                    handledDeadline = elapsedDeadline
                    await onDeadline()
                } else {
                    await onActivation()
                }
            }
            .task(id: Schedule(active: active, deadlines: deadlines)) {
                guard active else { return }
                let start = Date.now

                // Each future deadline triggers once. An unchanged expired snapshot never reschedules work.
                for deadline in deadlines.sorted() where deadline > start {
                    try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                    guard !Task.isCancelled else { return }
                    elapsedDeadline = deadline
                }
            }
    }
}
