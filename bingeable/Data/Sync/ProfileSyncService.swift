import Combine
import Foundation
import os

/// Profile fields as stored on `users/{uid}`. Nil means the field is absent.
nonisolated struct RemoteProfile: Equatable, Sendable {
    var displayName: String?
    var username: String?
    var providerIDs: [Int]?
    var photoUpdatedAt: Date?
    /// Server time of the last write to the document. Not a profile field.
    var updatedAt: Date?
    var bio: String?
    /// Curated ids only, each once, at most five (see `ProfileGenreOption.sanitized`).
    var genreIDs: [Int]?

    /// Whether the document holds anything a device uploads. The username isn't counted: a
    /// claim adds it on its own, before the rest of a new account's profile arrives.
    var hasProfileFields: Bool {
        displayName != nil || providerIDs != nil || photoUpdatedAt != nil || bio != nil || genreIDs != nil
    }
}

nonisolated struct ProfileDocumentSnapshot: Equatable, Sendable {
    /// Nil when the user document does not exist.
    let profile: RemoteProfile?
    let isFromCache: Bool
    let hasPendingWrites: Bool
}

nonisolated enum ProfilePhotoUpload: Equatable, Sendable {
    case unchanged
    /// A 256 px JPEG of at most 200 KB.
    case replace(Data)
    case remove
}

/// What a profile write sends. It never carries a username: that is set only by claiming
/// one (see `UsernameServicing`), and a merged write leaves it as it is.
nonisolated struct ProfileUpload: Equatable, Sendable {
    /// Nil leaves the account's name as it is. "" means no name: the field is left out of a
    /// new document and removed from an existing one, never stored as an empty string.
    var displayName: String?
    var providerIDs: [Int]
    var photo: ProfilePhotoUpload
    /// Nil leaves the account's bio as it is. "" removes it, the same as an empty name.
    var bio: String?
    /// Nil leaves the account's genres as they are.
    var genreIDs: [Int]?
}

@MainActor
final class ProfileObservation {
    private var cancellation: (() -> Void)?

    init(_ cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
    }

    func cancel() {
        cancellation?()
        cancellation = nil
    }

    isolated deinit { cancel() }
}

protocol ProfileSyncServicing {
    /// Listens to `users/{uid}` only. The photo is fetched separately.
    func observeProfile(
        for userID: String, onChange: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation
    /// Writes the profile. When the user document may not exist yet, the write
    /// runs in a transaction that creates it in full.
    func write(_ upload: ProfileUpload, for userID: String, documentExists: Bool) async throws
    /// Uploads a device's profile once, in a transaction that writes only if the
    /// account has no profile fields yet. Returns whether it wrote.
    func uploadIfAbsent(_ upload: ProfileUpload, for userID: String) async throws -> Bool
    /// The stored photo bytes, or nil when the account has no photo.
    func fetchPhoto(for userID: String) async throws -> Data?
}

final class NoopProfileSyncService: ProfileSyncServicing {
    func observeProfile(
        for _: String, onChange _: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation {
        throw ProfileSyncServiceError.unavailable
    }

    func write(_: ProfileUpload, for _: String, documentExists _: Bool) async throws {
        throw ProfileSyncServiceError.unavailable
    }

    func uploadIfAbsent(_: ProfileUpload, for _: String) async throws -> Bool {
        throw ProfileSyncServiceError.unavailable
    }

    func fetchPhoto(for _: String) async throws -> Data? {
        throw ProfileSyncServiceError.unavailable
    }
}

enum ProfileSyncServiceError: LocalizedError {
    case unavailable
    case invalidUserID

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Profile sync is unavailable."
        case .invalidUserID:
            return "Invalid user identifier for profile sync."
        }
    }
}

#if canImport(FirebaseFirestore)
import FirebaseFirestore

final class FirestoreProfileSyncService: ProfileSyncServicing {
    private let firestore = FirebaseBootstrap.firestore

    func observeProfile(
        for userID: String, onChange: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation {
        let document = try userDocument(for: userID)
        let registration = document.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
            // Firestore uses its default main callback queue in this app.
            MainActor.assumeIsolated {
                onChange(Result {
                    if let error { throw error }
                    guard let snapshot else { throw ProfileSyncServiceError.unavailable }
                    return ProfileDocumentSnapshot(
                        profile: snapshot.data().map(Self.remoteProfile(from:)),
                        isFromCache: snapshot.metadata.isFromCache,
                        hasPendingWrites: snapshot.metadata.hasPendingWrites
                    )
                })
            }
        }
        return ProfileObservation { registration.remove() }
    }

