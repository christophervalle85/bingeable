import SwiftUI
import UIKit

/// The app icon's stamp, drawn as a shape so it stays sharp at any size. The border line and
/// the star are cut out, so whatever is behind the mark shows through them, in light and dark.
struct StampMark: View {
    var body: some View {
        StampShape()
            .fill(Self.color, style: FillStyle(eoFill: true))
            // Tilted 7°, a square needs cos 7° + sin 7° ≈ 1.12 of its side; shrink it to fit the frame.
            .scaleEffect(0.89)
            .rotationEffect(.degrees(-7))
    }

    /// The icon's rust, a little lighter in dark appearance so it holds up on a dark bar.
    static let color = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.84, green: 0.40, blue: 0.25, alpha: 1)
            : UIColor(red: 0.68, green: 0.26, blue: 0.13, alpha: 1)
    })
}

/// Perforated stamp, its inner border line and the sparkle, as one even-odd path:
/// the stamp is filled, the band inside the border line is a hole, the panel is filled again,
/// and the star is a hole.
struct StampShape: Shape {
    var perforationsPerSide = 6

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let stamp = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        var path = Path()
        path.addPath(perforatedOutline(stamp))

        let lineOuter = stamp.insetBy(dx: side * 0.105, dy: side * 0.105)
        let lineInner = lineOuter.insetBy(dx: side * 0.032, dy: side * 0.032)
        path.addRect(lineOuter)
        path.addRect(lineInner)

        let star = lineInner.insetBy(dx: lineInner.width * 0.11, dy: lineInner.height * 0.11)
        path.addPath(sparkle(in: star))
        return path
    }

    /// A square whose edges have evenly spaced semicircular bites, like a postage stamp.
    private func perforatedOutline(_ r: CGRect) -> Path {
        let n = perforationsPerSide
        let step = r.width / CGFloat(n)
        let radius = step * 0.28
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        // Each edge runs corner to corner, biting inward at the middle of each step.
        let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                       CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        for edge in 0..<4 {
            let start = corners[edge], end = corners[(edge + 1) % 4]
            let dx = (end.x - start.x) / r.width, dy = (end.y - start.y) / r.height
            let startAngle = Angle.radians(atan2(dy, dx) + .pi)
            for i in 0..<n {
                let centre = CGPoint(x: start.x + dx * step * (CGFloat(i) + 0.5),
                                     y: start.y + dy * step * (CGFloat(i) + 0.5))
                p.addLine(to: CGPoint(x: centre.x - dx * radius, y: centre.y - dy * radius))
                // Clockwise outline, so the bite curves inward (counter-clockwise half circle).
                p.addArc(center: centre, radius: radius, startAngle: startAngle,
                         endAngle: startAngle + .radians(.pi), clockwise: true)
            }
            p.addLine(to: end)
        }
        p.closeSubpath()
        return p
    }

    /// Four-point sparkle with deeply concave sides, as in the icon.
    private func sparkle(in r: CGRect) -> Path {
        let c = CGPoint(x: r.midX, y: r.midY)
        let tips = [CGPoint(x: c.x, y: r.minY), CGPoint(x: r.maxX, y: c.y),
                    CGPoint(x: c.x, y: r.maxY), CGPoint(x: r.minX, y: c.y)]
        let pull: CGFloat = 0.06
        var p = Path()
        p.move(to: tips[0])
        for i in 0..<4 {
            let a = tips[i], b = tips[(i + 1) % 4]
            let control = CGPoint(x: c.x + (a.x - c.x + b.x - c.x) * pull,
                                  y: c.y + (a.y - c.y + b.y - c.y) * pull)
            p.addQuadCurve(to: b, control: control)
        }
        p.closeSubpath()
        return p
    }
}

#Preview("Header, light and dark") {
    VStack(spacing: 0) {
        ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
            HStack(spacing: 8) {
                StampMark().frame(width: 32, height: 32)
                Text("Bingeable").font(.title2.bold()).tracking(-1)
                Spacer()
            }
            .padding()
            .background(scheme == .light ? WatchGuide.paper : Color(white: 0.1))
            .environment(\.colorScheme, scheme)
        }
    }
}
