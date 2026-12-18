import ImageIO
import SwiftUI
import UIKit

/// The round profile picture: a photo, or the default silhouette. Drawn with a paper gap and a
/// thin rust ring so it reads as the app's stamp colour without competing with the name.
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
        .padding(3)
        .overlay { Circle().strokeBorder(StampMark.color.opacity(0.55), lineWidth: 1) }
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

/// The small "+" disc on the avatar's corner.
struct ProfileAddBadge: View {
    var body: some View {
        Image(systemName: "plus")
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(WatchGuide.paper)
            .frame(width: 30, height: 30)
            .background(WatchGuide.ink, in: Circle())
            .padding(3)
            .background(WatchGuide.paper, in: Circle())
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