    func write(_ upload: ProfileUpload, for userID: String, documentExists: Bool) async throws {
        let document = try userDocument(for: userID)
        let photo = document.collection("profile").document("photo")
        guard !documentExists else {
            // A batch is applied locally at once and sent when the device is online.
            let batch = document.firestore.batch()
            batch.setData(Self.userFields(upload, isNewDocument: false), forDocument: document, merge: true)
            Self.addPhotoWrite(upload.photo, to: photo) { batch.setData($0, forDocument: $1) } delete: { batch.deleteDocument($0) }
            try await batch.commit()
            return
        }
        _ = try await document.firestore.runTransaction { @Sendable transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(document)
                transaction.setData(Self.userFields(upload, isNewDocument: !snapshot.exists), forDocument: document, merge: true)
                Self.addPhotoWrite(upload.photo, to: photo) { transaction.setData($0, forDocument: $1) } delete: {
                    transaction.deleteDocument($0)
                }
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
    }

    func uploadIfAbsent(_ upload: ProfileUpload, for userID: String) async throws -> Bool {
        let document = try userDocument(for: userID)
        let photo = document.collection("profile").document("photo")
        let result = try await document.firestore.runTransaction { @Sendable transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(document)
                if let data = snapshot.data(), Self.remoteProfile(from: data).hasProfileFields {
                    return false
                }
                transaction.setData(Self.userFields(upload, isNewDocument: !snapshot.exists), forDocument: document, merge: true)
                Self.addPhotoWrite(upload.photo, to: photo) { transaction.setData($0, forDocument: $1) } delete: { _ in }
                return true
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        return result as? Bool ?? false
    }

    func fetchPhoto(for userID: String) async throws -> Data? {
        let snapshot = try await userDocument(for: userID).collection("profile").document("photo").getDocument()
        guard snapshot.exists else { return nil }
        return snapshot.data()?["jpeg"] as? Data
    }

    private func userDocument(for userID: String) throws -> DocumentReference {
        guard let firestore else { throw ProfileSyncServiceError.unavailable }
        let normalized = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !normalized.contains("/") else { throw ProfileSyncServiceError.invalidUserID }
        return firestore.collection("users").document(normalized)
    }

    /// Fields for `users/{uid}`. Every timestamp comes from the server clock.
    /// A new document is written in full, as the rules require.
    nonisolated static func userFields(_ upload: ProfileUpload, isNewDocument: Bool) -> [String: Any] {
        var fields: [String: Any] = [
            "providerIDs": upload.providerIDs,
            "updatedAt": FieldValue.serverTimestamp()
        ]
        if isNewDocument {
            fields["schemaVersion"] = 1
            fields["createdAt"] = FieldValue.serverTimestamp()
        }
        switch upload.displayName {
        case nil:
            break
        case let name? where !name.isEmpty:
            fields["displayName"] = name
        case _? where !isNewDocument:
            fields["displayName"] = FieldValue.delete()
        default:
            break
        }
        switch upload.bio {
        case nil:
            break
        case let bio? where !bio.isEmpty:
            fields["bio"] = bio
        case _? where !isNewDocument:
            fields["bio"] = FieldValue.delete()
        default:
            break
        }
        if let genreIDs = upload.genreIDs, !(isNewDocument && genreIDs.isEmpty) {
            fields["genreIDs"] = genreIDs
        }
        switch upload.photo {
        case .unchanged:
            break
        case .replace:
            fields["photoUpdatedAt"] = FieldValue.serverTimestamp()
        case .remove:
            if !isNewDocument { fields["photoUpdatedAt"] = FieldValue.delete() }
        }
        return fields
    }

    nonisolated static func photoFields(_ jpeg: Data) -> [String: Any] {
        ["schemaVersion": 1, "jpeg": jpeg, "updatedAt": FieldValue.serverTimestamp()]
    }

    private nonisolated static func addPhotoWrite(
        _ photo: ProfilePhotoUpload,
        to document: DocumentReference,
        set: ([String: Any], DocumentReference) -> Void,
        delete: (DocumentReference) -> Void
    ) {
        switch photo {
        case .unchanged: break
        case let .replace(jpeg): set(photoFields(jpeg), document)
        case .remove: delete(document)
        }
    }

    nonisolated static func remoteProfile(from data: [String: Any]) -> RemoteProfile {
        RemoteProfile(
            displayName: data["displayName"] as? String,
            username: data["username"] as? String,
            providerIDs: (data["providerIDs"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue },
            photoUpdatedAt: (data["photoUpdatedAt"] as? Timestamp)?.dateValue(),
            updatedAt: (data["updatedAt"] as? Timestamp)?.dateValue(),
            bio: data["bio"] as? String,
            genreIDs: (data["genreIDs"] as? [Any]).map { ProfileGenreOption.sanitized($0.compactMap(Self.wholeNumber)) }
        )
    }

    /// A whole number stored as an integer or a float, never a Boolean.
    private nonisolated static func wholeNumber(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.rounded() == double, abs(double) < 1e9 else { return nil }
        return number.intValue
    }
}
#else
final class FirestoreProfileSyncService: ProfileSyncServicing {
    func observeProfile(
        for _: String, onChange _: @escaping @MainActor (Result<ProfileDocumentSnapshot, Error>) -> Void
    ) throws -> ProfileObservation {
        throw ProfileSyncServiceError.unavailable
    }

    func write(_: ProfileUpload, for _: String, documentExists _: Bool) async throws {
        throw ProfileSyncServiceError.unavailable
    }

    func uploadIfAbsent(_: ProfileUpload, for _: String) async throws -> Bool {
        throw ProfileSyncServiceError.unavailable
    }

    func fetchPhoto(for _: String) async throws -> Data? {
        throw ProfileSyncServiceError.unavailable
    }
}
#endif

/// Told what the server says about the account's document, to find out whether the account was
/// deleted on another device.
@MainActor
protocol AccountDeletionWatching: AnyObject {
    /// The server has no document for an account this device knows had one.
    func accountDocumentIsMissing(uid: String)
    /// The server has the account's document.
    func accountDocumentIsPresent(uid: String)
    /// Whether nothing may be uploaded for the account, because it may be gone.
    func isSyncPaused(for uid: String) -> Bool
}

/// Keeps a signed-in account's profile in step with `users/{uid}`.
///
/// The device copy in `ProfileSettingsStore` is the offline cache. Edits stay
/// marked unsynced until the account confirms them. Guests and signed-out
/// sessions never sync. On sign-out the device copy is deleted only when the
/// account holds everything in it; otherwise it is kept and sent on the
/// account's next sign-in, unless the account has a newer copy by then.
@MainActor
final class ProfileSyncController {
    /// The rules allow one photo change every 5 seconds.
    static let photoWriteInterval: Duration = .milliseconds(5_500)

    private struct Account: Equatable {
        let uid: String
        var scope: ProfileScopeKey { .signedIn(uid) }
    }

    private let service: any ProfileSyncServicing
    private let store: ProfileSettingsStore
    /// Told what the account's username is, so the app can ask for one when it has none.
    private let usernameGate: AccountUsernameGate?
    private let deletionWatch: (any AccountDeletionWatching)?
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: () -> ContinuousClock.Instant
    private let logger = Logger(subsystem: "bingeable", category: "ProfileSync")

    private var account: Account?
    /// The account's email. Not part of `account`: it can change while the account stays the same.
    private var accountEmail: String?
    private var generation = 0
    private var observation: ProfileObservation?
    private var localChangesSubscription: AnyCancellable?
    /// Whether the user document exists; nil until a snapshot shows it or the server denies it.
    private var remoteDocumentExists: Bool?
    /// Whether this device's copy has been compared with the server's. Until then an unsent edit
    /// may be older than the account's own profile, so the end of a pause doesn't send it.
    private var hasComparedServerCopy = false
    /// Whether a missing document may mean the account was deleted: the server has shown this
    /// account's document before. Nil until then, when a confirmed username says so instead.
    private var expectsDocument: Bool?
    /// The latest snapshot received while sync was paused.
    private var pausedSnapshot: ProfileDocumentSnapshot?
    /// Set while a snapshot is being reported, which can end the pause: that snapshot is then
    /// newer than the one kept, and is handled next.
    private var isReportingDocument = false
    private var didConsiderInitialUpload = false
    /// Writes queued or running for the current account. Snapshots wait until they settle.
    private var writesInFlight = 0
    private var deferredSnapshot: ProfileDocumentSnapshot?
    private var writeTail: Task<Void, Never>?
    private var lastPhotoWrite: ContinuousClock.Instant?
    /// Set while this device's own photo upload has not been seen back from the server.
    private var awaitingOwnPhotoStamp = false
    private var photoFetchStamp: Date?
    /// The last profile this device wrote, to recognize its acknowledgement.
    private var lastWritten: ProfileUpload?
    /// Set when an unsynced photo could not be prepared; it is tried again on the next start.
    private var photoRetryWaitsForNextStart = false
    /// The account's display name in the last copy seen or written ("" for none), nil until
    /// known. A write leaves the name out when it matches, so a name saved before the
    /// current rules is never sent back.
    private var accountDisplayName: String?
    /// The account's bio and genres in the last copy seen or written, nil until known. Like
    /// the name, a write leaves them out when they match.
    private var accountBio: String?
    private var accountGenreIDs: [Int]?

    init(
        service: any ProfileSyncServicing,
        store: ProfileSettingsStore,
        usernameGate: AccountUsernameGate? = nil,
        deletionWatch: (any AccountDeletionWatching)? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.service = service
        self.store = store
        self.usernameGate = usernameGate
        self.deletionWatch = deletionWatch
        self.sleep = sleep
        self.now = now
    }

    /// The uid currently syncing, if any.
    var activeUserID: String? { account?.uid }

    /// Call with every `SessionManager.authState` value, including the first.
    func authStateDidChange(_ state: SessionManager.AuthState) {
        switch state {
        case let .signedIn(uid, email):
            accountEmail = email
            let next = Account(uid: uid)
            guard next != account else { return }
            signOut()
            start(next)
        case .guestLocal, .signedOut:
            signOut()
        }
    }

    /// Listens to `uid`'s document again after its sign-in was renewed, since Firestore may have
    /// closed the listener. Keeps the device copy, unsent edits and any write in progress. Does
    /// nothing if another account is active.
    func reconnect(uid: String) {
        guard let account, account.uid == uid else { return }
        observation?.cancel()
        observation = nil
        observe(account)
    }

    /// Stops syncing. Deletes this device's copy of the account's profile and
    /// photo when the account already holds all of it.
    func signOut() {
        usernameGate?.end()
        guard let account else { return }
        stop()
        guard let settings = store.storedSettings(for: account.scope) else { return }
        let confirmed = settings.accountUID == account.uid
            && !settings.hasUnsyncedChanges
            && !settings.hasUnsyncedPhoto
        if confirmed || !settings.hasContent(for: account.scope) {
            store.removeDeviceCopy(for: account.scope)
        } else {
            logger.notice("Kept an unsynced profile on this device after sign-out")
        }
    }

    private func start(_ next: Account) {
        account = next
        generation += 1
        remoteDocumentExists = nil
        hasComparedServerCopy = false
        expectsDocument = nil
        pausedSnapshot = nil
        didConsiderInitialUpload = false
        writesInFlight = 0
        deferredSnapshot = nil
        lastPhotoWrite = nil
        awaitingOwnPhotoStamp = false
        photoFetchStamp = nil
        lastWritten = nil
        photoRetryWaitsForNextStart = false
        accountDisplayName = nil
        accountBio = nil
        accountGenreIDs = nil
        let generation = generation
        // Only a username already confirmed for this account lets the app in before the
        // account's copy arrives.
        let known = store.storedSettings(for: next.scope).flatMap { $0.accountUID == next.uid ? $0.username : nil }
        usernameGate?.begin(uid: next.uid, knownUsername: known ?? "")

        localChangesSubscription = store.localChanges
            .filter { $0.scope == next.scope }
            .sink { [weak self] _ in self?.localEditDidHappen(generation: generation) }

        observe(next)
    }

    private func observe(_ next: Account) {
        let generation = generation
        do {
            observation = try service.observeProfile(for: next.uid) { [weak self] result in
                guard let self, self.generation == generation else { return }
                switch result {
                case let .success(snapshot): self.receive(snapshot, generation: generation)
                case let .failure(error):
                    self.logger.error("Profile listener failed: \(error.localizedDescription, privacy: .public)")
                    self.usernameGate?.listenerFailed(uid: next.uid)
                }
            }
        } catch {
            logger.error("Profile sync unavailable: \(error.localizedDescription, privacy: .public)")
            usernameGate?.syncUnavailable(uid: next.uid)
        }
    }

    private func stop() {
        generation += 1
        account = nil
        observation?.cancel()
        observation = nil
        localChangesSubscription = nil
        writeTail?.cancel()
        writeTail = nil
        writesInFlight = 0
        deferredSnapshot = nil
        pausedSnapshot = nil
    }

    // MARK: Deleted accounts

    private var isPaused: Bool {
        account.map { deletionWatch?.isSyncPaused(for: $0.uid) ?? false } ?? false
    }

    /// Call when sync may no longer be paused. Goes on with the last snapshot, or sends the
    /// edits that waited.
    func syncPauseDidChange() {
        guard let account, !isPaused, !isReportingDocument else { return }
        if let snapshot = pausedSnapshot ?? deferredSnapshot {
            // `receive` holds it again if a write is still running.
            pausedSnapshot = nil
            deferredSnapshot = nil
            // The account is still there without its document, so its absence says nothing more.
            if snapshot.profile == nil { expectsDocument = false }
            receive(snapshot, generation: generation)
            // A server copy sends the edits itself, if they still apply.
            guard snapshot.isFromCache else { return }
        }
        // Before that, the server's first snapshot decides what becomes of the edits.
        if hasComparedServerCopy, let local = store.storedSettings(for: account.scope), needsPush(local) {
            enqueuePush(generation: generation)
        }
    }

    /// Passes on what the server says about the document. Cached copies say nothing.
    private func reportDocument(in snapshot: ProfileDocumentSnapshot, account: Account) {
        guard !snapshot.isFromCache, !snapshot.hasPendingWrites else { return }
        isReportingDocument = true
        defer { isReportingDocument = false }
        if snapshot.profile != nil {
            expectsDocument = true
            deletionWatch?.accountDocumentIsPresent(uid: account.uid)
        } else if expectsDocument ?? hasConfirmedUsername(account) {
            deletionWatch?.accountDocumentIsMissing(uid: account.uid)
        }
    }

    private func hasConfirmedUsername(_ account: Account) -> Bool {
        store.storedSettings(for: account.scope).map { $0.accountUID == account.uid && !$0.username.isEmpty } ?? false
    }

    // MARK: Receiving

    private func receive(_ snapshot: ProfileDocumentSnapshot, generation: Int) {
        if let account { reportDocument(in: snapshot, account: account) }
        guard !isPaused else {
            // Until the account is known to be there, this must not ask for a username, clear
            // the saved one or upload anything.
            if !snapshot.hasPendingWrites {
                pausedSnapshot = snapshot
                deferredSnapshot = nil
            }
            return
        }
        pausedSnapshot = nil
        // Profile writes never touch the username, so every copy can report it.
        if let account {
            usernameGate?.accountReported(
                username: ProfileUsername.sanitized(snapshot.profile?.username ?? ""),
                fromServer: !snapshot.isFromCache && !snapshot.hasPendingWrites,
                uid: account.uid
            )
        }
        // Pending writes are this device's own edits, already in the store.
        guard !snapshot.hasPendingWrites else { return }
        // A server copy that arrives while a write is queued or running can
        // predate it. Hold it until the writes settle.
        guard writesInFlight == 0 else {
            deferredSnapshot = snapshot
            return
        }
        // A cached copy is enough here: only deleting the account removes the document, and only
        // a server copy counts as news of that (see `reportDocument`).
        if snapshot.profile != nil {
            remoteDocumentExists = true
        } else if !snapshot.isFromCache {
            remoteDocumentExists = false
        }
        if !snapshot.isFromCache { hasComparedServerCopy = true }
        guard let account else { return }
        if let profile = snapshot.profile {
            accountDisplayName = profile.displayName ?? ""
            accountBio = profile.bio ?? ""
            accountGenreIDs = profile.genreIDs ?? []
        } else if !snapshot.isFromCache {
            accountDisplayName = ""
            accountBio = ""
            accountGenreIDs = []
        }
        reconcileUsername(with: snapshot, account: account)
        let local = store.storedSettings(for: account.scope)
        // A copy stamped with another uid is not this account's to send.
        let ownsLocal = local.map { $0.accountUID == nil || $0.accountUID == account.uid } ?? false
        let hasUnsynced = ownsLocal && (local.map { $0.hasUnsyncedChanges || $0.hasUnsyncedPhoto } ?? false)
        let isOwnEcho = snapshot.profile.map { profile in lastWritten.map { Self.profile(profile, shows: $0) } ?? false } ?? false
        // No write is running here, so a server copy already holds every write this device
        // made. Once one is seen, the last upload is settled: a later copy that happens to
        // match it is someone else's change, and must go through the baseline check.
        if !snapshot.isFromCache { lastWritten = nil }

        guard let remote = snapshot.profile, remote.hasProfileFields else {
            guard !snapshot.isFromCache else { return }
            if hasUnsynced {
                didConsiderInitialUpload = true
                if let local, needsPush(local) { enqueuePush(generation: generation) }
            } else {
                considerInitialUpload(generation: generation)
            }
            return
        }
        didConsiderInitialUpload = true

        guard hasUnsynced, var local else {
            apply(remote, fromCache: snapshot.isFromCache, discardingUnsynced: true, generation: generation)
            return
        }
        if isOwnEcho {
            // The account's copy of this device's own write. What is still
            // unsynced (an edit made since, or a photo waiting for a retry) stays.
            local.serverUpdatedAt = remote.updatedAt
            local.syncBaseline = remote.updatedAt
            local.accountUID = account.uid
            Self.adoptUneditedFields(from: remote, into: &local)
            store.applySynced(local, scope: account.scope)
            if !snapshot.isFromCache, needsPush(local) { enqueuePush(generation: generation) }
            return
        }
        // Send the edits only if nobody changed the account since they began.
        let accountUnchanged: Bool
        if let remoteTime = remote.updatedAt {
            accountUnchanged = local.syncBaseline.map { remoteTime <= $0 } ?? false
        } else {
            accountUnchanged = true
        }
        if accountUnchanged {
            // The edits go, but a bio or genres this device never edited come from the account.
            var adopted = local
            Self.adoptUneditedFields(from: remote, into: &adopted)
            if adopted != local { store.applySynced(adopted, scope: account.scope) }
            if !snapshot.isFromCache, needsPush(adopted) { enqueuePush(generation: generation) }
        } else {
            apply(remote, fromCache: snapshot.isFromCache, discardingUnsynced: true, generation: generation)
        }
    }

    /// Takes the account's bio and genres for whichever of them this device hasn't edited.
    private static func adoptUneditedFields(from remote: RemoteProfile, into local: inout ProfileSettings) {
        if !local.hasUnsyncedBio { local.profileBio = remote.bio ?? "" }
        if !local.hasUnsyncedGenres { local.favoriteGenreIDs = ProfileGenreOption.sanitized(remote.genreIDs ?? []) }
    }

    /// Whether the copy holds something a push could send now.
    private func needsPush(_ settings: ProfileSettings) -> Bool {
        settings.hasUnsyncedChanges || (settings.hasUnsyncedPhoto && !photoRetryWaitsForNextStart)
    }

    /// An edit made while signed in belongs to this account.
    private func localEditDidHappen(generation: Int) {
        guard let account, self.generation == generation else { return }
        if var settings = store.storedSettings(for: account.scope), settings.accountUID != account.uid {
            settings.accountUID = account.uid
            store.applySynced(settings, scope: account.scope)
        }
        enqueuePush(generation: generation)
    }

    private func apply(_ remote: RemoteProfile, fromCache: Bool, discardingUnsynced: Bool, generation: Int) {
        guard let account else { return }
        let local = store.storedSettings(for: account.scope) ?? .defaults(for: account.scope)
        var merged = local
        merged.displayName = remote.displayName ?? account.scope.defaultDisplayName
        // Older versions filled in the email's first part when there was no name.
        if !local.hasEditedProfile, let email = accountEmail, email.contains("@"),
           let emailName = email.split(separator: "@", maxSplits: 1).first, merged.displayName == String(emailName) {
            merged.displayName = account.scope.defaultDisplayName
        }
        // Set here too, for a scope with no device copy yet. A cached copy without one
        // doesn't clear it (see `reconcileUsername`).
        let username = accountUsername(remote.username, account: account)
        if !username.isEmpty || !fromCache { merged.username = username }
        let curated = Set(ProfileProviderOption.curatedOptions.map(\.id))
        merged.subscribedProviderIDs = Set(remote.providerIDs ?? []).intersection(curated)
        merged.profileBio = remote.bio ?? ""
        merged.favoriteGenreIDs = ProfileGenreOption.sanitized(remote.genreIDs ?? [])
        merged.accountUID = account.uid
        merged.serverUpdatedAt = remote.updatedAt
        if discardingUnsynced {
            merged.hasUnsyncedChanges = false
            merged.hasUnsyncedPhoto = false
            merged.hasUnsyncedBio = false
            merged.hasUnsyncedGenres = false
        }
        if remote.photoUpdatedAt != local.photoUpdatedAt || (discardingUnsynced && local.hasUnsyncedPhoto) {
            if awaitingOwnPhotoStamp, !discardingUnsynced, remote.photoUpdatedAt != nil {
                // The server's stamp for the photo this device just sent.
                awaitingOwnPhotoStamp = false
                merged.photoUpdatedAt = remote.photoUpdatedAt
            } else if let stamp = remote.photoUpdatedAt {
                fetchPhoto(stamp: stamp, generation: generation)
            } else {
                merged.photoFileName = nil
                merged.photoUpdatedAt = nil
            }
        }

        if merged != local {
            store.applySynced(merged, scope: account.scope)
        }
    }

    /// The account's username, or one this device just claimed for it that the copy
    /// doesn't show yet. "" when it has none.
    private func accountUsername(_ remote: String?, account: Account) -> String {
        let name = ProfileUsername.sanitized(remote ?? "")
        return name.isEmpty ? (usernameGate?.claimedUsername(for: account.uid) ?? "") : name
    }

    /// Makes the device copy show the account's username. A device username the account
    /// doesn't have is cleared, never sent. A cached copy without one isn't trusted to clear
    /// it, since a claim from another device may not have reached the cache yet.
    private func reconcileUsername(with snapshot: ProfileDocumentSnapshot, account: Account) {
        guard var local = store.storedSettings(for: account.scope) else { return }
        let name = accountUsername(snapshot.profile?.username, account: account)
        guard local.username != name, !snapshot.isFromCache || !name.isEmpty else { return }
        local.username = name
        store.applySynced(local, scope: account.scope)
    }

    private func fetchPhoto(stamp: Date, generation: Int) {
        guard photoFetchStamp != stamp, let account else { return }
        photoFetchStamp = stamp
        Task { [weak self, service, store] in
            do {
                let data = try await service.fetchPhoto(for: account.uid)
                var fileName: String?
                if let data {
                    fileName = try await store.photoStore.storeDownloadedPhoto(data, for: account.scope)
                }
                guard let self, self.generation == generation, self.account == account,
                      store.storedSettings(for: account.scope)?.hasUnsyncedPhoto != true else {
                    if let fileName { store.photoStore.delete(fileName: fileName) }
                    return
                }
                var settings = store.storedSettings(for: account.scope) ?? .defaults(for: account.scope)
                settings.photoFileName = fileName
                settings.photoUpdatedAt = stamp
                store.applySynced(settings, scope: account.scope)
            } catch {
                self?.logger.error("Profile photo was not stored: \(error.localizedDescription, privacy: .public)")
                if let self, self.photoFetchStamp == stamp { self.photoFetchStamp = nil }
            }
        }
    }

    // MARK: First sign-in upload

    private func considerInitialUpload(generation: Int) {
        guard !didConsiderInitialUpload, let account else { return }
        didConsiderInitialUpload = true
        guard let local = store.storedSettings(for: account.scope) else { return }
        // Only settings that belong to this account. Settings that never synced carry no uid
        // and are claimed by the account using their scope.
        guard local.accountUID == nil || local.accountUID == account.uid else { return }
        guard local.hasContent(for: account.scope) else { return }

        writesInFlight += 1
        Task { [weak self, service, store] in
            var upload = Self.upload(from: local, photo: .unchanged, account: self?.accountCopy ?? .unknown)
            if let name = local.photoFileName,
               let jpeg = try? await store.photoStore.uploadData(forFileName: name, scope: account.scope) {
                upload.photo = .replace(jpeg)
            }
            var wrote = false
            // Tried again from the snapshot that arrives, or was kept, when the pause ends.
            if let self, self.generation != generation || self.isPaused {
                if self.generation == generation { self.didConsiderInitialUpload = false }
                self.writeDidFinish(generation: generation, wrote: nil)
                return
            }
            do {
                wrote = try await service.uploadIfAbsent(upload, for: account.uid)
            } catch {
                self?.logger.error("First profile upload failed: \(error.localizedDescription, privacy: .public)")
            }
            guard let self, self.generation == generation, self.account == account else { return }
            if wrote {
                if case .replace = upload.photo { self.awaitingOwnPhotoStamp = true }
                self.remoteDocumentExists = true
                var settings = store.storedSettings(for: account.scope) ?? local
                settings.accountUID = account.uid
                store.applySynced(settings, scope: account.scope)
            }
            self.writeDidFinish(generation: generation, wrote: wrote ? upload : nil)
        }
    }

    // MARK: Writing

    /// Sends whatever the device copy holds that the account hasn't confirmed.
    /// Each run reads the latest copy, so queued runs coalesce.
    private func enqueuePush(generation: Int) {
        guard let account, self.generation == generation else { return }
        writesInFlight += 1
        let previous = writeTail
        writeTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var wrote: ProfileUpload?
            if !Task.isCancelled, self.generation == generation, !self.isPaused {
                wrote = await self.push(account: account, generation: generation)
            }
            self.writeDidFinish(generation: generation, wrote: wrote)
        }
    }

    /// Returns what was written, or nil when nothing was written.
    private func push(account: Account, generation: Int) async -> ProfileUpload? {
        guard var local = store.storedSettings(for: account.scope),
              local.accountUID == nil || local.accountUID == account.uid,
              needsPush(local) else { return nil }

        var photo = ProfilePhotoUpload.unchanged
        if local.hasUnsyncedPhoto, !photoRetryWaitsForNextStart {
            if let name = local.photoFileName {
                let file = store.photoStore.url(forFileName: name)
                if !FileManager.default.fileExists(atPath: file.path) {
                    // Nothing left to send. The account's photo returns on the next snapshot.
                    local.photoFileName = nil
                    local.photoUpdatedAt = nil
                    local.hasUnsyncedPhoto = false
                    store.applySynced(local, scope: account.scope)
                } else if let jpeg = try? await store.photoStore.uploadData(forFileName: name, scope: account.scope) {
                    photo = .replace(jpeg)
                } else {
                    // The other fields still go; the photo stays unsynced until the next start.
                    photoRetryWaitsForNextStart = true
                    logger.error("Profile photo could not be prepared for upload")
                }
            } else {
                photo = .remove
            }
        }
        guard local.hasUnsyncedChanges || photo != .unchanged else { return nil }
        if photo != .unchanged {
            if let lastPhotoWrite {
                let wait = Self.photoWriteInterval - lastPhotoWrite.duration(to: now())
                if wait > .zero { try? await sleep(wait) }
            }
            guard self.generation == generation, !isPaused else { return nil }
            lastPhotoWrite = now()
            if case .replace = photo { awaitingOwnPhotoStamp = true }
        }

        let upload = Self.upload(from: local, photo: photo, account: accountCopy)
        do {
            try await service.write(upload, for: account.uid, documentExists: remoteDocumentExists == true)
        } catch {
            if case .replace = photo { awaitingOwnPhotoStamp = false }
            // The edit stays marked unsynced and is sent again later.
            logger.error("Profile write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard self.generation == generation else { return upload }
        lastWritten = upload
        if let name = upload.displayName { accountDisplayName = name }
        if let bio = upload.bio { accountBio = bio }
        if let genreIDs = upload.genreIDs { accountGenreIDs = genreIDs }
        remoteDocumentExists = true
        markConfirmed(local, photo: photo, account: account)
        return upload
    }

    /// Clears the unsynced marks the write covered, unless the copy changed meanwhile.
    private func markConfirmed(_ sent: ProfileSettings, photo: ProfilePhotoUpload, account: Account) {
        guard var settings = store.storedSettings(for: account.scope) else { return }
        settings.accountUID = account.uid
        if settings.editedAt == sent.editedAt {
            settings.hasUnsyncedChanges = false
            settings.hasUnsyncedBio = false
            settings.hasUnsyncedGenres = false
        }
        if photo != .unchanged, settings.photoFileName == sent.photoFileName {
            settings.hasUnsyncedPhoto = false
        }
        store.applySynced(settings, scope: account.scope)
    }

    /// Replays a snapshot held while writes ran. After a successful write, a
    /// held copy that doesn't show the written fields predates it and is dropped.
    private func writeDidFinish(generation: Int, wrote: ProfileUpload?) {
        guard self.generation == generation else { return }
        writesInFlight = max(0, writesInFlight - 1)
        guard writesInFlight == 0, let snapshot = deferredSnapshot else { return }
        if let wrote, !Self.snapshot(snapshot, shows: wrote) {
            deferredSnapshot = nil
            return
        }
        // Kept for the end of the pause.
        guard !isPaused else { return }
        deferredSnapshot = nil
        receive(snapshot, generation: generation)
    }

    private static func snapshot(_ snapshot: ProfileDocumentSnapshot, shows upload: ProfileUpload) -> Bool {
        snapshot.profile.map { profile($0, shows: upload) } ?? false
    }

    static func profile(_ remote: RemoteProfile, shows upload: ProfileUpload) -> Bool {
        (upload.displayName.map { (remote.displayName ?? "") == $0 } ?? true)
            && Set(remote.providerIDs ?? []) == Set(upload.providerIDs)
            && (upload.bio.map { (remote.bio ?? "") == $0 } ?? true)
            && (upload.genreIDs.map { (remote.genreIDs ?? []) == $0 } ?? true)
    }

    /// What this device last knew of the account's own fields. Nil fields are not known yet.
    struct AccountCopy: Equatable {
        var displayName: String?
        var bio: String?
        var genreIDs: [Int]?

        static let unknown = AccountCopy()
    }

    private var accountCopy: AccountCopy {
        AccountCopy(displayName: accountDisplayName, bio: accountBio, genreIDs: accountGenreIDs)
    }

    /// A field is left out when it matches the account's, so an unchanged value is never
    /// rewritten. The bio and genres go only when edited on this device, so a device that
    /// never saw the account's can't clear them; a bio the person cleared is sent as a
    /// removal. A bio the app's own rules refuse is never sent. The older `bio` setting is
    /// never read here.
    static func upload(
        from settings: ProfileSettings, photo: ProfilePhotoUpload, account: AccountCopy = .unknown
    ) -> ProfileUpload {
        ProfileUpload(
            displayName: settings.displayName == account.displayName ? nil : settings.displayName,
            providerIDs: settings.subscribedProviderIDs.sorted(),
            photo: photo,
            bio: settings.hasUnsyncedBio ? uploadBio(settings.profileBio, account: account.bio) : nil,
            genreIDs: settings.hasUnsyncedGenres ? uploadGenres(settings.favoriteGenreIDs, account: account.genreIDs) : nil
        )
    }

    private static func uploadBio(_ bio: String, account: String?) -> String? {
        guard bio != account else { return nil }
        if bio.isEmpty { return "" }
        guard ProfileBio.normalized(bio) == bio, ProfileBio.problem(with: bio) == nil else { return nil }
        return bio
    }

    private static func uploadGenres(_ ids: [Int], account: [Int]?) -> [Int]? {
        let ids = ProfileGenreOption.sanitized(ids)
        return ids == account ? nil : ids
    }
}
