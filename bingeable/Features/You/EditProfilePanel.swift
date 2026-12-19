import PhotosUI
import SwiftUI

extension EditProfileModel: Identifiable {}

/// Photo, name, bio and favorite genres for a signed-in account: the picture large at the
/// top with the username locked under it, then open fields and the genre chips. It covers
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

    private enum Field: Hashable { case name, bio }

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

    @State private var pickedPhoto: PhotosPickerItem?
    @State private var isLoadingPhoto = false
    @State private var photoLoadFailed = false

    private static let heroAvatarSize: CGFloat = 104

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
                    hero
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 30)
                    VStack(alignment: .leading, spacing: 26) {
                        nameField
                        bioField
                    }
                    .padding(.bottom, 36)
                    genreSection
                }
                .frame(maxWidth: 520, alignment: .leading)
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

    // MARK: Photo and username

    /// The picture, large and centred, with the photo actions and the locked username under it.
    private var hero: some View {
        VStack(spacing: 4) {
            avatarPicker
            photoActions
                .padding(.top, 6)
            if !model.username.isEmpty {
                lockedUsername
            }
        }
    }

    /// Tapping the picture opens the photo library, like Change photo.
    private var avatarPicker: some View {
        PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
            ProfileAvatar(source: avatarSource, size: Self.heroAvatarSize)
                .overlay {
                    if isLoadingPhoto {
                        ProgressView()
                            .frame(width: Self.heroAvatarSize, height: Self.heroAvatarSize)
                            .background(WatchGuide.paper.opacity(0.6), in: Circle())
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WatchGuide.paper)
                        .frame(width: 30, height: 30)
                        .background(WatchGuide.ink, in: Circle())
                        .padding(2.5)
                        .background(WatchGuide.paper, in: Circle())
                        .offset(x: 2, y: 2)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: model.hasPhoto ? "Profile photo" : "Add a profile photo"))
        .accessibilityHint(Text(verbatim: "Opens your photo library."))
        .accessibilityIdentifier("edit-profile-avatar")
    }

    private var photoActions: some View {
        // Read on the main actor; the picker's label closure isn't isolated to it.
        let photoButtonTitle = model.hasPhoto ? "Change photo" : "Add photo"
        return VStack(spacing: 2) {
            HStack(spacing: 2) {
                PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
                    Text(verbatim: photoButtonTitle)
                        .foregroundStyle(WatchGuide.green)
                        .frame(minHeight: 44)
                        .padding(.horizontal, 8)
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
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("edit-profile-remove-photo")
                }
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)

            if let message = model.photoErrorMessage
                ?? (photoLoadFailed ? "This photo can't be loaded. Try another one." : nil) {
                fieldNote(message, isError: true)
                    .multilineTextAlignment(.center)
            }
        }
    }

    /// The set username, shown once the account's copy has it, with a lock: it can't be edited.
    private var lockedUsername: some View {
        HStack(spacing: 5) {
            Text(verbatim: "@\(model.username)")
            Image(systemName: "lock.fill")
                .imageScale(.small)
        }
        .font(.subheadline)
        .foregroundStyle(WatchGuide.muted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Username, @\(model.username)"))
        .accessibilityHint(Text(verbatim: "Usernames can't be changed."))
        .accessibilityIdentifier("edit-profile-username-locked")
    }

    // MARK: Fields

    /// A label over open text on paper, with a rule under it that darkens while the field is focused.
    private func lineField<Content: View, Trailing: View>(
        _ label: String,
        isFocused: Bool,
        @ViewBuilder field: () -> Content,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: label)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WatchGuide.muted)
                    .accessibilityHidden(true)
                Spacer(minLength: 8)
                trailing()
            }
            field()
            Rectangle()
                .fill(isFocused ? WatchGuide.ink : WatchGuide.ink.opacity(0.24))
                .frame(height: isFocused ? 1.5 : 1)
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }
    }

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            lineField("Name", isFocused: focusedField == .name) {
                HStack(spacing: 0) {
                    TextField("Name", text: $model.displayName, prompt: Text(verbatim: "Your name").foregroundStyle(WatchGuide.muted.opacity(0.7)))
                        .font(.system(.title2, design: .serif))
                        .textContentType(.name)
                        .submitLabel(.done)
                        .focused($focusedField, equals: .name)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("edit-profile-name")
                    clearButton(label: "Clear name", identifier: "edit-profile-name-clear", isShown: !model.displayName.isEmpty) {
                        model.displayName = ""
                    }
                }
            } trailing: {
                EmptyView()
            }
            if let error = model.displayNameError {
                fieldNote(error, isError: true)
                    .accessibilityIdentifier("edit-profile-name-error")
            }
        }
    }

    private var bioField: some View {
        VStack(alignment: .leading, spacing: 6) {
            lineField("Bio", isFocused: focusedField == .bio) {
                HStack(alignment: .top, spacing: 0) {
                    // Return adds a line break; the field grows from 2 lines to 5, then scrolls.
                    TextField(
                        "Bio",
                        text: $model.bio,
                        prompt: Text(verbatim: "What you watch, what you love").foregroundStyle(WatchGuide.muted.opacity(0.7)),
                        axis: .vertical
                    )
                    .lineLimit(2...5)
                    .padding(.vertical, 10)
                    .focused($focusedField, equals: .bio)
                    .accessibilityIdentifier("edit-profile-bio")
                    clearButton(label: "Clear bio", identifier: "edit-profile-bio-clear", isShown: !model.bio.isEmpty) {
                        model.bio = ""
                    }
                }
            } trailing: {
                if model.isBioCounterShown {
                    Text(verbatim: "\(model.bioLength)/\(ProfileBio.maxLength)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(model.isBioOverLimit ? StampMark.color : WatchGuide.muted)
                        .accessibilityLabel(Text(verbatim: "\(model.bioLength) of \(ProfileBio.maxLength) characters"))
                        .accessibilityIdentifier("edit-profile-bio-count")
                }
            }
            if let error = model.bioError {
                fieldNote(error, isError: true)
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

    /// Empties a field. Hidden, but keeping its room, while the field is empty.
    private func clearButton(
        label: String, identifier: String, isShown: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.body)
                .foregroundStyle(WatchGuide.muted.opacity(0.7))
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isShown ? 1 : 0)
        .disabled(!isShown)
        .accessibilityHidden(!isShown)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityIdentifier(identifier)
    }

    // MARK: Genres

    private var genreSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: "Favorite genres")
                    .font(.footnote.weight(.semibold))
                    .textCase(.uppercase)
                    .tracking(0.8)
                    .foregroundStyle(WatchGuide.muted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                genreCount
            }
            fieldNote("Pick up to \(ProfileGenreOption.maxPicks). They show on your profile.")
            FlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(ProfileGenreOption.curatedOptions) { genre in
                    GenreChip(genre: genre, isSelected: model.isGenreSelected(genre.id)) {
                        model.toggleGenre(genre.id)
                    }
                }
            }
            .padding(.top, 4)
            if model.isGenreLimitNoticeShown {
                fieldNote("Pick up to \(ProfileGenreOption.maxPicks).", isError: true)
                    .accessibilityIdentifier("edit-profile-genre-limit")
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.isGenreLimitNoticeShown)
        .onChange(of: model.refusedGenrePicks) {
            AccessibilityNotification.Announcement("Pick up to \(ProfileGenreOption.maxPicks).").post()
        }
    }

    private var genreCount: some View {
        Text(verbatim: "\(model.genreIDs.count) of \(ProfileGenreOption.maxPicks)")
            .font(.footnote.weight(.semibold).monospacedDigit())
            .foregroundStyle(WatchGuide.muted)
            .accessibilityLabel(Text(verbatim: "\(model.genreIDs.count) of \(ProfileGenreOption.maxPicks) picked"))
            .accessibilityIdentifier("edit-profile-genre-count")
    }

    private func fieldNote(_ text: String, isError: Bool = false) -> some View {
        Text(verbatim: text)
            .font(.footnote)
            .foregroundStyle(isError ? StampMark.color : WatchGuide.muted)
            .fixedSize(horizontal: false, vertical: true)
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

// MARK: - Genre chip

/// One genre to pick. Picked chips are filled with ink and carry a check.
private struct GenreChip: View {
    let genre: ProfileGenreOption
    let isSelected: Bool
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
        .accessibilityIdentifier("edit-profile-genre-\(genre.id)")
    }
}
