import SwiftUI

extension EditProfileModel: Identifiable {}

/// Photo, name and bio for a signed-in account (see `ProfileForm`). Favorite genres are picked on
/// the You tab. It covers the whole screen, sliding in from the leading edge (a fade with Reduce Motion).
///
/// Nothing is saved until Save. Cancel discards the draft. Swiping the page back toward the
/// leading edge, or the VoiceOver escape gesture, asks first when there are unsaved edits.
/// Nothing closes it while a save is running, and it closes on its own if the account
/// changes while it is open.
struct EditProfilePanel: View {
    @Bindable var model: EditProfileModel
    /// Removes the panel once its closing animation has finished.
    let close: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var displayScale
    @AccessibilityFocusState private var isTitleFocused: Bool

    /// A drag of the page toward the leading edge. Resets on its own when the drag ends or
    /// the system cancels it.
    private struct PageDrag {
        /// Set on the first movement: true when it runs sideways, so scrolling is left alone.
        var isHorizontal: Bool?
        var offset: CGFloat = 0
    }

    @State private var isShown = false
    @State private var isClosing = false
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.32, bounce: 0)))
    private var drag = PageDrag()
    @FocusState private var focusedField: ProfileForm.Field?
    @State private var confirmingDiscard = false

    private var currentScope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    private var hairline: some View {
        Rectangle()
            .fill(WatchGuide.ink.opacity(0.14))
            .frame(height: 1 / displayScale)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing
            page
                .background {
                    WatchGuide.paper
                        // Only seen while the page is dragged aside.
                        .shadow(color: .black.opacity(drag.offset < 0 ? 0.18 : 0), radius: 20, x: 6, y: 0)
                        .ignoresSafeArea()
                }
                .offset(x: reduceMotion ? 0 : (isShown ? drag.offset : -(width + 24)))
                .opacity(reduceMotion && !isShown ? 0 : 1)
                .simultaneousGesture(swipeToClose(width: width))
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape, requestClose)
        }
        .tint(WatchGuide.green)
        .onAppear(perform: animateIn)
        .onChange(of: currentScope) {
            if model.shouldClose(currentScope: currentScope) { animateOut() }
        }
        .confirmationDialog(
            Text(verbatim: "Discard your changes?"),
            isPresented: $confirmingDiscard,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                guard !model.isSaving else { return }
                model.cancel()
                animateOut()
            } label: {
                Text(verbatim: "Discard changes")
            }
            .accessibilityIdentifier("edit-profile-discard")
            Button(role: .cancel) {} label: {
                Text(verbatim: "Keep editing")
            }
        }
    }

    // MARK: Page

    private var page: some View {
        VStack(spacing: 0) {
            header
            hairline
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if typeSize.isAccessibilitySize {
                            // The header has no room for the title at these sizes.
                            title
                                .font(.system(.largeTitle, design: .serif))
                                .padding(.bottom, 24)
                        }
                        ProfileForm(model: model, showsUsername: true, focus: $focusedField, scroll: scroll)
                    }
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 26)
                    .padding(.bottom, 40)
                    .frame(maxWidth: .infinity)
                    // A tap on the page between fields puts the keyboard away.
                    .background {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { focusedField = nil }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .foregroundStyle(WatchGuide.ink)
        // Without its own element, the identifier would replace those of the buttons in it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("edit-profile-panel")
    }

    private var title: some View {
        Text(verbatim: "Edit profile")
            .tracking(-0.4)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($isTitleFocused)
            .accessibilityIdentifier("edit-profile-title")
    }

    /// Cancel, the title and Save, like a navigation bar on paper.
    private var header: some View {
        HStack(spacing: 12) {
            Button {
                guard !model.isSaving else { return }
                model.cancel()
                animateOut()
            } label: {
                Text(verbatim: "Cancel")
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.isSaving)
            .accessibilityIdentifier("edit-profile-cancel")

            Spacer(minLength: 0)

            saveButton
        }
        .font(.body)
        .overlay {
            if !typeSize.isAccessibilitySize {
                title
                    .font(.system(.title3, design: .serif).weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 96)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
    }

    /// Grey and regular until there is something to save, then ink and bold. A spinner
    /// takes its place while saving.
    @ViewBuilder
    private var saveButton: some View {
        if model.isSaving {
            ProgressView()
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .accessibilityLabel(Text(verbatim: "Saving"))
        } else {
            let canSave = model.canSave
            Button(action: saveTapped) {
                Text(verbatim: "Save")
                    .fontWeight(canSave ? .bold : .regular)
                    // Being disabled fades it further.
                    .foregroundStyle(canSave ? WatchGuide.ink : WatchGuide.muted)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .animation(.easeOut(duration: 0.15), value: canSave)
            .accessibilityIdentifier("edit-profile-save")
        }
    }

    // MARK: Showing and closing

    /// Opening and closing take the same time on mirrored curves, so the page moves at the
    /// same pace both ways: it eases to a stop coming in and eases away going out.
    private static let slideDuration = 0.34

    private var openAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .timingCurve(0.2, 0.8, 0.2, 1, duration: Self.slideDuration)
    }

    private var closeAnimation: Animation {
        reduceMotion ? .easeIn(duration: 0.2) : .timingCurve(0.8, 0, 0.8, 0.2, duration: Self.slideDuration)
    }

    private func animateIn() {
        withAnimation(openAnimation) { isShown = true }
        Task {
            // Moving VoiceOver focus during the presentation can be dropped; wait for it to settle.
            try? await Task.sleep(for: .milliseconds(450))
            isTitleFocused = true
        }
    }

    private func animateOut() {
        guard !isClosing else { return }
        isClosing = true
        withAnimation(closeAnimation) {
            isShown = false
        } completion: {
            close()
        }
    }

    /// A swipe or the escape gesture: asks first when there are unsaved edits. Nothing
    /// closes the page while a save is running.
    private func requestClose() {
        guard !isClosing, !model.isSaving else { return }
        if model.hasChanges {
            confirmingDiscard = true
        } else {
            animateOut()
        }
    }

    /// The page follows a sideways drag toward the leading edge. Past a third of its width,
    /// or on a quick flick, it closes; otherwise it springs back. It doesn't start while
    /// typing or saving.
    private func swipeToClose(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .updating($drag) { value, drag, _ in
                if drag.isHorizontal == nil {
                    drag.isHorizontal = abs(value.translation.width) > abs(value.translation.height)
                        && focusedField == nil && !model.isSaving
                }
                guard drag.isHorizontal == true, !isClosing, !reduceMotion else { return }
                drag.offset = min(0, value.translation.width)
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height),
                      focusedField == nil, !model.isSaving, !isClosing else { return }
                let travelled = -min(0, value.translation.width)
                let projected = -min(0, value.predictedEndTranslation.width)
                guard travelled > width / 3 || projected > width * 0.6 else { return }
                requestClose()
            }
    }

    // MARK: Actions

    private func saveTapped() {
        focusedField = nil
        Task { await save() }
    }

    private func save() async {
        let result = await model.save(currentScope: { ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier) })
        switch result {
        case .saved, .scopeChanged:
            animateOut()
        case .failed:
            break
        }
    }
}
