import Foundation

extension LibraryStore {
    /// Saves a show, or removes a saved one, and says so. If the change couldn't be saved, the
    /// store's own message says that instead.
    func toggleSaved(_ show: Show, telling notices: AppNotices?) {
        let saved = trackedShow(for: show.id)
        toggleSaved(show)
        guard (trackedShow(for: show.id) != nil) != (saved != nil) else { return }
        let name = saved?.name ?? show.name
        notices?.show(saved == nil ? "Saved \(name) to your library." : "Removed \(name) from your library.")
    }
}
