import Combine
import Foundation
import os

/// Profile fields as stored on `users/{uid}`. Nil means the field is absent.
nonisolated struct RemoteProfile: Equatable, Sendable {
    var displayName: String?
    var username: String?
    var providerIDs: [Int]?
    var photoUpdatedAt: Date?

    var hasProfileFields: Bool {
        displayName != nil || username != nil || providerIDs != nil || photoUpdatedAt != nil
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

nonisolated struct ProfileUpload: Equatable, Sendable {
    var displayName: String
    /// Nil removes the username.
    var username: String?
    var providerIDs: [Int]
    var photo: ProfilePhotoUpload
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
            "displayName": upload.displayName,
            "providerIDs": upload.providerIDs,
            "updatedAt": FieldValue.serverTimestamp()
        ]
        if isNewDocument {
            fields["schemaVersion"] = 1
            fields["createdAt"] = FieldValue.serverTimestamp()
        }
        if let username = upload.username {
            fields["username"] = username
        } else if !isNewDocument {
            fields["username"] = FieldValue.delete()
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
            photoUpdatedAt: (data["photoUpdatedAt"] as? Timestamp)?.dateValue()
        )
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

/// Keeps a signed-in account's profile in step with `users/{uid}`.
///
/// The device copy in `ProfileSettingsStore` is the offline cache. Guests and
/// signed-out sessions never sync. On sign-out the device copy of the account's
/// profile and photo is deleted; it returns from the account on the next sign-in.
@MainActor
final class ProfileSyncController {
    /// The rules allow one photo change every 5 seconds.
    static let photoWriteInterval: Duration = .milliseconds(5_500)

    private struct Account: Equatable {
        let uid: String
        let scope: ProfileScopeKey
    }

    private let service: any ProfileSyncServicing
    private let store: ProfileSettingsStore
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: () -> ContinuousClock.Instant
    private let logger = Logger(subsystem: "bingeable", category: "ProfileSync")

    private var account: Account?
    private var generation = 0
    private var observation: ProfileObservation?
    private var localChangesSubscription: AnyCancellable?
    /// Whether the user document is known to exist on the server; nil until the first server snapshot.
    private var remoteDocumentExists: Bool?
    private var didConsiderInitialUpload = false
    private var transactionsInFlight = 0
    private var deferredSnapshot: ProfileDocumentSnapshot?
    private var writeTail: Task<Void, Never>?
    private var lastPhotoWrite: ContinuousClock.Instant?
    /// Set while this device's own photo upload has not been seen back from the server.
    private var awaitingOwnPhotoStamp = false
    private var photoFetchStamp: Date?

    init(
        service: any ProfileSyncServicing,
        store: ProfileSettingsStore,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.service = service
        self.store = store
        self.sleep = sleep
        self.now = now
    }

    /// The uid currently syncing, if any.
    var activeUserID: String? { account?.uid }

    /// Call with every `SessionManager.authState` value, including the first.
    func authStateDidChange(_ state: SessionManager.AuthState) {
        switch state {
        case let .signedIn(uid, email):
            let next = Account(uid: uid, scope: ProfileScopeKey(accountUID: uid, email: email))
            guard next != account else { return }
            signOut()
            start(next)
        case .guestLocal, .signedOut:
            signOut()
        }
    }

    /// Stops syncing and deletes this device's copy of the account's profile and photo.
    func signOut() {
        guard let account else { return }
        stop()
        store.removeDeviceCopy(for: account.scope)
    }

    private func start(_ next: Account) {
        account = next
        generation += 1
        remoteDocumentExists = nil
        didConsiderInitialUpload = false
        deferredSnapshot = nil
        awaitingOwnPhotoStamp = false
        photoFetchStamp = nil
        let generation = generation

        localChangesSubscription = store.localChanges
            .filter { $0.scope == next.scope }
            .sink { [weak self] change in self?.enqueueWrite(change, generation: generation) }

        do {
            observation = try service.observeProfile(for: next.uid) { [weak self] result in
                guard let self, self.generation == generation else { return }
                switch result {
                case let .success(snapshot): self.receive(snapshot, generation: generation)
                case let .failure(error): self.logger.error("Profile listener failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            logger.error("Profile sync unavailable: \(error.localizedDescription, privacy: .public)")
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
    }

    // MARK: Receiving

    private func receive(_ snapshot: ProfileDocumentSnapshot, generation: Int) {
        // Pending writes are this device's own edits, already in the store.
        guard !snapshot.hasPendingWrites else { return }
        // A transaction is not applied locally first, so an older server copy can
        // arrive while it runs. Hold it until the transaction settles.
        guard transactionsInFlight == 0 else {
            deferredSnapshot = snapshot
            return
        }
        if !snapshot.isFromCache { remoteDocumentExists = snapshot.profile != nil }

        guard let remote = snapshot.profile, remote.hasProfileFields else {
            if !snapshot.isFromCache { considerInitialUpload(generation: generation) }
            return
        }
        didConsiderInitialUpload = true
        apply(remote, generation: generation)
    }

    private func apply(_ remote: RemoteProfile, generation: Int) {
        guard let account else { return }
        let local = store.storedSettings(for: account.scope) ?? .defaults(for: account.scope)
        var merged = local
        merged.displayName = remote.displayName ?? account.scope.defaultDisplayName
        merged.username = ProfileUsername.sanitized(remote.username ?? "")
        let curated = Set(ProfileProviderOption.curatedOptions.map(\.id))
        merged.subscribedProviderIDs = Set(remote.providerIDs ?? []).intersection(curated)
        merged.accountUID = account.uid

        if remote.photoUpdatedAt != local.photoUpdatedAt {
            if awaitingOwnPhotoStamp, remote.photoUpdatedAt != nil {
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
                guard let self, self.generation == generation, self.account == account else {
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
        // Only settings that belong to this account. Settings saved before sync
        // existed carry no uid and are claimed by the account using their scope.
        guard local.accountUID == nil || local.accountUID == account.uid else { return }
        let defaults = ProfileSettings.defaults(for: account.scope)
        let hasContent = local.displayName != defaults.displayName
            || !local.username.isEmpty
            || !local.subscribedProviderIDs.isEmpty
            || local.photoFileName != nil
        guard hasContent else { return }

        transactionsInFlight += 1
        Task { [weak self, service, store] in
            var upload = Self.upload(from: local, photo: .unchanged)
            if let name = local.photoFileName,
               let jpeg = try? await store.photoStore.uploadData(forFileName: name, scope: account.scope) {
                upload.photo = .replace(jpeg)
            }
            var wrote = false
            do {
                wrote = try await service.uploadIfAbsent(upload, for: account.uid)
            } catch {
                self?.logger.error("First profile upload failed: \(error.localizedDescription, privacy: .public)")
            }
            guard let self else { return }
            if wrote, self.generation == generation, self.account == account {
                if case .replace = upload.photo { self.awaitingOwnPhotoStamp = true }
                var settings = store.storedSettings(for: account.scope) ?? local
                settings.accountUID = account.uid
                store.applySynced(settings, scope: account.scope)
            }
            self.transactionDidFinish(generation: generation, wrote: wrote ? upload : nil)
        }
    }

    // MARK: Writing

    private func enqueueWrite(_ change: ProfileSettingsChange, generation: Int) {
        guard let account else { return }
        let previous = writeTail
        writeTail = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            await self.write(change, account: account, generation: generation)
        }
    }

    private func write(_ change: ProfileSettingsChange, account: Account, generation: Int) async {
        var photo = ProfilePhotoUpload.unchanged
        if change.previous.photoFileName != change.current.photoFileName {
            if let name = change.current.photoFileName {
                guard let jpeg = try? await store.photoStore.uploadData(forFileName: name, scope: account.scope) else {
                    logger.error("Profile photo could not be prepared for upload")
                    return
                }
                photo = .replace(jpeg)
            } else {
                photo = .remove
            }
        }
        if photo != .unchanged {
            if let lastPhotoWrite {
                let wait = Self.photoWriteInterval - lastPhotoWrite.duration(to: now())
                if wait > .zero { try? await sleep(wait) }
            }
            guard self.generation == generation else { return }
            lastPhotoWrite = now()
            if case .replace = photo { awaitingOwnPhotoStamp = true }
        }

        let upload = Self.upload(from: change.current, photo: photo)
        let documentExists = remoteDocumentExists == true
        if !documentExists { transactionsInFlight += 1 }
        var wrote: ProfileUpload?
        do {
            try await service.write(upload, for: account.uid, documentExists: documentExists)
            wrote = upload
            if self.generation == generation {
                if !documentExists { remoteDocumentExists = true }
                markSynced(account: account)
            }
        } catch {
            if case .replace = photo { awaitingOwnPhotoStamp = false }
            logger.error("Profile write failed: \(error.localizedDescription, privacy: .public)")
        }
        if !documentExists { transactionDidFinish(generation: generation, wrote: wrote) }
    }

    private func markSynced(account: Account) {
        guard var settings = store.storedSettings(for: account.scope), settings.accountUID != account.uid else { return }
        settings.accountUID = account.uid
        store.applySynced(settings, scope: account.scope)
    }

    /// Replays a snapshot held during a transaction. After a successful write, a
    /// held copy that doesn't show the written fields predates it and is dropped.
    private func transactionDidFinish(generation: Int, wrote: ProfileUpload?) {
        guard self.generation == generation else { return }
        transactionsInFlight = max(0, transactionsInFlight - 1)
        guard transactionsInFlight == 0, let snapshot = deferredSnapshot else { return }
        deferredSnapshot = nil
        if let wrote, !Self.snapshot(snapshot, shows: wrote) { return }
        receive(snapshot, generation: generation)
    }

    private static func snapshot(_ snapshot: ProfileDocumentSnapshot, shows upload: ProfileUpload) -> Bool {
        guard let remote = snapshot.profile else { return false }
        return remote.displayName == upload.displayName
            && remote.username == upload.username
            && Set(remote.providerIDs ?? []) == Set(upload.providerIDs)
    }

    static func upload(from settings: ProfileSettings, photo: ProfilePhotoUpload) -> ProfileUpload {
        ProfileUpload(
            displayName: settings.displayName,
            username: settings.username.isEmpty ? nil : settings.username,
            providerIDs: settings.subscribedProviderIDs.sorted(),
            photo: photo
        )
    }
}
