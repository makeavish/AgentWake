import AgentWakeCore
import AppKit

/// The menu bar always uses a template image so macOS can recolor it over
/// wallpaper, highlighted items and the contrast accessibility appearances.
enum MenuSymbol {
    static func image(_ signal: MoonSignal) -> NSImage {
        let size = NSSize(width: 21, height: 18)
        let image = NSImage(size: size, flipped: true) { _ in
            let path = NSBezierPath()
            path.move(to: .init(x: 15.2, y: 2.5))
            path.curve(to: .init(x: 1.5, y: 9), controlPoint1: .init(x: 9.8, y: -1.9), controlPoint2: .init(x: 1.5, y: 1.6))
            path.curve(to: .init(x: 15.4, y: 15.35), controlPoint1: .init(x: 1.5, y: 16.2), controlPoint2: .init(x: 9.9, y: 19.7))
            path.curve(to: .init(x: 7.25, y: 9), controlPoint1: .init(x: 10.88, y: 16.7), controlPoint2: .init(x: 7.25, y: 13))
            path.curve(to: .init(x: 15.2, y: 2.5), controlPoint1: .init(x: 7.25, y: 4.7), controlPoint2: .init(x: 10.95, y: 1.75))
            path.close()
            path.lineJoinStyle = .round
            NSColor.black.set()
            if signal == .idle || signal == .armed {
                path.lineWidth = 1.45
                path.stroke()
            } else {
                path.fill()
            }
            let badge = NSBezierPath()
            badge.lineWidth = 1.5
            badge.lineCapStyle = .round
            badge.lineJoinStyle = .round
            func line(_ points: (CGFloat, CGFloat)...) {
                for (i, point) in points.enumerated() {
                    let p = NSPoint(x: point.0, y: point.1)
                    if i == 0 { badge.move(to: p) } else { badge.line(to: p) }
                }
            }
            switch signal {
            case .idle: break
            case .armed:
                NSBezierPath(ovalIn: .init(x: 11, y: 5.7, width: 6.6, height: 6.6)).fill()
            case .open:
                line((10, 12.5), (10, 5.8), (18.3, 5.8), (18.3, 12.5))
                line((8.9, 12.6), (19.5, 12.6))
            case .verified:
                badge.lineWidth = 2.45
                line((9.8, 9.3), (13.05, 12.7), (19.1, 5.4))
            case .checking:
                badge.appendOval(in: .init(x: 9.7, y: 4.45, width: 9.1, height: 9.1))
                line((14.25, 6.4), (14.25, 9), (16.25, 10.45))
            case .paused:
                badge.lineWidth = 2.5
                line((11.9, 5.4), (11.9, 12.65))
                line((16.9, 5.4), (16.9, 12.65))
            case .warning:
                badge.lineWidth = 2.6
                line((14, 4.8), (14, 10.3))
                line((14, 13.4), (14, 13.5))
            }
            badge.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
