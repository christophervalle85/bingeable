import PhotosUI
import SwiftUI

extension EditProfileModel: Identifiable {}

/// Photo, name and username for a signed-in account, with Sign out at the bottom. It covers
/// the whole screen, sliding in from the leading edge (a fade with Reduce Motion).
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

    private enum Field: Hashable { case name, username }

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
    @FocusState private var focusedField: Field?
    @State private var confirmingDiscard = false
    @State private var confirmingUsername = false

    @State private var pickedPhoto: PhotosPickerItem?
    @State private var isLoadingPhoto = false
    @State private var photoLoadFailed = false
    @State private var confirmingSignOut = false
    @State private var isSigningOut = false
    @State private var signOutMessage: String?

    private static let avatarSize: CGFloat = 120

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
        .onChange(of: pickedPhoto) {
            guard let item = pickedPhoto else { return }
            pickedPhoto = nil
            Task { await loadPickedPhoto(item) }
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
        .alert(
            Text(verbatim: "Use @\(ProfileUsername.normalized(model.username)) as your username?"),
            isPresented: $confirmingUsername
        ) {
            Button(role: .cancel) {} label: {
                Text(verbatim: "Not yet")
            }
            Button {
                Task { await save() }
            } label: {
                Text(verbatim: "Use this username")
            }
            .accessibilityIdentifier("edit-profile-confirm-username")
        } message: {
            Text(verbatim: "You can't change it later.")
        }
    }

    // MARK: Page

    private var page: some View {
        VStack(spacing: 0) {
            header
            hairline
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if typeSize.isAccessibilitySize {
                        // The header has no room for the title at these sizes.
                        title
                            .font(.system(.largeTitle, design: .serif))
                            .padding(.bottom, 24)
                    }
                    photo
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 32)
                    nameField
                        .padding(.bottom, 22)
                    usernameField
                    signOutArea
                        .padding(.top, 48)
                }
                .frame(maxWidth: 520, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 28)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(WatchGuide.ink)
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
        .padding(.horizontal, 20)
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
            let canSave = model.canSave && !isLoadingPhoto
            Button(action: saveTapped) {
                Text(verbatim: "Save")
                    .fontWeight(canSave ? .bold : .regular)
                    // The page's ink would otherwise hide the disabled state.
                    .foregroundStyle(canSave ? WatchGuide.ink : WatchGuide.muted.opacity(0.55))
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .animation(.easeOut(duration: 0.15), value: canSave)
            .accessibilityIdentifier("edit-profile-save")
        }
    }

    // MARK: Fields

    private var photo: some View {
        // Read on the main actor; the picker's label closure isn't isolated to it.
        let photoButtonTitle = model.hasPhoto ? "Change photo" : "Add photo"
        return VStack(spacing: 14) {
            ProfileAvatar(source: avatarSource, size: Self.avatarSize)
                .overlay {
                    if isLoadingPhoto {
                        ProgressView()
                            .frame(width: Self.avatarSize, height: Self.avatarSize)
                            .background(WatchGuide.paper.opacity(0.6), in: Circle())
                    }
                }

            HStack(spacing: 4) {
                PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
                    Text(verbatim: photoButtonTitle)
                        .foregroundStyle(WatchGuide.green)
                        .frame(minHeight: 44)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("edit-profile-choose-photo")

                if model.hasPhoto {
                    Text(verbatim: "·")
                        .foregroundStyle(WatchGuide.muted)
                        .accessibilityHidden(true)
                    Button {
                        photoLoadFailed = false
                        model.removePhoto()
                    } label: {
                        Text(verbatim: "Remove")
                            .foregroundStyle(WatchGuide.muted)
                            .frame(minHeight: 44)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("edit-profile-remove-photo")
                }
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)

            if let message = model.photoErrorMessage
                ?? (photoLoadFailed ? "This photo can't be loaded. Try another one." : nil) {
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(StampMark.color)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthField(label: "Name") {
                TextField("Name", text: $model.displayName)
                    .textContentType(.name)
                    .submitLabel(.done)
                    .focused($focusedField, equals: .name)
                    .accessibilityIdentifier("edit-profile-name")
            }
            if let error = model.displayNameError {
                fieldNote(error, isError: true)
                    .accessibilityIdentifier("edit-profile-name-error")
            }
        }
    }

    @ViewBuilder
    private var usernameField: some View {
        if model.isUsernameLocked {
            lockedUsername
        } else {
            VStack(alignment: .leading, spacing: 6) {
                AuthField(label: "Username") {
                    HStack(spacing: 2) {
                        Text(verbatim: "@")
                            .foregroundStyle(WatchGuide.muted)
                            .accessibilityHidden(true)
                        TextField(
                            "Username",
                            text: $model.username,
                            prompt: Text(verbatim: "username").foregroundStyle(WatchGuide.muted)
                        )
                        // Not `.username`: the account signs in with its email.
                        .textContentType(.nickname)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .focused($focusedField, equals: .username)
                        .accessibilityIdentifier("edit-profile-username")
                    }
                }
                if let problem = model.usernameError {
                    fieldNote(problem.message, isError: true)
                        .accessibilityIdentifier("edit-profile-username-error")
                } else {
                    fieldNote("Optional. Letters, numbers and underscores. You can set it once.")
                }
            }
        }
    }

    /// The set username: shown like a field, but on bare paper with a lock.
    private var lockedUsername: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "Username")
                .font(.subheadline.weight(.semibold))
                .accessibilityHidden(true)
            HStack(spacing: 10) {
                Text(verbatim: "@\(model.lockedUsername)")
                    .foregroundStyle(WatchGuide.muted)
                Spacer(minLength: 8)
                Image(systemName: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(WatchGuide.muted)
            }
            .font(.body)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(WatchGuide.ink.opacity(0.04), in: shape)
            .overlay { shape.strokeBorder(WatchGuide.ink.opacity(0.12)) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Username, @\(model.lockedUsername)"))
            .accessibilityHint(Text(verbatim: "Usernames can't be changed."))
            .accessibilityIdentifier("edit-profile-username-locked")

            if let notice = model.usernameNotice {
                fieldNote(notice, isError: true)
                    .accessibilityIdentifier("edit-profile-username-notice")
            }
            fieldNote("Usernames can't be changed.")
        }
    }

    private func fieldNote(_ text: String, isError: Bool = false) -> some View {
        Text(verbatim: text)
            .font(.footnote)
            .foregroundStyle(isError ? StampMark.color : WatchGuide.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var signOutArea: some View {
        VStack(alignment: .leading, spacing: 16) {
            hairline
            Button {
                confirmingSignOut = true
            } label: {
                HStack(spacing: 10) {
                    if isSigningOut { ProgressView().controlSize(.small) }
                    Text(verbatim: "Sign out")
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(StampMark.color)
                .frame(maxWidth: .infinity, minHeight: 50)
                .overlay { Capsule().strokeBorder(StampMark.color.opacity(0.35)) }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isSigningOut || model.isSaving)
            .padding(.top, 8)
            .accessibilityIdentifier("edit-profile-sign-out")
            .confirmationDialog(
                Text(verbatim: "Sign out of Bingeable?"),
                isPresented: $confirmingSignOut,
                titleVisibility: .visible
            ) {
                Button(role: .destructive) {
                    signOut()
                } label: {
                    Text(verbatim: "Sign out")
                }
                .accessibilityIdentifier("edit-profile-confirm-sign-out")
            } message: {
                Text(verbatim: "Your profile stays with your account and comes back when you sign in.")
            }

            if let signOutMessage {
                fieldNote(signOutMessage)
            }
        }
    }

    // MARK: Showing and closing

    private var openAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .timingCurve(0.16, 1, 0.3, 1, duration: 0.42)
    }

    private var closeAnimation: Animation {
        reduceMotion ? .easeIn(duration: 0.16) : .timingCurve(0.4, 0, 0.9, 0.6, duration: 0.26)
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

    private var avatarSource: ProfileAvatar.Source {
        if let data = model.pendingPhotoData { return .pending(data) }
        if let url = model.savedPhotoURL { return .file(url) }
        return .none
    }

    private func loadPickedPhoto(_ item: PhotosPickerItem) async {
        isLoadingPhoto = true
        photoLoadFailed = false
        defer { isLoadingPhoto = false }
        if let data = try? await item.loadTransferable(type: Data.self) {
            model.choosePhoto(data)
        } else {
            photoLoadFailed = true
        }
    }

    /// A first username is confirmed before saving, since it can't be changed afterwards.
    private func saveTapped() {
        focusedField = nil
        if model.choosesUsername {
            confirmingUsername = true
        } else {
            Task { await save() }
        }
    }

    private func save() async {
        let result = await model.save(currentScope: { ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier) })
        switch result {
        case .saved, .scopeChanged:
            animateOut()
        case .failed:
            if let notice = model.usernameNotice {
                AccessibilityNotification.Announcement(notice).post()
            }
        }
    }

    private func signOut() {
        isSigningOut = true
        signOutMessage = nil
        Task {
            defer { isSigningOut = false }
            do {
                try await sessionManager.signOut()
                // The scope change closes the page.
            } catch {
                signOutMessage = error.localizedDescription
            }
        }
    }
}
