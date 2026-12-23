import SwiftUI

/// The welcome screen's picture: a night in, as three postage stamps and a postmark. Drawn in
/// code like `StampMark`, so it stays sharp at any size.
struct WelcomeArtwork: View {
    let width: CGFloat

    /// Everything is placed on this board, then scaled to fit. The tilted corners and the shadows
    /// use the 24 pt on each side, which are the screen's own margins.
    static let board = CGSize(width: 440, height: 338)
    static let margin: CGFloat = 24

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / Self.board.width, size.height / Self.board.height)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -Self.board.width / 2, y: -Self.board.height / 2)
            for stamp in Stamp.backToFront { stamp.draw(in: context) }
            Postmark.draw(in: context)
        }
        .frame(width: width + Self.margin * 2, height: min(width * 0.72, 315) + 56)
        .padding(.horizontal, -Self.margin)
        .accessibilityHidden(true)
    }
}

// MARK: - Stamps

extension WelcomeArtwork {
    struct Stamp {
        let size: CGSize
        /// Where the middle of the stamp sits on the board.
        let center: CGPoint
        let angle: Angle
        let picture: (GraphicsContext) -> Void

        static let scale: CGFloat = 0.86

        // The outer two sit far enough apart that the living room hides neither the moon nor
        // the TV's antenna.
        static let window = Stamp(
            size: CGSize(width: 180, height: 240), center: CGPoint(x: 114, y: 196),
            angle: .degrees(-9), picture: drawWindow
        )
        static let television = Stamp(
            size: CGSize(width: 180, height: 240), center: CGPoint(x: 327.5, y: 201),
            angle: .degrees(8), picture: drawTelevision
        )
        static let livingRoom = Stamp(
            size: CGSize(width: 188, height: 252), center: CGPoint(x: 227, y: 184),
            angle: .degrees(-1), picture: drawLivingRoom
        )
        static let backToFront = [window, television, livingRoom]

        /// From the stamp's own coordinates, with its top left corner at zero, to the board's.
        var transform: CGAffineTransform {
            CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: angle.radians)
                .scaledBy(x: Self.scale, y: Self.scale)
                .translatedBy(x: -size.width / 2, y: -size.height / 2)
        }

        func draw(in context: GraphicsContext) {
            var context = context
            context.concatenate(transform)
            let sheet = CGRect(origin: .zero, size: size)

            var paper = context
            paper.addFilter(.shadow(color: WatchGuide.ink.opacity(0.24), radius: 7, y: 8))
            paper.fill(.perforated(sheet, spacing: 15), with: .color(Palette.stampPaper))

            context.clip(to: Path(sheet.insetBy(dx: 13, dy: 13)))
            picture(context)
        }
    }
}

private enum Palette {
    static let stampPaper = Color(red: 0.984, green: 0.969, blue: 0.918)
    static let cream = Color(red: 0.965, green: 0.937, blue: 0.863)
    static let ink = WatchGuide.ink
    static let green = WatchGuide.green
    static let deepGreen = Color(red: 0.114, green: 0.216, blue: 0.176)
    static let sage = Color(red: 0.498, green: 0.608, blue: 0.514)
    static let rust = StampMark.color
    static let darkRust = Color(red: 0.525, green: 0.188, blue: 0.102)
    static let ochre = Color(red: 0.867, green: 0.635, blue: 0.239)
    static let sand = Color(red: 0.925, green: 0.816, blue: 0.627)
}

// MARK: - Pictures

