import PhotosUI
import SwiftUI

extension EditProfileModel: Identifiable {}

/// Photo, name and username for a signed-in account, with Sign out at the bottom. Nothing is
/// saved until Save; the sheet closes on its own if the account changes while it is open.
struct EditProfileSheet: View {
    @Bindable var model: EditProfileModel

    @EnvironmentObject private var sessionManager: SessionManager
    @Environment(\.dismiss) private var dismiss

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
        NavigationStack {
            Form {
                photoSection
                nameSection
                usernameSection
                signOutSection
            }
            .scrollContentBackground(.hidden)
            .background(WatchGuide.paper.ignoresSafeArea())
            .foregroundStyle(WatchGuide.ink)
            .navigationTitle(Text(verbatim: "Edit profile"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WatchGuide.paper, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        model.cancel()
                        dismiss()
                    } label: {
                        Text(verbatim: "Cancel")
                    }
                    .accessibilityIdentifier("edit-profile-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSaving {
                        ProgressView()
                            .accessibilityLabel(Text(verbatim: "Saving"))
                    } else {
                        Button {
                            Task { await save() }
                        } label: {
                            Text(verbatim: "Save").fontWeight(.semibold)
                        }
                        .disabled(!model.canSave || isLoadingPhoto)
                        .accessibilityIdentifier("edit-profile-save")
                    }
                }
            }
        }
        .tint(WatchGuide.green)
        // Unsaved edits are only lost through Cancel.
        .interactiveDismissDisabled(model.hasChanges)
        .onChange(of: currentScope) {
            if model.shouldClose(currentScope: currentScope) { dismiss() }
        }
        .onChange(of: pickedPhoto) {
            guard let item = pickedPhoto else { return }
            pickedPhoto = nil
            Task { await loadPickedPhoto(item) }
        }
    }

    // MARK: Sections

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

    private var usernameSection: some View {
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
                .textContentType(.username)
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
                Text(verbatim: "Optional. Letters, numbers and underscores.")
            }
        }
        .listRowBackground(Color.white.opacity(0.55))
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

    private func save() async {
        let result = await model.save(currentScope: { ProfileScopeKey(identifier: sessionManager.profileScopeIdentifier) })
        switch result {
        case .saved, .scopeChanged: dismiss()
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
                // The scope change closes the sheet.
            } catch {
                signOutMessage = error.localizedDescription
            }
        }
    }
}
