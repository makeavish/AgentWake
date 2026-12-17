import SwiftUI

/// Fixed stars and seven layers of cubic contours. The drawing uses the full
/// window width, including the area behind the transparent title bar.
struct NightSky: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let sky = dark ? [0xe8f6ff, 0x648198, 0x152534, 0x0a1017] : [0xfffefb, 0xe4eaf0, 0xbccbda, 0xa6b9cc]
        let hills = dark ? [0x657f94, 0x526a7d, 0x3b5163, 0x2d4253, 0x203343, 0x192733, 0x121b23]
            : [0xc3cfdc, 0xb5c2d0, 0x92a3b6, 0x7e91a5, 0xabb9c9, 0xc4cfdb, 0xd6dfe9]
        let edge = dark ? Color(rgb: 0xb0cede) : Color.white
        let base = Color(rgb: dark ? 0x11171d : 0xf7f8fa)
        ZStack {
            Canvas { ctx, size in
                ctx.scaleBy(x: size.width / 620, y: size.height / 247)
                let stops = zip(sky, [0.0, 0.32, 0.73, 1.0]).map {
                    Gradient.Stop(color: Color(rgb: $0), location: $1)
                }
                var backdrop = ctx
                backdrop.translateBy(x: 310, y: 190)
                backdrop.scaleBy(x: 2.7, y: 1)
                backdrop.fill(Path(CGRect(x: -200, y: -190, width: 400, height: 250)),
                              with: .radialGradient(Gradient(stops: stops), center: .zero, startRadius: 0, endRadius: 210))
                Self.stars(in: &ctx)
                for (index, coords) in Self.ridges.enumerated() {
                    let line = Self.contour(coords)
                    var front = line
                    front.addLine(to: .init(x: 638, y: 250))
                    front.addLine(to: .init(x: -12, y: 250))
                    front.closeSubpath()
                    ctx.fill(front, with: .color(Color(rgb: hills[index])))
                    ctx.stroke(line, with: .color(edge.opacity(0.73)), lineWidth: 0.95)
                    if [2, 4, 6].contains(index) {
                        for layer in 1...8 {
                            ctx.stroke(line.offsetBy(dx: 0, dy: 1.8 * CGFloat(layer)),
                                       with: .color(edge.opacity(0.345 - Double(layer) * 0.035)), lineWidth: 0.55)
                        }
                    }
                }
                ctx.fill(Path(.init(x: 0, y: 191, width: 620, height: 57)),
                         with: .linearGradient(Gradient(colors: [base.opacity(0), base]),
                                               startPoint: .init(x: 0, y: 191), endPoint: .init(x: 0, y: 246)))
            }
            SteelMoon().frame(width: 109, height: 109)
                .shadow(color: .black.opacity(0.22), radius: 3, y: 4)
                .offset(y: -12)
        }
        .frame(height: 221)
        .accessibilityHidden(true)
    }

    private static func stars(in ctx: inout GraphicsContext) {
        var seed = 24611
        func noise() -> CGFloat {
            seed = seed * 48271 % 2147483647
            return CGFloat(seed) / 2147483647
        }
        for _ in 0..<96 {
            let x = 5 + noise() * 610, y = 2 + noise() * 127, r = 0.33 + noise() * 0.76
            if (x < 87 && y < 36) || (x > 257 && x < 363 && y > 25) { continue }
            ctx.fill(Path(ellipseIn: .init(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
                     with: .color(.white.opacity(0.22 + noise() * 0.66)))
        }
        let bright: [(CGFloat, CGFloat, CGFloat)] = [
            (164, 74, 3.4), (379, 39, 2.2), (508, 103, 2.8), (470, 61, 2.1), (205, 129, 2.4), (120, 34, 1.6)
        ]
        for (x, y, r) in bright {
            let center = CGPoint(x: x, y: y)
            let sparkle = Path { p in
                p.move(to: .init(x: x, y: y - 1.6 * r))
                p.addQuadCurve(to: .init(x: x + 1.5 * r, y: y), control: center)
                p.addQuadCurve(to: .init(x: x, y: y + 1.6 * r), control: center)
                p.addQuadCurve(to: .init(x: x - 1.5 * r, y: y), control: center)
                p.addQuadCurve(to: .init(x: x, y: y - 1.6 * r), control: center)
            }
            ctx.fill(sparkle, with: .color(.white.opacity(0.96)))
        }
        var light = Path()
        light.move(to: .init(x: 410, y: 90))
        light.addLine(to: .init(x: 486, y: 67))
        light.move(to: .init(x: 105, y: 58))
        light.addLine(to: .init(x: 137, y: 47))
        ctx.stroke(light, with: .color(.white.opacity(0.24)), lineWidth: 0.7)
    }

    /// The first pair is the starting point. Subsequent pairs give the second
    /// control and end point of each segment, reflecting the first control.
    private static func contour(_ values: [CGFloat]) -> Path {
        Path { path in
            path.move(to: .init(x: values[0], y: values[1]))
            var reflected = CGPoint(x: values[2], y: values[3])
            for i in stride(from: 4, to: values.count, by: 4) {
                let control = CGPoint(x: values[i], y: values[i + 1])
                let end = CGPoint(x: values[i + 2], y: values[i + 3])
                path.addCurve(to: end, control1: reflected, control2: control)
                reflected = CGPoint(x: 2 * end.x - control.x, y: 2 * end.y - control.y)
            }
        }
    }

    private static let ridges: [[CGFloat]] = [
        [-12, 126, 37, 100, 93, 134, 135, 138, 181, 130, 237, 151, 322, 149, 357, 146, 432, 118, 470, 132, 521, 95, 636, 105],
        [-12, 118, 62, 117, 75, 160, 153, 150, 260, 179, 305, 166, 361, 159, 398, 147, 464, 131, 518, 144, 576, 114, 634, 119],
        [-12, 127, 22, 122, 73, 142, 111, 158, 171, 153, 235, 177, 349, 179, 412, 160, 482, 168, 531, 157, 599, 108, 636, 134],
        [-12, 151, 94, 135, 95, 165, 185, 177, 258, 190, 296, 195, 390, 174, 451, 177, 519, 165, 570, 153, 612, 142, 638, 145],
        [-12, 151, 25, 146, 81, 160, 123, 178, 202, 174, 272, 199, 379, 187, 446, 187, 536, 199, 635, 145],
        [-12, 180, 43, 156, 115, 191, 163, 196, 221, 204, 285, 208, 349, 211, 429, 198, 489, 200, 567, 181, 607, 167, 638, 174],
        [-12, 189, 86, 170, 134, 217, 202, 209, 250, 216, 314, 222, 395, 208, 475, 206, 565, 194, 638, 178]
    ]
}