/// A window at night: curtains, a crescent moon over a hill, and a plant on the sill.
private func drawWindow(in context: GraphicsContext) {
    context.fill(.box(0, 0, 180, 240), with: .color(Palette.green))
    context.fill(.box(34, 34, 112, 140), with: .color(Palette.deepGreen))

    context.fill(.dot(104, 82, radius: 25), with: .color(Palette.sand))
    context.fill(.dot(93, 75, radius: 22), with: .color(Palette.deepGreen))
    let stars: [(x: CGFloat, y: CGFloat, radius: CGFloat)] = [
        (54, 58, 1.6), (66, 112, 1.3), (128, 126, 1.6), (52, 146, 1.2), (124, 54, 1.2)
    ]
    for star in stars {
        context.fill(.dot(star.x, star.y, radius: star.radius), with: .color(Palette.cream))
    }
    let hill = Path { path in
        path.move(to: CGPoint(x: 34, y: 152))
        path.addQuadCurve(to: CGPoint(x: 90, y: 146), control: CGPoint(x: 64, y: 132))
        path.addQuadCurve(to: CGPoint(x: 146, y: 138), control: CGPoint(x: 116, y: 160))
        path.addLine(to: CGPoint(x: 146, y: 174))
        path.addLine(to: CGPoint(x: 34, y: 174))
    }
    context.fill(hill, with: .color(Palette.ink))

    // Frame, bars and sill
    context.stroke(.box(34, 34, 112, 140), with: .color(Palette.cream), lineWidth: 6)
    context.stroke(.line((90, 34), (90, 174)), with: .color(Palette.cream), lineWidth: 6)
    context.stroke(.line((34, 104), (146, 104)), with: .color(Palette.cream), lineWidth: 6)
    context.fill(.box(24, 174, 132, 9), with: .color(Palette.cream))

    let curtains = Path { path in
        path.move(to: CGPoint(x: 13, y: 13))
        path.addLine(to: CGPoint(x: 45, y: 13))
        path.addQuadCurve(to: CGPoint(x: 23, y: 171), control: CGPoint(x: 47, y: 103))
        path.addLine(to: CGPoint(x: 13, y: 171))
        path.closeSubpath()
        path.move(to: CGPoint(x: 167, y: 13))
        path.addLine(to: CGPoint(x: 135, y: 13))
        path.addQuadCurve(to: CGPoint(x: 157, y: 171), control: CGPoint(x: 133, y: 103))
        path.addLine(to: CGPoint(x: 167, y: 171))
        path.closeSubpath()
    }
    context.fill(curtains, with: .color(Palette.rust))

    let leaves = Path { path in
        path.move(to: CGPoint(x: 115, y: 160))
        path.addQuadCurve(to: CGPoint(x: 103, y: 136), control: CGPoint(x: 99, y: 152))
        path.addQuadCurve(to: CGPoint(x: 115, y: 160), control: CGPoint(x: 115, y: 142))
        path.addQuadCurve(to: CGPoint(x: 129, y: 134), control: CGPoint(x: 117, y: 138))
        path.addQuadCurve(to: CGPoint(x: 115, y: 160), control: CGPoint(x: 133, y: 152))
    }
    context.fill(.box(104, 159, 22, 15), with: .color(Palette.ochre))
    context.fill(leaves, with: .color(Palette.sage))
}

/// An old television with its antenna up, showing a sunset.
private func drawTelevision(in context: GraphicsContext) {
    context.fill(.box(0, 0, 180, 240), with: .color(Palette.ochre))
    context.fill(.box(0, 178, 180, 62), with: .color(Palette.darkRust))

    let antennaTips: [(CGFloat, CGFloat)] = [(66, 50), (118, 48)]
    for tip in antennaTips {
        context.stroke(.line((90, 82), tip), with: .color(Palette.ink), lineWidth: 3.5)
        context.fill(.dot(tip.0, tip.1, radius: 4), with: .color(Palette.ink))
    }
    context.stroke(.line((52, 164), (44, 198)), with: .color(Palette.ink), lineWidth: 6)
    context.stroke(.line((128, 164), (136, 198)), with: .color(Palette.ink), lineWidth: 6)
    context.fill(.box(28, 80, 124, 90, radius: 12), with: .color(Palette.ink))

    var screen = context
    screen.clip(to: .box(38, 90, 82, 70, radius: 9))
    screen.fill(.box(38, 90, 82, 70), with: .color(Palette.sand))
    screen.fill(.dot(92, 118, radius: 15), with: .color(Palette.rust))
    let farHill = Path { path in
        path.move(to: CGPoint(x: 38, y: 136))
        path.addQuadCurve(to: CGPoint(x: 84, y: 132), control: CGPoint(x: 62, y: 120))
        path.addQuadCurve(to: CGPoint(x: 124, y: 128), control: CGPoint(x: 106, y: 144))
        path.addLine(to: CGPoint(x: 124, y: 168))
        path.addLine(to: CGPoint(x: 38, y: 168))
    }
    let nearHill = Path { path in
        path.move(to: CGPoint(x: 38, y: 150))
        path.addQuadCurve(to: CGPoint(x: 128, y: 150), control: CGPoint(x: 68, y: 140))
        path.addLine(to: CGPoint(x: 128, y: 170))
        path.addLine(to: CGPoint(x: 38, y: 170))
    }
    screen.fill(farHill, with: .color(Palette.green))
    screen.fill(nearHill, with: .color(Palette.deepGreen))

    context.fill(.dot(136, 104, radius: 6), with: .color(Palette.cream))
    context.fill(.dot(136, 124, radius: 6), with: .color(Palette.cream))
    context.stroke(.line((130, 142), (142, 142)), with: .color(Palette.sage), lineWidth: 2.5)
    context.stroke(.line((130, 149), (142, 149)), with: .color(Palette.sage), lineWidth: 2.5)
}

