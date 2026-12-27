import PhotosUI
import SwiftUI

/// The picture, display name and bio, edited on "Set up your profile" and on Edit profile.
/// It changes the model's draft; the screen around it saves.
struct ProfileForm: View {
    enum Field: Hashable { case name, bio }

    @Bindable var model: EditProfileModel
    /// Edit profile shows the username under the picture. Right after choosing it there's no need.
    var showsUsername = false
    let focus: FocusState<Field?>.Binding
    /// Scrolls the page that the form is on.
    let scroll: ScrollViewProxy

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var bioScroll: Task<Void, Never>?
    /// The account's photo can finish downloading while the form is open.
    @EnvironmentObject private var store: ProfileSettingsStore

    private static let avatarSize: CGFloat = 104
    private static let bioPlace = "profile-form-bio"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            photo
                .frame(maxWidth: .infinity)
                .padding(.bottom, 14)
            nameField
                .padding(.bottom, 20)
            bioField
                // It grows with the text, and with the message under it.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in showBio() }
            // The page scrolls to here, for some room under the box.
            Color.clear
                .frame(height: 12)
                .id(Self.bioPlace)
        }
        .onChange(of: focus.wrappedValue) { showBio() }
        .onKeyboardShown(perform: showBio)
        .onDisappear { bioScroll?.cancel() }
        .onChange(of: pickedPhoto) {
            guard let item = pickedPhoto else { return }
            pickedPhoto = nil
            Task { await model.loadPhoto { try? await item.loadTransferable(type: Data.self) } }
        }
    }

    // MARK: Photo and username

    private var photo: some View {
        VStack(spacing: 2) {
            avatarPicker
            if showsUsername, !model.username.isEmpty {
                Text(verbatim: "@\(model.username)")
                    .font(.callout)
                    .foregroundStyle(WatchGuide.muted)
                    .padding(.top, 10)
                    .accessibilityLabel(Text(verbatim: "Username, @\(model.username)"))
                    .accessibilityHint(Text(verbatim: "Usernames can\u{2019}t be changed."))
                    .accessibilityIdentifier("edit-profile-username")
            }
            photoActions
            if let message = model.photoErrorMessage {
                AuthMessage(text: message)
                    .accessibilityIdentifier("edit-profile-photo-error")
            }
        }
        .announces(model.photoErrorMessage)
    }

    /// Tapping the picture opens the photo library, like Add photo.
    private var avatarPicker: some View {
        // Read on the main actor; the picker's label closure isn't isolated to it.
        let isLoading = model.isLoadingPhoto
        return PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
            ProfileAvatar(source: avatarSource, size: Self.avatarSize)
                .overlay {
                    if isLoading {
                        ProgressView()
                            .frame(width: Self.avatarSize, height: Self.avatarSize)
                            .background(WatchGuide.paper.opacity(0.6), in: Circle())
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        // Add photo, just below, opens the same picker; VoiceOver stops there once.
        .accessibilityHidden(true)
        .accessibilityIdentifier("edit-profile-avatar")
    }

    /// Side by side, or stacked where the text is too large for one line.
    private var photoActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                choosePhoto
                if model.hasPhoto || model.isLoadingPhoto {
                    Text(verbatim: "·")
                        .foregroundStyle(WatchGuide.muted)
                        .accessibilityHidden(true)
                    undoPhoto
                }
            }
            VStack(spacing: 0) {
                choosePhoto
                if model.hasPhoto || model.isLoadingPhoto { undoPhoto }
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
    }

    private var choosePhoto: some View {
        // Read here for the same reason as in `avatarPicker`.
        let title = model.hasPhoto ? "Change photo" : "Add photo"
        return PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
            Text(verbatim: title)
                .foregroundStyle(WatchGuide.green)
                .frame(minHeight: 44)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("edit-profile-choose-photo")
    }

    /// Remove, or Cancel while a picked photo is still being read.
    private var undoPhoto: some View {
        let isLoading = model.isLoadingPhoto
        let identifier: String = isLoading ? "edit-profile-cancel-photo" : "edit-profile-remove-photo"
        return Button {
            if isLoading { model.cancelPhotoLoad() } else { model.removePhoto() }
        } label: {
            Text(verbatim: isLoading ? "Cancel" : "Remove")
                .foregroundStyle(WatchGuide.muted)
                .frame(minHeight: 44)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(verbatim: isLoading ? "Cancel loading the photo" : "Remove photo"))
        .accessibilityIdentifier(identifier)
    }

    private var avatarSource: ProfileAvatar.Source {
        if let data = model.pendingPhotoData { return .pending(data) }
        if let url = model.savedPhotoURL { return .file(url) }
        return .none
    }

    // MARK: Name and bio

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthField(label: "Display name", isFocused: focus.wrappedValue == .name, hasError: model.displayNameError != nil) {
                TextField(
                    "Display name",
                    text: $model.displayName,
                    prompt: Text(verbatim: "Your name").foregroundStyle(WatchGuide.muted)
                )
                .textContentType(.name)
                .submitLabel(.done)
                .focused(focus, equals: .name)
                .accessibilityLabel(Text(verbatim: "Display name"))
                .accessibilityIdentifier("edit-profile-name")
            } accessory: {
                if !model.displayName.isEmpty { clearName }
            }
            if let error = model.displayNameError {
                AuthMessage(text: error)
                    .accessibilityIdentifier("edit-profile-name-error")
            }
        }
    }

    private var clearName: some View {
        Button {
            model.displayName = ""
            focus.wrappedValue = .name
        } label: {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(WatchGuide.muted.opacity(0.7))
                // Larger, it would run over the edge of the field.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "Clear display name"))
        .accessibilityIdentifier("edit-profile-name-clear")
    }

    private var bioField: some View {
        VStack(alignment: .leading, spacing: 6) {
            AuthField(label: "Bio", isFocused: focus.wrappedValue == .bio, hasError: model.bioError != nil) {
                // Return adds a line break; the box grows from 3 lines to 6, then scrolls.
                TextField(
                    "Bio",
                    text: $model.bio,
                    prompt: Text(verbatim: "What you watch, what you love").foregroundStyle(WatchGuide.muted),
                    axis: .vertical
                )
                .lineLimit(3...6)
                .padding(.vertical, 13)
                .padding(.trailing, 10)
                .focused(focus, equals: .bio)
                .accessibilityLabel(Text(verbatim: "Bio"))
                .accessibilityIdentifier("edit-profile-bio")
            }
            .overlay(alignment: .topTrailing) {
                if model.isBioCounterShown { bioCounter }
            }
            if let error = model.bioError {
                AuthMessage(text: error)
                    .accessibilityIdentifier("edit-profile-bio-error")
            }
        }
        // The counter turning rust says nothing to VoiceOver; say it once as the limit is passed.
        .onChange(of: model.isBioOverLimit) {
            if model.isBioOverLimit {
                AccessibilityNotification.Announcement("Bio is over \(ProfileBio.maxLength) characters.").post()
            }
        }
    }

    /// While the bio is typed, iOS only keeps that line in view, and the keyboard or the button
    /// above it can cut off the rest of the box.
    private func showBio() {
        // With larger text, or on its side, the box can be taller than the space left for it.
        guard focus.wrappedValue == .bio, !typeSize.isAccessibilitySize, verticalSizeClass != .compact else { return }
        bioScroll?.cancel()
        bioScroll = Task {
            // iOS scrolls to the line first, and an earlier scroll would be lost.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, focus.wrappedValue == .bio else { return }
            withAnimation(reduceMotion ? nil : .default) { scroll.scrollTo(Self.bioPlace, anchor: .bottom) }
        }
    }

    private var bioCounter: some View {
        Text(verbatim: "\(model.bioLength)/\(ProfileBio.maxLength)")
            .font(.footnote.monospacedDigit())
            .foregroundStyle(model.isBioOverLimit ? AuthStyle.error : WatchGuide.muted)
            .accessibilityLabel(Text(verbatim: "\(model.bioLength) of \(ProfileBio.maxLength) characters"))
            .accessibilityIdentifier("edit-profile-bio-count")
    }
}
