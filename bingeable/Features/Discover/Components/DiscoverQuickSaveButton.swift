import SwiftUI

struct DiscoverQuickSaveButton: View {
    let shelf: LibraryShelf?
    var onMenuPresentationChanged: (Bool) -> Void = { _ in }
    let onSelectShelf: (LibraryShelf?) -> Void
    @State private var isShowingMenu = false

    var body: some View {
        Button {
            if shelf == nil {
                onSelectShelf(.waiting)
            } else {
                isShowingMenu = true
            }
        } label: {
            icon
        }
        .buttonStyle(.plain)
        .accessibilityLabel(shelf == nil ? "Save to library" : "Manage library shelf")
        .accessibilityValue(shelf?.title ?? "")
        .confirmationDialog(
            "Saved in \(shelf?.title ?? "")",
            isPresented: $isShowingMenu,
            titleVisibility: .visible,
            presenting: shelf
        ) { originalShelf in
            ForEach(LibraryShelf.allCases.filter { $0 != originalShelf }) { destination in
                Button("Move to \(destination.title)") {
                    onSelectShelf(destination)
                }
            }
            Button("Remove from Library", role: .destructive) {
                onSelectShelf(nil)
            }
            Button("Cancel", role: .cancel) { }
        }
        .onChange(of: isShowingMenu) { _, isShowing in
            onMenuPresentationChanged(isShowing)
        }
        .onDisappear {
            if isShowingMenu { onMenuPresentationChanged(false) }
        }
    }

    private var icon: some View {
        HStack(spacing: 4) {
            Image(systemName: shelf == nil ? "bookmark" : "bookmark.fill")
                .font(.system(size: 14, weight: .semibold))

            if let shelf {
                Text(shelf.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .foregroundStyle(WatchGuide.paper)
        .padding(.horizontal, shelf == nil ? 0 : 10)
        .frame(minWidth: 36, minHeight: 36)
        .background(.black.opacity(0.83), in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.38))
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}
