import AgentWakeCore
import SwiftUI

struct MoonTile: View {
    let signal: MoonSignal
    var size: CGFloat = 56

    private var badge: String? {
        switch signal {
        case .idle: nil
        case .armed: "circle.fill"
        case .open: "laptopcomputer"
        case .checking: "clock"
        case .verified: "checkmark"
        case .paused: "pause.fill"
        case .warning: "exclamationmark"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
        let tint = signal == .verified ? Color(rgb: 0x95efff)
            : signal == .warning ? Color(rgb: 0xffc267) : .white
        ZStack(alignment: .bottomTrailing) {
            shape.fill(LinearGradient(colors: [Color(rgb: 0x34414e), Color(rgb: 0x151e27), Color(rgb: 0x090f15)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6))
            SteelMoon(signal: signal)
                .padding(size * 0.045)
            if let badge {
                let width = max(11, size * 0.32)
                Image(systemName: badge)
                    .font(.system(size: width * (signal == .armed ? 0.36 : 0.53), weight: .bold))
                    .foregroundStyle(tint)
                    .frame(width: width, height: width)
                    .background(Circle().fill(Color(rgb: 0x172129)))
                    .overlay(Circle().strokeBorder(tint.opacity(signal == .verified || signal == .warning ? 1 : 0.55),
                                                    lineWidth: max(0.7, size * 0.014)))
                    .padding(size * 0.032)
            }
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.18), radius: size * 0.06, y: size * 0.04)
        .accessibilityHidden(true)
    }
}

struct SteelMoon: View {
    var signal: MoonSignal = .idle
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if signal == .checking && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
                drawing(phase: timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2)
            }
        } else {
            drawing(phase: nil)
        }
    }

    private func drawing(phase: Double?) -> some View {
        let flat = contrast == .increased || opaque
        return Canvas { context, size in
            let scale = min(size.width, size.height) / 128
            context.scaleBy(x: scale, y: scale)
            let shape = Self.hull
            let trace = Self.channel
            func gradient(_ colors: [(Double, Int, Double)], _ start: CGPoint, _ end: CGPoint) -> GraphicsContext.Shading {
                .linearGradient(Gradient(stops: colors.map {
                    .init(color: Color(rgb: $0.1).opacity($0.2), location: $0.0)
                }), startPoint: start, endPoint: end)
            }
            let face = gradient([
                (0, 0xffffff, 1), (0.08, 0xd7d7dc, 1), (0.19, 0xb1b2b9, 1), (0.34, 0x7a808b, 1),
                (0.46, 0x555b68, 1), (0.59, 0x444956, 1), (0.75, 0x757c87, 1), (0.88, 0x555d69, 1),
                (1, 0x3d434f, 1)
            ], .init(x: 70, y: 9), .init(x: 50, y: 120))
            let glint = gradient([
                (0, 0x111621, 0.45), (0.23, 0xffffff, 0.01), (0.43, 0xf7faff, 0.42),
                (0.68, 0xe2e4e9, 0.09), (0.9, 0xffffff, 0.65), (1, 0x8196ac, 0.23)
            ], .init(x: 8, y: 49), .init(x: 119, y: 78))
            let rim = gradient([(0, 0xffffff, 1), (0.28, 0xe1ebff, 1), (0.44, 0x6e7b8e, 1),
                                (0.62, 0xffffff, 1), (1, 0x506071, 1)], .init(x: 85, y: 8), .init(x: 49, y: 120))
            context.fill(shape.offsetBy(dx: 0, dy: 4), with: .color(Color(rgb: 0x050a11)))
            context.fill(shape.offsetBy(dx: 0, dy: 2.4), with: .color(Color(rgb: 0x293749)))
            context.fill(shape, with: flat ? .color(Color(rgb: 0xc3cad1)) : face)
            if !flat {
                context.fill(shape, with: glint)
                if scale > 0.5 {
                    var brushed = context
                    brushed.clip(to: shape)
                    for index in 0..<54 {
                        let r = 18 + 0.8 * CGFloat(index)
                        let ring = Path(ellipseIn: .init(x: 64 - r, y: 63.5 - r, width: 2 * r, height: 2 * r))
                        let color = index.isMultiple(of: 3) ? Color(rgb: 0x29425f) : .white
                        brushed.stroke(ring, with: .color(color.opacity(0.14)), lineWidth: 0.35)
                    }
                }
            }
            context.stroke(shape, with: flat ? .color(.white) : rim, lineWidth: 1.35)
            let lit = signal == .verified, warning = signal == .warning
            let edge = Color(rgb: lit ? 0x139ace : warning ? 0xff9f30 : 0x21303c)
            let core = Color(rgb: lit ? 0xc1fbff : warning ? 0xffdc9e : 0x3c4753)
            func stroke(_ path: Path, _ color: Color, _ width: CGFloat) {
                context.stroke(path, with: .color(color), style: .init(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            stroke(trace.offsetBy(dx: 0, dy: 0.6), .white.opacity(0.85), 7.1)
            stroke(trace, Color(rgb: 0x0b1a29), 6.3)
            if (lit || warning) && !flat {
                let aura = Color(rgb: lit ? 0x05ceff : 0xffb237)
                stroke(trace, aura.opacity(0.15), 13)
                stroke(trace, aura.opacity(0.44), 7.5)
            }
            stroke(trace, edge, lit || warning ? 5.2 : 3.25)
            stroke(trace, core, lit || warning ? 2.8 : 1.5)
            for point in [CGPoint(x: 56.7, y: 23), CGPoint(x: 94.4, y: 104.35)] {
                for (r, color): (CGFloat, Color) in [(4.1, Color(rgb: 0x15222f)), (3.1, edge), (1.95, core)] {
                    context.fill(Path(ellipseIn: .init(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r)),
                                 with: .color(color))
                }
            }
            if let phase {
                stroke(trace.trimmedPath(from: max(0, 0.88 - phase), to: min(1, 1 - phase)), .white, 2.5)
            }
        }.accessibilityHidden(true)
    }

    private static var hull: Path {
        Path { p in
            p.move(to: .init(x: 99.15, y: 19.5))
            p.addCurve(to: .init(x: 65.3, y: 8.1), control1: .init(x: 91, y: 12.4), control2: .init(x: 78.7, y: 8))
            p.addCurve(to: .init(x: 8, y: 64.3), control1: .init(x: 34, y: 8.1), control2: .init(x: 8, y: 33.3))
            p.addCurve(to: .init(x: 63.7, y: 120.4), control1: .init(x: 8, y: 95), control2: .init(x: 32.7, y: 120.4))
            p.addCurve(to: .init(x: 118.1, y: 83.4), control1: .init(x: 88.6, y: 120.4), control2: .init(x: 109.6, y: 105.8))
            p.addQuadCurve(to: .init(x: 116.8, y: 81.7), control: .init(x: 118.65, y: 81.7))
            p.addLine(to: .init(x: 111.5, y: 81.7))
            p.addQuadCurve(to: .init(x: 109.45, y: 82.8), control: .init(x: 110.2, y: 81.7))
            p.addCurve(to: .init(x: 83.9, y: 94.75), control1: .init(x: 103.65, y: 90.9), control2: .init(x: 94.4, y: 95.25))
            p.addCurve(to: .init(x: 52.5, y: 56.2), control1: .init(x: 64.2, y: 93.85), control2: .init(x: 50.35, y: 76.8))
            p.addCurve(to: .init(x: 98.05, y: 20.95), control1: .init(x: 54.85, y: 32.6), control2: .init(x: 75.2, y: 16.45))
            p.addQuadCurve(to: .init(x: 99.15, y: 19.5), control: .init(x: 100.15, y: 21.28))
            p.closeSubpath()
        }
    }

    private static var channel: Path {
        Path { p in
            p.move(to: .init(x: 56.7, y: 23.02))
            p.addCurve(to: .init(x: 26.15, y: 65.85), control1: .init(x: 37.8, y: 30.3), control2: .init(x: 26.15, y: 46.5))
            p.addCurve(to: .init(x: 39.25, y: 95.05), control1: .init(x: 26.15, y: 78), control2: .init(x: 32.2, y: 88.4))
            p.addQuadCurve(to: .init(x: 43.45, y: 94.65), control: .init(x: 41.4, y: 97.1))
            p.addLine(to: .init(x: 47.15, y: 90.38))
            p.addQuadCurve(to: .init(x: 49.76, y: 91.18), control: .init(x: 48.45, y: 88.7))
            p.addLine(to: .init(x: 55.46, y: 101.7))
            p.addQuadCurve(to: .init(x: 59.25, y: 105), control: .init(x: 56.7, y: 104.1))
            p.addCurve(to: .init(x: 94.44, y: 104.35), control1: .init(x: 71.6, y: 109.86), control2: .init(x: 83.85, y: 109.6))
        }
    }
}
