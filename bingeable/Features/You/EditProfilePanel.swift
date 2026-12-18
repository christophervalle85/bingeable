import PhotosUI
import SwiftUI

extension EditProfileModel: Identifiable {}

/// Photo, name and username for a signed-in account, with Sign out at the bottom, in a
/// full-height panel that slides in from the leading edge over the You tab.
///
/// Nothing is saved until Save. Unsaved edits are only lost through Cancel: closing by
/// tapping the dimmed area, swiping the panel away or the VoiceOver escape gesture asks
/// first. The panel closes on its own if the account changes while it is open.
struct EditProfilePanel: View {
    @Bindable var model: EditProfileModel
    /// Removes the panel once its closing animation has finished.
    let close: () -> Void

    @EnvironmentObject private var sessionManager: SessionManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var isTitleFocused: Bool

    @State private var isShown = false
    @State private var isClosing = false
    @State private var dragOffset: CGFloat = 0
    /// Set on a drag's first movement: true when it runs sideways, so vertical scrolling is left alone.
    @State private var isHorizontalDrag: Bool?
    @State private var confirmingDiscard = false
    @State private var confirmingUsername = false

    @State private var pickedPhoto: PhotosPickerItem?
    @State private var isLoadingPhoto = false
    @State private var photoLoadFailed = false
    @State private var confirmingSignOut = false
    @State private var isSigningOut = false
    @State private var signOutMessage: String?

