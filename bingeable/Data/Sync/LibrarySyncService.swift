import Foundation

// A missing cloud document means an explicit new save may create it, but an
// edit to a previously synced show must respect a deletion by another device.
enum LibraryMutation: Sendable {
    case save(TrackedShow, createIfMissing: Bool)
    /// Saves a show only if the account doesn't have it, whichever copy is newer. One with the same
    /// save time is this very show, from a send whose answer never came, and then the newer counts.
    case add(TrackedShow)
    case remove(id: Int, date: Date)

    nonisolated var showID: Int {
        switch self {
        case let .save(show, _), let .add(show): show.id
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
        case let .add(show):
            guard let remote else { return show }
            guard remote.addedAt.preservingPrecision(of: show.addedAt) == show.addedAt,
                  show.updatedAt > remote.updatedAt.preservingPrecision(of: show.updatedAt) else { return remote }
            return show
        case let .remove(_, date):
            guard let remote, remote.updatedAt > date else { return nil }
            return remote
        }
    }
}

struct LibrarySnapshot: Sendable {
    let shows: [TrackedShow]
    let isFromCache: Bool
    let hasPendingWrites: Bool

    var isServerConfirmed: Bool { !isFromCache && !hasPendingWrites }
}

@MainActor
final class LibraryObservation {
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

protocol LibrarySyncServicing {
    func fetchLibrary(for userID: String) async throws -> [TrackedShow]
    func observeLibrary(
        for userID: String, onChange: @escaping @MainActor (Result<LibrarySnapshot, Error>) -> Void
    ) throws -> LibraryObservation
    func apply(_ mutation: LibraryMutation, for userID: String) async throws -> TrackedShow?
}

extension LibrarySyncServicing {
    func observeLibrary(
        for _: String, onChange _: @escaping @MainActor (Result<LibrarySnapshot, Error>) -> Void
    ) throws -> LibraryObservation {
        throw LibrarySyncServiceError.unavailable
    }
}

final class NoopLibrarySyncService: LibrarySyncServicing {
    func fetchLibrary(for _: String) async throws -> [TrackedShow] { throw LibrarySyncServiceError.unavailable }
    func apply(_: LibraryMutation, for _: String) async throws -> TrackedShow? { throw LibrarySyncServiceError.unavailable }
}

enum LibrarySyncServiceError: LocalizedError {
    case unavailable
    case invalidUserID
    case incompleteSnapshot

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Cloud sync is unavailable. Add FirebaseFirestore via Swift Package Manager."
        case .invalidUserID:
            return "Invalid user identifier for cloud sync."
        case .incompleteSnapshot:
            return "The cloud library snapshot is incomplete."
        }
    }
}

#if canImport(FirebaseFirestore)
import FirebaseFirestore

final class FirestoreLibrarySyncService: LibrarySyncServicing {
    private let firestore = FirebaseBootstrap.firestore

    func fetchLibrary(for userID: String) async throws -> [TrackedShow] {
        let snapshot = try await libraryCollection(for: userID).getDocuments(source: .server)
        let library = try Self.decode(snapshot)
        guard library.isServerConfirmed else { throw LibrarySyncServiceError.incompleteSnapshot }
        return library.shows.sorted { $0.updatedAt > $1.updatedAt }
    }

    func observeLibrary(
        for userID: String, onChange: @escaping @MainActor (Result<LibrarySnapshot, Error>) -> Void
    ) throws -> LibraryObservation {
        let collection = try libraryCollection(for: userID)
        let registration = collection.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
            // Firestore uses its default main callback queue in this app.
            // Deliver inline to preserve the SDK's ordering with transaction acknowledgments.
            MainActor.assumeIsolated {
                onChange(Result {
                    if let error { throw error }
                    guard let snapshot else { throw LibrarySyncServiceError.incompleteSnapshot }
                    return try Self.decode(snapshot)
                })
            }
        }
        return LibraryObservation { registration.remove() }
    }

    private static func decode(_ snapshot: QuerySnapshot) throws -> LibrarySnapshot {
        let shows = try snapshot.documents.map { document in
            guard let show = Self.mapTrackedShow(id: document.documentID, data: document.data()),
                  String(show.id) == document.documentID else {
                throw LibrarySyncServiceError.incompleteSnapshot
            }
            return show
        }
        return LibrarySnapshot(shows: shows, isFromCache: snapshot.metadata.isFromCache,
                               hasPendingWrites: snapshot.metadata.hasPendingWrites)
    }

    func apply(_ mutation: LibraryMutation, for userID: String) async throws -> TrackedShow? {
        let doc = try libraryCollection(for: userID).document(String(mutation.showID))
        let result = try await doc.firestore.runTransaction { @Sendable transaction, errorPointer -> Any? in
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

    private func libraryCollection(for userID: String) throws -> CollectionReference {
        guard let firestore else { throw LibrarySyncServiceError.unavailable }
        let normalized = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !normalized.contains("/") else {
            throw LibrarySyncServiceError.invalidUserID
        }
        return firestore
            .collection("users")
            .document(normalized)
            .collection("library")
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
