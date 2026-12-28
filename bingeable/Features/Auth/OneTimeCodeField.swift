import SwiftUI

/// An eight-digit code drawn as two groups of four over one real text field, so the keyboard
/// can fill it and VoiceOver reads it as a single field.
struct OneTimeCodeField: View {
    @Binding var code: String
    /// Dims the digits while the code is checked. The keyboard stays up.
    var isLocked = false
    var hasError = false
    var identifier = "reset-code"
    let focus: FocusState<Bool>.Binding

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title2) private var cellHeight = 54.0

    private static let groupLength = PasswordResetModel.codeLength / 2

    var body: some View {
        // Eight digits don't fit on one line at the largest sizes.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 14))
        layout {
            group(startingAt: 0)
            group(startingAt: Self.groupLength)
        }
        .opacity(isLocked ? 0.5 : 1)
        .accessibilityHidden(true)
        .overlay { field }
        .contentShape(Rectangle())
        .onTapGesture { focus.wrappedValue = true }
    }

    /// Its own text and cursor are clear; the cells show the digits. A tap only reaches it
    /// while it's empty, for the Paste menu: later taps focus it with the cursor at the end,
    /// where the next digit is drawn.
    private var field: some View {
        TextField("", text: $code)
            .textContentType(.oneTimeCode)
            .keyboardType(.numberPad)
            .font(.title)
            .foregroundStyle(.clear)
            .tint(.clear)
            .focused(focus)
            .accessibilityLabel(Text(verbatim: "8-digit code"))
            .speechSpellsOutCharacters()
            .accessibilityIdentifier(identifier)
            // Along the bottom, so making room for the keyboard keeps both rows in view.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(code.isEmpty)
    }

    private func group(startingAt start: Int) -> some View {
        HStack(spacing: 5) {
            ForEach(start..<(start + Self.groupLength), id: \.self) { cell(at: $0) }
        }
    }

    private func cell(at index: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let digits = Array(code)
        let isNext = focus.wrappedValue && !isLocked && index == min(digits.count, PasswordResetModel.codeLength - 1)
        return Text(verbatim: index < digits.count ? String(digits[index]) : " ")
            .font(.title2.weight(.semibold).monospacedDigit())
            .foregroundStyle(WatchGuide.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, minHeight: min(cellHeight, 84))
            .background(Color.white.opacity(0.5), in: shape)
            .overlay {
                shape.strokeBorder(
                    isNext ? WatchGuide.green : hasError ? AuthStyle.error : WatchGuide.ink.opacity(0.22),
                    lineWidth: isNext ? 2 : 1
                )
            }
    }
}