/// A sofa with a blanket and a cat on it, under a lamp.
private func drawLivingRoom(in context: GraphicsContext) {
    let round = StrokeStyle(lineWidth: 6, lineCap: .round)
    context.fill(.box(0, 0, 188, 252), with: .color(Palette.rust))
    context.fill(.box(0, 188, 188, 64), with: .color(Palette.darkRust))

    // Lamp and its light
    context.fill(.polygon((150, 74), (96, 190), (206, 190)), with: .color(Palette.ochre.opacity(0.38)))
    context.stroke(.line((150, 72), (150, 194)), with: .color(Palette.ink), lineWidth: 4)
    context.stroke(.line((134, 194), (166, 194)), with: .color(Palette.ink), style: round)
    context.fill(.polygon((134, 46), (166, 46), (178, 78), (122, 78)), with: .color(Palette.sand))

    // Sofa
    context.fill(.box(28, 116, 104, 66, radius: 18), with: .color(Palette.green))
    context.stroke(.line((80, 118), (80, 160)), with: .color(Palette.deepGreen), lineWidth: 2.5)
    context.fill(.box(34, 154, 92, 28, radius: 8), with: .color(Palette.sage))
    context.stroke(.line((80, 155), (80, 182)), with: .color(Palette.green), lineWidth: 2.5)
    context.fill(.box(18, 138, 24, 52, radius: 12), with: .color(Palette.green))
    context.fill(.box(118, 138, 24, 52, radius: 12), with: .color(Palette.green))
    context.stroke(.line((30, 190), (30, 200)), with: .color(Palette.ink), lineWidth: 5)
    context.stroke(.line((130, 190), (130, 200)), with: .color(Palette.ink), lineWidth: 5)

    let blanket = Path { path in
        path.move(to: CGPoint(x: 46, y: 154))
        path.addQuadCurve(to: CGPoint(x: 80, y: 153), control: CGPoint(x: 64, y: 159))
        path.addLine(to: CGPoint(x: 85, y: 187))
        path.addQuadCurve(to: CGPoint(x: 43, y: 189), control: CGPoint(x: 65, y: 194))
    }
    let stripes = Path { path in
        path.move(to: CGPoint(x: 46, y: 163))
        path.addQuadCurve(to: CGPoint(x: 81, y: 162), control: CGPoint(x: 64, y: 168))
        path.move(to: CGPoint(x: 45, y: 172))
        path.addQuadCurve(to: CGPoint(x: 83, y: 171), control: CGPoint(x: 64, y: 177))
    }
    context.fill(blanket, with: .color(Palette.cream))
    context.stroke(stripes, with: .color(Palette.rust), lineWidth: 2.5)

    let cat = Path { path in
        path.move(to: CGPoint(x: 94, y: 154))
        path.addQuadCurve(to: CGPoint(x: 102, y: 136), control: CGPoint(x: 91, y: 139))
        path.addLine(to: CGPoint(x: 103, y: 128))
        path.addLine(to: CGPoint(x: 109, y: 133))
        path.addLine(to: CGPoint(x: 115, y: 133))
        path.addLine(to: CGPoint(x: 121, y: 128))
        path.addLine(to: CGPoint(x: 122, y: 137))
        path.addQuadCurve(to: CGPoint(x: 119, y: 149), control: CGPoint(x: 125, y: 145))
        path.addLine(to: CGPoint(x: 117, y: 155))
    }
    let tail = Path { path in
        path.move(to: CGPoint(x: 95, y: 152))
        path.addQuadCurve(to: CGPoint(x: 92, y: 166), control: CGPoint(x: 86, y: 157))
    }
    context.fill(cat, with: .color(Palette.ink))
    context.stroke(tail, with: .color(Palette.ink), style: StrokeStyle(lineWidth: 4, lineCap: .round))

    // Picture on the wall
    context.fill(.box(34, 44, 62, 46), with: .color(Palette.cream))
    context.fill(.box(39, 49, 52, 36), with: .color(Palette.sand))
    let hills = Path { path in
        path.move(to: CGPoint(x: 39, y: 76))
        path.addQuadCurve(to: CGPoint(x: 65, y: 73), control: CGPoint(x: 53, y: 64))
        path.addQuadCurve(to: CGPoint(x: 91, y: 68), control: CGPoint(x: 77, y: 82))
        path.addLine(to: CGPoint(x: 91, y: 85))
        path.addLine(to: CGPoint(x: 39, y: 85))
    }
    context.fill(hills, with: .color(Palette.green))
    context.fill(.dot(77, 60, radius: 6), with: .color(Palette.rust))
}

// MARK: - Postmark

/// "READY TO BINGE" around a star, with the wavy lines of a cancelled stamp.
private enum Postmark {
    static func draw(in context: GraphicsContext) {
        var context = context
        context.translateBy(x: 321, y: 79)
        context.scaleBy(x: WelcomeArtwork.Stamp.scale, y: WelcomeArtwork.Stamp.scale)
        context.rotate(by: .degrees(-12))
        context.opacity = 0.82

        let ink = GraphicsContext.Shading.color(Palette.ink)
        context.stroke(.dot(0, 0, radius: 42), with: ink, lineWidth: 2.2)
        context.stroke(.dot(0, 0, radius: 28), with: ink, lineWidth: 2.2)
        context.stroke(waves, with: ink, lineWidth: 2.2)
        context.fill(star, with: ink)
        write("READY TO", radius: 31.5, alongTop: true, in: context)
        write("BINGE", radius: 38.5, alongTop: false, in: context)
    }

