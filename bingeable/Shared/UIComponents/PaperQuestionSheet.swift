import SwiftUI

/// A question on a paper sheet as tall as its text, with its buttons under it.
struct PaperQuestionSheet<Actions: View>: View {
    let title: String
    let paragraphs: [String]
    /// Also names the title, with "-title" added.
    let identifier: String
    @ViewBuilder let actions: Actions

    @State private var height: CGFloat = 0
    @State private var position = ScrollPosition()
    @AccessibilityFocusState private var isTitleFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: title)
                    .font(.system(.title, design: .serif))
                    .tracking(-0.8)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isTitleFocused)
                    .accessibilityIdentifier("\(identifier)-title")
                ForEach(paragraphs, id: \.self) { paragraph in
                    Text(verbatim: paragraph)
                        .font(.body)
                        .foregroundStyle(WatchGuide.muted)
                        .padding(.top, paragraph == paragraphs.first ? 8 : 12)
                }
                VStack(spacing: 12) { actions }
                    .padding(.top, 24)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 32)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollPosition($position)
        .foregroundStyle(WatchGuide.ink)
        .tint(WatchGuide.green)
        .preferredColorScheme(.light)
        .presentationBackground(WatchGuide.paper)
        .presentationDetents([height > 0 ? .height(height) : .medium])
        .presentationDragIndicator(.visible)
        // Another question in the same sheet is read from its title.
        .onChange(of: title) {
            position.scrollTo(edge: .top)
            Task {
                // Moving VoiceOver focus while the sheet resizes can be dropped; wait for it to settle.
                try? await Task.sleep(for: .milliseconds(350))
                AccessibilityNotification.ScreenChanged().post()
                isTitleFocused = true
            }
        }
    }
}
