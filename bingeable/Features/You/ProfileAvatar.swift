import ImageIO
import SwiftUI
import UIKit

/// The round profile picture: a photo, or the default silhouette, with a hairline edge so a
/// pale photo still reads as a circle on paper.
struct ProfileAvatar: View {
    nonisolated enum Source: Equatable, Sendable {
        case none
        /// A saved photo on disk.
        case file(URL)
        /// Photo library data not saved yet; previewed from a small thumbnail.
        case pending(Data)
    }

    let source: Source
    var size: CGFloat = 92

    @State private var image: UIImage?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ProfileSilhouette()
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(WatchGuide.ink.opacity(0.14), lineWidth: 1 / displayScale) }
        .task(id: source) {
            image = await Self.loadImage(source, pixelSide: Int(size * 3))
        }
        .accessibilityHidden(true)
    }

    /// Decodes off the main actor. Pending data can be a full-size library photo, so it is read
    /// through an ImageIO thumbnail rather than decoded whole.
    @concurrent
    private static func loadImage(_ source: Source, pixelSide: Int) async -> UIImage? {
        switch source {
        case .none:
            return nil
        case let .file(url):
            return UIImage(contentsOfFile: url.path)?.preparingForDisplay()
        case let .pending(data):
            guard let thumbnail = try? ProfilePhotoCodec.squareJPEG(
                from: data,
                side: pixelSide,
                maxPixelSide: ProfilePhotoCodec.maxPickedPixelSide
            ) else { return nil }
            return UIImage(data: thumbnail)?.preparingForDisplay()
        }
    }
}

/// Head and shoulders on a warm paper tone, used whenever there is no photo.
struct ProfileSilhouette: View {
    static let ground = Color(red: 0.886, green: 0.847, blue: 0.769)
    static let figure = Color(red: 0.725, green: 0.678, blue: 0.584)

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Self.ground
                Circle()
                    .fill(Self.figure)
                    .frame(width: side * 0.33, height: side * 0.33)
                    .position(x: side / 2, y: side * 0.40)
                Ellipse()
                    .fill(Self.figure)
                    .frame(width: side * 0.66, height: side * 0.56)
                    .position(x: side / 2, y: side * 0.93)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The small pencil disc on the avatar's corner. It marks the picture as editable; the
/// button around the avatar carries the action and the label.
struct ProfileEditBadge: View {
    var body: some View {
        Image(systemName: "pencil")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(WatchGuide.paper)
            // The pencil's tip sits low-left; nudge it to the disc's optical centre.
            .offset(x: 0.5, y: -0.5)
            .frame(width: 23, height: 23)
            .background(WatchGuide.ink, in: Circle())
            // A paper ring keeps the disc separate from any photo behind it.
            .padding(2.5)
            .background(WatchGuide.paper, in: Circle())
            .shadow(color: .black.opacity(0.12), radius: 2, x: 0, y: 1)
            .accessibilityHidden(true)
    }
}

nonisolated enum RegionFlag {
    /// The flag emoji for an alpha-2 region code, or nil for anything else.
    static func emoji(for code: String) -> String? {
        guard let region = ShowDetailRefusal.validRegion(code) else { return nil }
        let scalars = region.unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }
        return String(String.UnicodeScalarView(scalars))
    }
}