    private static let waves = Path { path in
        for (x, y) in [(46.0, -16.0), (48, -5), (48, 6), (46, 17)] {
            path.move(to: CGPoint(x: x, y: y))
            for (step, bend) in [(0.0, -7.0), (1, 7), (2, -7)] {
                path.addQuadCurve(to: CGPoint(x: x + (step + 1) * 18, y: y),
                                  control: CGPoint(x: x + step * 18 + 9, y: y + bend))
            }
        }
    }

    private static let star = Path { path in
        path.move(to: CGPoint(x: 0, y: -19))
        path.addQuadCurve(to: CGPoint(x: 19, y: 0), control: CGPoint(x: 1, y: -1))
        path.addQuadCurve(to: CGPoint(x: 0, y: 19), control: CGPoint(x: 1, y: 1))
        path.addQuadCurve(to: CGPoint(x: -19, y: 0), control: CGPoint(x: -1, y: 1))
        path.addQuadCurve(to: CGPoint(x: 0, y: -19), control: CGPoint(x: -1, y: -1))
    }

    /// Letters one by one around a circle, centred at its top or its bottom, reading left to right.
    /// `radius` is where they stand. A fixed size, since the words are part of the picture.
    private static func write(_ words: String, radius: CGFloat, alongTop: Bool, in context: GraphicsContext) {
        let tracking: CGFloat = 1.2
        let letters = words.map { letter in
            context.resolve(Text(verbatim: String(letter))
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(Palette.ink))
        }
        let sizes = letters.map { $0.measure(in: CGSize(width: 100, height: 100)) }
        let length = sizes.reduce(0) { $0 + $1.width } + tracking * CGFloat(letters.count - 1)
        var position = -length / 2
        for (letter, size) in zip(letters, sizes) {
            let turn = (position + size.width / 2) / radius
            var context = context
            context.rotate(by: .radians(alongTop ? turn : -turn))
            let baseline = letter.firstBaseline(in: size)
            context.draw(letter, in: CGRect(origin: CGPoint(x: -size.width / 2, y: (alongTop ? -radius : radius) - baseline),
                                            size: size))
            position += size.width + tracking
        }
    }
}

// MARK: - Shapes

private extension Path {
    static func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat = 0) -> Path {
        Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius, style: .circular)
    }

    static func dot(_ x: CGFloat, _ y: CGFloat, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
    }

    static func line(_ start: (CGFloat, CGFloat), _ end: (CGFloat, CGFloat)) -> Path {
        polygon(start, end)
    }

    static func polygon(_ points: (CGFloat, CGFloat)...) -> Path {
        Path { path in path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) }) }
    }

    /// A sheet with evenly spaced half-round bites along its edges, about `spacing` apart. Like
    /// the edge of `StampShape`, which is always square.
    static func perforated(_ sheet: CGRect, spacing: CGFloat) -> Path {
        let corners = [CGPoint(x: sheet.minX, y: sheet.minY), CGPoint(x: sheet.maxX, y: sheet.minY),
                       CGPoint(x: sheet.maxX, y: sheet.maxY), CGPoint(x: sheet.minX, y: sheet.maxY)]
        return Path { path in
            path.move(to: corners[0])
            for edge in 0..<4 {
                let start = corners[edge], end = corners[(edge + 1) % 4]
                let length = edge.isMultiple(of: 2) ? sheet.width : sheet.height
                let direction = CGVector(dx: (end.x - start.x) / length, dy: (end.y - start.y) / length)
                let count = (length / spacing).rounded()
                let step = length / count
                let back = Angle.radians(atan2(direction.dy, direction.dx) + .pi)
                for bite in 0..<Int(count) {
                    let along = step * (CGFloat(bite) + 0.5)
                    let center = CGPoint(x: start.x + direction.dx * along, y: start.y + direction.dy * along)
                    // Adds the straight piece up to the bite, then the half circle into the sheet.
                    path.addArc(center: center, radius: step * 0.28, startAngle: back,
                                endAngle: back + .radians(.pi), clockwise: true)
                }
                path.addLine(to: end)
            }
            path.closeSubpath()
        }
    }
}

#Preview("Small and large iPhone") {
    VStack {
        WelcomeArtwork(width: 327)
        WelcomeArtwork(width: 392)
    }
    .frame(maxWidth: .infinity)
    .background(WatchGuide.paper)
}
