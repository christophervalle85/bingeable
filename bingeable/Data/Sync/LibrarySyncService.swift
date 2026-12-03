import Foundation

// A missing cloud document means an explicit new save may create it, but an
// edit to a previously synced show must respect a deletion by another device.
enum LibraryMutation: Sendable {
    case save(TrackedShow, createIfMissing: Bool)
    case remove(id: Int, date: Date)

    nonisolated var showID: Int {
        switch self {
        case let .save(show, _): show.id
        case let .remove(id, _): id
        }
    }

    nonisolated func result(against remote: TrackedShow?) -> TrackedShow? {
        switch self {
        case let .save(show, createIfMissing):
            guard let remote else { return createIfMissing ? show : nil }
            guard show.updatedAt > remote.updatedAt else { return remote }
            var updated = show
            updated.addedAt = remote.addedAt
            return updated
        case let .remove(_, date):
            guard let remote, remote.updatedAt > date else { return nil }
            return remote
        }
    }
}

protocol LibrarySyncServicing {
    func fetchLibrary(for userID: String) async throws -> [TrackedShow]
    func apply(_ mutation: LibraryMutation, for userID: String) async throws -> TrackedShow?
}

final class NoopLibrarySyncService: LibrarySyncServicing {
    func fetchLibrary(for _: String) async throws -> [TrackedShow] { throw LibrarySyncServiceError.unavailable }
    func apply(_: LibraryMutation, for _: String) async throws -> TrackedShow? { throw LibrarySyncServiceError.unavailable }
}

enum LibrarySyncServiceError: LocalizedError {
    case unavailable
    case invalidUserID

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Cloud sync is unavailable. Add FirebaseFirestore via Swift Package Manager."
        case .invalidUserID:
            return "Invalid user identifier for cloud sync."
        }
    }
}

#if canImport(FirebaseFirestore)
import FirebaseFirestore

final class FirestoreLibrarySyncService: LibrarySyncServicing {
    private let firestore: Firestore?

    init() {
        guard FirebaseBootstrap.isConfigured else {
            self.firestore = nil
            return
        }
        let firestore = Firestore.firestore()
        self.firestore = firestore

#if DEBUG
        if AppConfiguration.firestoreUseEmulator {
            let settings = firestore.settings
            settings.host = "\(AppConfiguration.firestoreEmulatorHost):\(AppConfiguration.firestoreEmulatorPort)"
            settings.isSSLEnabled = false
            firestore.settings = settings
        }
#endif
    }

    func fetchLibrary(for userID: String) async throws -> [TrackedShow] {
        let normalizedUserID = try normalizedUserID(userID)
        _ = try resolvedFirestore()
        let snapshot = try await libraryCollection(for: normalizedUserID).getDocuments(source: .server)

        return snapshot.documents
            .compactMap { Self.mapTrackedShow(id: $0.documentID, data: $0.data()) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func apply(_ mutation: LibraryMutation, for userID: String) async throws -> TrackedShow? {
        let normalizedUserID = try normalizedUserID(userID)
        let firestore = try resolvedFirestore()
        let doc = libraryCollection(for: normalizedUserID).document(String(mutation.showID))
        let result = try await firestore.runTransaction { @Sendable transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(doc)
                let remote = snapshot.data().flatMap { Self.mapTrackedShow(id: snapshot.documentID, data: $0) }
                let updated = mutation.result(against: remote)
                if updated != remote {
                    if let updated {
                        let fields = Self.payload(from: updated, isNewDocument: !snapshot.exists)
                        transaction.setData(fields, forDocument: doc, merge: true)
                    } else {
                        transaction.deleteDocument(doc)
                    }
                }
                return updated
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        return result as? TrackedShow
    }

    private func normalizedUserID(_ userID: String) throws -> String {
        let normalized = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw LibrarySyncServiceError.invalidUserID
        }
        return normalized
    }

    private func libraryCollection(for userID: String) -> CollectionReference {
        let firestore = self.firestore ?? Firestore.firestore()
        return firestore
            .collection("users")
            .document(userID)
            .collection("library")
    }

    private func resolvedFirestore() throws -> Firestore {
        guard let firestore else {
            throw LibrarySyncServiceError.unavailable
        }

        return firestore
    }

    nonisolated static func payload(from trackedShow: TrackedShow, isNewDocument: Bool) -> [String: Any] {
        var fields: [String: Any] = [
            "schemaVersion": 1,
            "showID": trackedShow.id,
            "shelf": trackedShow.shelf.rawValue,
            "updatedAt": trackedShow.updatedAt,
            "name": trackedShow.name,
            "posterPath": trackedShow.posterPath ?? NSNull(),
            "overview": trackedShow.overview
        ]
        // On merge, keep the exact timestamp stored by the first successful save.
        if isNewDocument { fields["addedAt"] = trackedShow.addedAt }
        return fields
    }

    private nonisolated static func mapTrackedShow(id: String, data: [String: Any]) -> TrackedShow? {

        let showID: Int
        if let rawShowID = data["showID"] as? Int {
            showID = rawShowID
        } else if let parsedShowID = Int(id) {
            showID = parsedShowID
        } else {
            return nil
        }

        let shelfRaw = data["shelf"] as? String ?? LibraryShelf.waiting.rawValue
        let shelf = LibraryShelf(rawValue: shelfRaw) ?? .waiting

        let addedAt = dateValue(from: data["addedAt"]) ?? .now
        let updatedAt = dateValue(from: data["updatedAt"]) ?? addedAt

        let name = data["name"] as? String ?? "Unknown"
        let posterPath = data["posterPath"] as? String
        let overview = data["overview"] as? String ?? ""

        return TrackedShow(
            id: showID,
            shelf: shelf,
            addedAt: addedAt,
            updatedAt: updatedAt,
            name: name,
            posterPath: posterPath,
            overview: overview
        )
    }

    private nonisolated static func dateValue(from rawValue: Any?) -> Date? {
        if let timestamp = rawValue as? Timestamp {
            return timestamp.dateValue()
        }

        if let date = rawValue as? Date {
            return date
        }

        return nil
    }
}
#else
final class FirestoreLibrarySyncService: LibrarySyncServicing {
    func fetchLibrary(for _: String) async throws -> [TrackedShow] {
        throw LibrarySyncServiceError.unavailable
    }

    func apply(_: LibraryMutation, for _: String) async throws -> TrackedShow? {
        throw LibrarySyncServiceError.unavailable
    }
}
#endif
