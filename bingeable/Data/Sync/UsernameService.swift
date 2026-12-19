import Foundation

nonisolated enum UsernameAvailability: Equatable, Sendable {
    case available
    /// Already claimed by this account.
    case yours
    case taken
}

nonisolated enum UsernameServiceError: Error, Equatable, Sendable {
    case taken
    case offline
    case unavailable
    case failed

    /// Firestore's error domain and the codes this maps.
    static let firestoreErrorDomain = "FIRFirestoreErrorDomain"
    static let permissionDeniedCode = 7
    static let deadlineExceededCode = 4
    static let unavailableCode = 14

    /// A refused read or write of `usernames/{name}` means someone else has the name.
    static func from(_ error: Error) -> UsernameServiceError {
        if let mapped = error as? UsernameServiceError { return mapped }
        if error is ProfileSyncServiceError { return .unavailable }
        if CatalogCredentialFailure.isOffline(error) { return .offline }
        let nsError = error as NSError
        guard nsError.domain == firestoreErrorDomain else { return .failed }
        switch nsError.code {
        case permissionDeniedCode: return .taken
        case unavailableCode, deadlineExceededCode: return .offline
        default: return .failed
        }
    }
}

/// Checks and claims usernames. Both need a connection: neither goes through the offline
/// write queue, so a claim either finishes while the app waits or fails.
protocol UsernameServicing {
    func availability(of name: String, for uid: String) async throws(UsernameServiceError) -> UsernameAvailability
    /// Sets `users/{uid}.username` and creates `usernames/{name}` in one write.
    func claim(_ name: String, for uid: String) async throws(UsernameServiceError)
}

struct UnavailableUsernameService: UsernameServicing {
    func availability(of _: String, for _: String) async throws(UsernameServiceError) -> UsernameAvailability {
        throw .unavailable
    }

    func claim(_: String, for _: String) async throws(UsernameServiceError) {
        throw .unavailable
    }
}

#if canImport(FirebaseFirestore)
import FirebaseFirestore

struct FirestoreUsernameService: UsernameServicing {
    func availability(of name: String, for uid: String) async throws(UsernameServiceError) -> UsernameAvailability {
        do {
            let snapshot = try await reference(for: name).getDocument(source: .server)
            guard snapshot.exists else { return .available }
            return snapshot.data()?["uid"] as? String == uid ? .yours : .taken
        } catch {
            throw UsernameServiceError.from(error)
        }
    }

    func claim(_ name: String, for uid: String) async throws(UsernameServiceError) {
        do {
            let nameDocument = try reference(for: name)
            let userDocument = nameDocument.firestore.collection("users").document(uid)
            _ = try await nameDocument.firestore.runTransaction { @Sendable transaction, errorPointer -> Any? in
                do {
                    let user = try transaction.getDocument(userDocument)
                    transaction.setData(Self.userFields(name: name, isNewDocument: !user.exists),
                                        forDocument: userDocument, merge: true)
                    transaction.setData(Self.claimFields(uid: uid), forDocument: nameDocument)
                } catch {
                    errorPointer?.pointee = error as NSError
                }
                return nil
            }
        } catch {
            throw UsernameServiceError.from(error)
        }
    }

    private func reference(for name: String) throws -> DocumentReference {
        guard let firestore = FirebaseBootstrap.firestore else { throw ProfileSyncServiceError.unavailable }
        guard ProfileUsername.problem(with: name) == nil else { throw UsernameServiceError.failed }
        return firestore.collection("usernames").document(name)
    }

    /// The claim's change to `users/{uid}`. A new document gets the fields every user
    /// document needs, as the profile sync writes them.
    nonisolated static func userFields(name: String, isNewDocument: Bool) -> [String: Any] {
        var fields: [String: Any] = ["username": name, "updatedAt": FieldValue.serverTimestamp()]
        if isNewDocument {
            fields["schemaVersion"] = 1
            fields["createdAt"] = FieldValue.serverTimestamp()
        }
        return fields
    }

    nonisolated static func claimFields(uid: String) -> [String: Any] {
        ["uid": uid, "createdAt": FieldValue.serverTimestamp()]
    }
}
#else
struct FirestoreUsernameService: UsernameServicing {
    func availability(of _: String, for _: String) async throws(UsernameServiceError) -> UsernameAvailability {
        throw .unavailable
    }

    func claim(_: String, for _: String) async throws(UsernameServiceError) {
        throw .unavailable
    }
}
#endif
