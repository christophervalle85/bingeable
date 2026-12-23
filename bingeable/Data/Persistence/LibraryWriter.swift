import CoreData
import SQLite3
import SwiftData

/// Saves changes to this device, each one completely or not at all.
///
/// A change that can't be saved is undone at once. Left in the context, it would look saved until
/// the app closes, or be saved later along with something else.
@MainActor
struct LibraryWriter {
    var save: (ModelContext) throws -> Void = { try $0.save() }
    var fetch: (ModelContext, FetchDescriptor<TrackedShowEntity>) throws -> [TrackedShowEntity] = { try $0.fetch($1) }
    var isDeviceFull: () -> Bool = { LibraryFileAccess.hasNoSpace(in: LibraryFileAccess().directory) }

    /// Makes a change and saves it. Returns whether anything changed. The context must have no
    /// other changes waiting: they would be undone too.
    @discardableResult
    func write(to context: ModelContext, _ change: () throws -> Void) throws -> Bool {
        // When a save fails for lack of space, SQLite can lose the file until there is some again.
        // Changing a show in that state stops the app, where reading one only throws.
        var anyShow = FetchDescriptor<TrackedShowEntity>()
        anyShow.fetchLimit = 1
        _ = try fetch(context, anyShow)
        do {
            try change()
            guard context.hasChanges else { return false }
            try save(context)
            return true
        } catch {
            context.rollback()
            throw error
        }
    }

    /// Whether a save probably failed because the device has no space left.
    func isForLackOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        let codes = [
            NSCocoaErrorDomain: CocoaError.fileWriteOutOfSpace.rawValue, NSPOSIXErrorDomain: Int(ENOSPC),
            NSSQLiteErrorDomain: Int(SQLITE_FULL)
        ]
        return codes[error.domain] == error.code
            || error.userInfo[NSSQLiteErrorDomain] as? Int == codes[NSSQLiteErrorDomain]
            || isDeviceFull()
    }

    /// For the log: which error it was, and nothing about shows or where files are.
    static func describe(_ error: Error) -> String {
        let error = error as NSError
        let sqlite = (error.userInfo[NSSQLiteErrorDomain] as? Int).map { ", SQLite \($0)" } ?? ""
        return "\(error.domain) \(error.code)\(sqlite)"
    }
}