    private var currentScope: ProfileScopeKey {
        ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = panelWidth(in: proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing)
            let progress = isShown ? max(0, 1 + dragOffset / width) : 0

            ZStack(alignment: .leading) {
                Color.black
                    .opacity(0.32 * progress)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: requestClose)
                    // Cancel and the escape gesture close the panel for VoiceOver.
                    .accessibilityHidden(true)

                panel
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background {
                        WatchGuide.paper
                            .shadow(color: .black.opacity(isShown ? 0.16 : 0), radius: 24, x: 6, y: 0)
                            .ignoresSafeArea()
                    }
                    .offset(x: reduceMotion ? 0 : (isShown ? dragOffset : -(width + 32)))
                    .opacity(reduceMotion && !isShown ? 0 : 1)
                    .simultaneousGesture(swipeToClose(width: width))
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape, requestClose)
            }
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

    // MARK: Panel

    private var panel: some View {
        VStack(spacing: 0) {
            actionBar
            Divider().overlay(WatchGuide.ink.opacity(0.12))
            Form {
                titleSection
                photoSection
                nameSection
                usernameSection
                signOutSection
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(WatchGuide.ink)
        .accessibilityIdentifier("edit-profile-panel")
    }

    private var actionBar: some View {
        HStack {
            Button {
                model.cancel()
                animateOut()
            } label: {
                Text(verbatim: "Cancel")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("edit-profile-cancel")

            Spacer(minLength: 16)

            if model.isSaving {
                ProgressView()
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel(Text(verbatim: "Saving"))
            } else {
                let canSave = model.canSave && !isLoadingPhoto
                Button(action: saveTapped) {
                    Text(verbatim: "Save")
                        .fontWeight(.semibold)
                        // The panel's ink would otherwise hide the disabled state.
                        .foregroundStyle(canSave ? WatchGuide.green : WatchGuide.muted.opacity(0.7))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .disabled(!canSave)
                .accessibilityIdentifier("edit-profile-save")
            }
        }
        .font(.body)
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
    }

    private var titleSection: some View {
        Section {
            Text(verbatim: "Edit profile")
                .font(.system(.largeTitle, design: .serif))
                .tracking(-1.1)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($isTitleFocused)
                .accessibilityIdentifier("edit-profile-title")
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 0, trailing: 4))
    }

    private var photoSection: some View {
        // Read on the main actor; the picker's label closure isn't isolated to it.
        let photoButtonTitle = model.hasPhoto ? "Change photo" : "Add photo"
        return Section {
            VStack(spacing: 14) {
                ProfileAvatar(source: avatarSource)
                    .overlay {
                        if isLoadingPhoto {
                            ProgressView()
                                .frame(width: 92, height: 92)
                                .background(WatchGuide.paper.opacity(0.6), in: Circle())
                        }
                    }

                HStack(spacing: 10) {
                    PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
                        Text(verbatim: photoButtonTitle)
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 44)
                            .padding(.horizontal, 8)
                    }
                    .accessibilityIdentifier("edit-profile-choose-photo")

                    if model.hasPhoto {
                        Button(role: .destructive) {
                            photoLoadFailed = false
                            model.removePhoto()
                        } label: {
                            Text(verbatim: "Remove")
                                .font(.subheadline.weight(.semibold))
                                .frame(minHeight: 44)
                                .padding(.horizontal, 8)
                        }
                        .accessibilityIdentifier("edit-profile-remove-photo")
                    }
                }
                .buttonStyle(.borderless)

                if let message = model.photoErrorMessage
                    ?? (photoLoadFailed ? "This photo can't be loaded. Try another one." : nil) {
                    Text(verbatim: message)
                        .font(.footnote)
                        .foregroundStyle(StampMark.color)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .listRowBackground(Color.clear)
    }

    private var nameSection: some View {
        Section {
            TextField(text: $model.displayName) {
                Text(verbatim: "Name")
            }
            .textContentType(.name)
            .submitLabel(.done)
            .accessibilityIdentifier("edit-profile-name")
        } header: {
            Text(verbatim: "Name")
        } footer: {
            if let error = model.displayNameError {
                Text(verbatim: error)
                    .foregroundStyle(StampMark.color)
                    .accessibilityIdentifier("edit-profile-name-error")
            }
        }
        .listRowBackground(Color.white.opacity(0.55))
    }

    @ViewBuilder
    private var usernameSection: some View {
        if model.isUsernameLocked {
            Section {
                HStack(spacing: 10) {
                    Text(verbatim: "@\(model.lockedUsername)")
                        .foregroundStyle(WatchGuide.ink)
                    Spacer(minLength: 8)
                    Image(systemName: "lock.fill")
                        .font(.footnote)
                        .foregroundStyle(WatchGuide.muted)
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "Username, @\(model.lockedUsername)"))
                .accessibilityHint(Text(verbatim: "Usernames can't be changed."))
                .accessibilityIdentifier("edit-profile-username-locked")
            } header: {
                Text(verbatim: "Username")
            } footer: {
                Text(verbatim: "Usernames can't be changed.")
            }
            .listRowBackground(Color.white.opacity(0.3))
        } else {
            Section {
                HStack(spacing: 2) {
                    Text(verbatim: "@")
                        .foregroundStyle(WatchGuide.muted)
                        .accessibilityHidden(true)
                    TextField(text: $model.username) {
                        Text(verbatim: "username")
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    // Not `.username`: the account signs in with its email.
                    .textContentType(.nickname)
                    .submitLabel(.done)
                    .accessibilityLabel(Text(verbatim: "Username"))
                    .accessibilityIdentifier("edit-profile-username")
                }
            } header: {
                Text(verbatim: "Username")
            } footer: {
                if let problem = model.usernameError {
                    Text(verbatim: problem.message)
                        .foregroundStyle(StampMark.color)
                        .accessibilityIdentifier("edit-profile-username-error")
                } else {
                    Text(verbatim: "Optional. Letters, numbers and underscores. You can set it once.")
                }
            }
            .listRowBackground(Color.white.opacity(0.55))
        }
    }

    private var signOutSection: some View {
        Section {
            Button(role: .destructive) {
                confirmingSignOut = true
            } label: {
                HStack {
                    Text(verbatim: "Sign out")
                    Spacer()
                    if isSigningOut { ProgressView().controlSize(.small) }
                }
            }
            .disabled(isSigningOut || model.isSaving)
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
        } footer: {
            if let signOutMessage {
                Text(verbatim: signOutMessage)
            }
        }
        .listRowBackground(Color.white.opacity(0.55))
    }

    // MARK: Showing and closing

    /// Most of the width on a phone, leaving a strip of the dimmed tab to tap. At
    /// accessibility text sizes the panel takes the whole width.
    private func panelWidth(in available: CGFloat) -> CGFloat {
        typeSize.isAccessibilitySize ? available : min(max(available - 52, 300), 440)
    }

    private var openAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .timingCurve(0.16, 1, 0.3, 1, duration: 0.42)
    }

    private var closeAnimation: Animation {
        reduceMotion ? .easeIn(duration: 0.16) : .timingCurve(0.4, 0, 0.9, 0.6, duration: 0.24)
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
            dragOffset = 0
        } completion: {
            close()
        }
    }

    /// Tapping the dimmed area, swiping or escaping: asks first when there are unsaved edits.
    private func requestClose() {
        guard !isClosing else { return }
        if model.hasChanges {
            confirmingDiscard = true
        } else {
            animateOut()
        }
    }

    /// Drags the panel back toward the leading edge. Past a third of its width, or on a
    /// quick flick, it closes; otherwise it settles back.
    private func swipeToClose(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                if isHorizontalDrag == nil {
                    isHorizontalDrag = abs(value.translation.width) > abs(value.translation.height)
                }
                guard isHorizontalDrag == true, !isClosing, !reduceMotion else { return }
                dragOffset = min(0, value.translation.width)
            }
            .onEnded { value in
                defer { isHorizontalDrag = nil }
                guard isHorizontalDrag == true, !isClosing else { return }
                let travelled = -min(0, value.translation.width)
                let projected = -min(0, value.predictedEndTranslation.width)
                let closes = travelled > width / 3 || projected > width * 0.6
                if closes, !model.hasChanges {
                    animateOut()
                    return
                }
                withAnimation(.spring(duration: 0.3, bounce: 0)) { dragOffset = 0 }
                if closes { confirmingDiscard = true }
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
        if model.choosesUsername {
            confirmingUsername = true
        } else {
            Task { await save() }
        }
    }

    private func save() async {
        let result = await model.save(currentScope: { ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier) })
        switch result {
        case .saved, .scopeChanged: animateOut()
        case .failed: break
        }
    }

    private func signOut() {
        isSigningOut = true
        signOutMessage = nil
        Task {
            defer { isSigningOut = false }
            do {
                try await sessionManager.signOut()
                // The scope change closes the panel.
            } catch {
                signOutMessage = error.localizedDescription
            }
        }
    }
}
