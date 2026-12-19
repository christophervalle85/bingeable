import SwiftUI

/// Lays its children out left to right, starting a new row when the next one doesn't fit.
/// A child wider than the row is offered the row's width, so its text wraps inside it.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        arrange(subviews, maxWidth: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let frames = arrange(subviews, maxWidth: bounds.width).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrange(_ subviews: Subviews, maxWidth: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            size.width = min(size.width, maxWidth)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (frames, CGSize(width: usedWidth, height: frames.isEmpty ? 0 : y + rowHeight))
    }
}

/// Favorite genres as small outlined tags, read by VoiceOver as one line.
struct ProfileGenreTags: View {
    let ids: [Int]

    private var names: [String] {
        ids.compactMap(ProfileGenreOption.name(for:))
    }

    var body: some View {
        FlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(ids, id: \.self) { id in
                if let name = ProfileGenreOption.name(for: id) {
                    Text(verbatim: name)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(WatchGuide.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .overlay { Capsule().strokeBorder(WatchGuide.ink.opacity(0.24)) }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: names)))
    }

    static func accessibilityLabel(for names: [String]) -> String {
        "Favorite genres: " + names.joined(separator: ", ")
    }
}

/// A bio as the profile shows it: plain text (never Markdown), at most three lines, and
/// clipped so stacked accent marks can't draw over what is around it.
struct ProfileBioText: View {
    let bio: String

    var body: some View {
        Text(verbatim: bio)
            .font(.subheadline)
            .foregroundStyle(WatchGuide.muted)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .clipped()
    }
}

/// A genre to pick or unpick: ink-filled with a check when picked.
struct GenreChip: View {
    let genre: ProfileGenreOption
    let isSelected: Bool
    let identifier: String
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .accessibilityHidden(true)
                }
                Text(verbatim: genre.name)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.subheadline.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(isSelected ? WatchGuide.paper : WatchGuide.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .background {
                Capsule().fill(isSelected ? WatchGuide.ink : Color.white.opacity(0.5))
            }
            .overlay {
                if !isSelected { Capsule().strokeBorder(WatchGuide.ink.opacity(0.22)) }
            }
            // A 36 pt chip with 4 pt of tappable margin keeps the 44 pt target.
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: isSelected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: genre.name))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(identifier)
    }
}
