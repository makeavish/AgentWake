import AgentWakeCore
import SwiftUI

// Select the property wrapper explicitly. Some command-line SDKs declare the
// newer State macro without shipping its compiler plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    private static func adaptive(_ light: Int, _ dark: Int, increased: (Int, Int)? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let high = appearance.bestMatch(from: [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .aqua, .darkAqua])
            let options = high == .accessibilityHighContrastAqua || high == .accessibilityHighContrastDarkAqua
                ? increased ?? (light, dark) : (light, dark)
            let n = isDark ? options.1 : options.0
            return NSColor(srgbRed: CGFloat((n >> 16) & 255) / 255,
                           green: CGFloat((n >> 8) & 255) / 255, blue: CGFloat(n & 255) / 255, alpha: 1)
        })
    }

    static let panel = adaptive(0xf7f8fa, 0x11171d)
    static let well = adaptive(0xffffff, 0x1a232b)
    static let recess = adaptive(0xe9edf1, 0x25303a)
    static let hairline = adaptive(0xd7dde3, 0x33404a, increased: (0x626b73, 0x98a6b0))
    static let ink = adaptive(0x0e1721, 0xf0f3f6)
    static let subtext = adaptive(0x4c5a68, 0xafbcc8, increased: (0x243240, 0xd7dfe7))
    static let signal = adaptive(0x006387, 0x91efff)
    static let caution = adaptive(0x8d4e00, 0xffc771)
}

struct SteelKey: ButtonStyle {
    var large = false
    var secondary = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceTransparency) private var opaque

    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        let colors: [Color] = secondary ? [.well, .well] : dark
            ? [Color(rgb: 0xeff1f3), Color(rgb: 0xb5bbc2)]
            : [Color(rgb: 0x273340), Color(rgb: 0x0c1219)]
        let shape = RoundedRectangle(cornerRadius: large ? 11 : 7, style: .continuous)
        let flat = contrast == .increased || opaque
        configuration.label
            .font(.system(size: large ? 14 : 13, weight: .semibold))
            .foregroundStyle(secondary ? Color.ink : (dark ? Color(rgb: 0x0b121a) : Color.white))
            .padding(.horizontal, large ? 25 : 13)
            .frame(minWidth: large ? 206 : nil, minHeight: large ? 39 : 29)
            .background {
                shape.fill(LinearGradient(colors: flat ? [colors[0], colors[0]] : colors,
                                          startPoint: .top, endPoint: .bottom))
                shape.strokeBorder(secondary ? Color.hairline : Color.black.opacity(0.12), lineWidth: 1)
                if !flat {
                    shape.inset(by: 0.7).strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.24), .clear], startPoint: .top, endPoint: .center),
                        lineWidth: 0.8
                    )
                }
            }
            .clipShape(shape)
            .shadow(color: .black.opacity(secondary || flat ? 0.04 : 0.12), radius: 1.2, y: 1)
            .brightness(configuration.isPressed ? (dark && secondary ? 0.09 : -0.09) : 0)
            .opacity(enabled ? 1 : 0.45)
            .contentShape(shape)
    }
}

struct QuietButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color.subtext)
            .frame(minHeight: 26)
            .padding(.horizontal, 5)
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.5)
    }
}

struct Surface<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.well)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.hairline))
    }
}

struct AgentMark: View {
    let agent: AgentKind
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.recess)
            switch agent {
            case .claudeCode:
                Image(systemName: "sun.max.fill").font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color(rgb: 0xd76d44))
            case .codexCLI:
                Image(systemName: "terminal.fill").font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color(rgb: 0x8585ef))
            case .antigravityCLI:
                Image(systemName: "sparkle").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(rgb: 0x4285f4))
            case .antigravityDesktop:
                Image(systemName: "display").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(rgb: 0x4285f4))
            }
        }
        .frame(width: 25, height: 25)
        .accessibilityHidden(true)
    }
}

struct Instrument: View {
    let title: String
    let subtitle: String
    var signal: MoonSignal = .idle
    var detail: String?
    var size: CGFloat = 60

    var body: some View {
        HStack(spacing: 14) {
            MoonTile(signal: signal, size: size)
            VStack(alignment: .leading, spacing: 5) {
                if let detail {
                    Text(detail)
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(signal == .verified ? Color.signal : Color.subtext)
                }
                Text(title).font(.system(size: 21, weight: .semibold)).tracking(-0.4)
                    .accessibilityAddTraits(.isHeader)
                if !subtitle.isEmpty {
                    Text(subtitle).foregroundStyle(Color.subtext)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

struct DetailLine: View {
    let icon: String
    let title: String
    let text: String
    var warning = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(warning ? Color.caution : Color.subtext)
                .frame(width: 17, height: 17).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                if !text.isEmpty {
                    Text(text).font(.system(size: 12)).foregroundStyle(Color.subtext)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }.accessibilityElement(children: .combine)
    }
}

extension URL {
    var compactPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
