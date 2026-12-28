import SwiftUI

/// One line in Settings: an icon in a shared column, a title, and what sits at the trailing
/// edge. Icons and trailing marks are dropped at accessibility text sizes to leave the room
/// to the words.
struct SettingsRow: View {
    enum Accessory {
        /// Opens another page inside Settings.
        case push
        /// Opens something outside Settings: a browser view or another app.
        case external
        case none
    }

    let title: String
    let icon: String
    var accessory: Accessory = .push
    /// A short note at the trailing edge, such as "Not set".
    var value: String?
    /// How VoiceOver reads the note, when the short form doesn't read well aloud.
    var spokenValue: String?
    var isBusy = false
    /// For an action that can't be undone.
    var isDestructive = false
    /// For the person's own email as the title. It can be long, and is shown whole: the note goes
    /// under it when they don't fit side by side. The row needs a VoiceOver label of its own.
    var isAddress = false

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .foregroundStyle(isEnabled ? (isDestructive ? AuthStyle.error : WatchGuide.green) : WatchGuide.muted)
                    // Symbols differ in width; a shared column keeps the titles lined up.
                    .frame(width: 26)
                    .accessibilityHidden(true)
            }
            words
            if isBusy {
                ProgressView().controlSize(.small)
            } else if !typeSize.isAccessibilitySize, let symbol = accessorySymbol {
                Image(systemName: symbol)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WatchGuide.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 17)
        .contentShape(Rectangle())
    }

    /// Title and value side by side, or stacked when the text is large.
    @ViewBuilder
    private var words: some View {
        let isLarge = typeSize.isAccessibilitySize
        let title = Text(verbatim: isAddress ? title.wrappingAsAddress(isLargeText: isLarge, isAlone: true) : title)
            .font(isAddress ? .body : .body.weight(.semibold))
            .foregroundStyle(isEnabled ? (isDestructive ? AuthStyle.error : WatchGuide.ink) : WatchGuide.muted)
        if let value {
            let note = Text(verbatim: value)
                .font(.body.monospacedDigit())
                .foregroundStyle(WatchGuide.muted)
                .accessibilityLabel(Text(verbatim: spokenValue ?? value))
            let stacked = VStack(alignment: .leading, spacing: 4) {
                title
                note
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isLarge {
                stacked
            } else if isAddress {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        title.frame(maxWidth: .infinity, alignment: .leading)
                        note
                    }
                    stacked
                }
            } else {
                title.frame(maxWidth: .infinity, alignment: .leading)
                note
            }
        } else {
            title.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var accessorySymbol: String? {
        switch accessory {
        case .push: "chevron.forward"
        case .external: "arrow.up.right"
        case .none: nil
        }
    }
}

/// A titled group of rows with a divider between each pair.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title)
                .font(.system(.title3, design: .serif).weight(.semibold))
                .tracking(-0.3)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 30)
                .padding(.bottom, 2)
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    row
                    if row.id != rows.last?.id { Divider() }
                }
            }
        }
    }
}

/// A footnote under a row that reports what its last tap did.
struct SettingsRowNote: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.footnote)
            .foregroundStyle(WatchGuide.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 14)
    }
}
