import SwiftUI

private struct GlassSurfaceOpacityKey: EnvironmentKey {
    /// Default lower opacity (0.34) for extra-clear translucent navigation & toolbars.
    static let defaultValue: Double = 0.34
}

extension EnvironmentValues {
    var glassSurfaceOpacity: Double {
        get { self[GlassSurfaceOpacityKey.self] }
        set { self[GlassSurfaceOpacityKey.self] = newValue }
    }
}

/// Extra-clear Liquid Glass surface.
/// Applies adjustable low opacity strictly to the background glass material/effect
/// while keeping foreground icons, text, and controls 100% crisp and legible.
struct LiquidGlassModifier: ViewModifier {
    @Environment(\.glassSurfaceOpacity) private var envOpacity
    var cornerRadius: CGFloat = 24
    var interactive: Bool = false
    var tint: Color? = nil
    var opacityOverride: Double? = nil

    private var surfaceOpacity: Double {
        min(max(opacityOverride ?? envOpacity, 0.12), 0.95)
    }

    func body(content: Content) -> some View {
        let isCapsule = cornerRadius >= 900
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let glass = Glass.regular.tint((tint ?? Color(uiColor: .systemBackground)).opacity(surfaceOpacity * 0.18))
            if isCapsule {
                content
                    .clipShape(Capsule())
                    .glassEffect(interactive ? glass.interactive() : glass, in: Capsule())
            } else {
                let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                content
                    .clipShape(shape)
                    .glassEffect(interactive ? glass.interactive() : glass, in: shape)
            }
        } else {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content.background { fallbackBackground(in: shape) }.clipShape(shape)
        }
        #else
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content.background { fallbackBackground(in: shape) }.clipShape(shape)
        #endif
    }

    private func fallbackBackground(in shape: RoundedRectangle) -> some View {
        ZStack {
            shape
                .fill(.ultraThinMaterial)
                .opacity(surfaceOpacity)
            shape
                .fill(Color.white.opacity(0.12 * surfaceOpacity))
            shape.fill(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.20 * surfaceOpacity),
                        Color.white.opacity(0.03 * surfaceOpacity),
                        Color.clear,
                        Color.white.opacity(0.06 * surfaceOpacity)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            if let tint {
                shape.fill(tint.opacity(0.14 * surfaceOpacity))
            }
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.45 * min(1, surfaceOpacity + 0.25)),
                        Color.white.opacity(0.12),
                        Color.black.opacity(0.07)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.8
            )
        }
        .shadow(color: .black.opacity(0.07), radius: 10, y: 4)
    }
}

extension GeometryProxy {
    /// Leading horizontal inset reserved for iPadOS 26 top-leading window controls ("traffic lights").
    /// Returns 0 on iOS < 26 or when running full-screen without corner window controls.
    var windowControlsLeadingInset: CGFloat {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return containerCornerInsets.topLeading.width
        }
        #endif
        return 0
    }

    /// True only when the app window occupies the full screen (not Split View, Slide Over, Stage Manager, or iPadOS 26 windowed mode).
    /// Checks actual UIWindow bounds vs screen bounds so hiding the top status bar (`statusBarHidden(true)`)
    /// never breaks full-screen detection or disables left-edge swipe gestures!
    var isFullScreenWindow: Bool {
        if windowControlsLeadingInset > 0 { return false }
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene, ws.activationState == .foregroundActive {
                let screenSize = ws.screen.bounds.size
                if let win = ws.windows.first(where: { $0.isKeyWindow }) ?? ws.windows.first {
                    let winSize = win.bounds.size
                    return abs(winSize.width - screenSize.width) < 4
                        && abs(winSize.height - screenSize.height) < 4
                }
                let fullW = size.width + safeAreaInsets.leading + safeAreaInsets.trailing
                let fullH = size.height + safeAreaInsets.top + safeAreaInsets.bottom
                return abs(fullW - screenSize.width) < 4 && abs(fullH - screenSize.height) < 36
            }
        }
        let screenSize = UIScreen.main.bounds.size
        let fullW = size.width + safeAreaInsets.leading + safeAreaInsets.trailing
        let fullH = size.height + safeAreaInsets.top + safeAreaInsets.bottom
        return abs(fullW - screenSize.width) < 4 && abs(fullH - screenSize.height) < 36
    }
}

/// Shared sidebar layout metrics so Home Sidebar (`LibraryView`) and Dual-Open / Note Switcher Sidebar
/// (`EditorView`) always use the exact same width and harmonious proportions across all iPad window sizes.
enum SidebarLayoutMetrics {
    static func drawerWidth(for containerWidth: CGFloat) -> CGFloat {
        if containerWidth < 500 {
            return max(240, min(360, containerWidth - 28))
        }
        if containerWidth < 800 {
            return min(380, max(286, containerWidth * 0.84))
        }
        return min(380, max(310, floor(containerWidth * 0.285)))
    }
}

extension View {
    /// Floating translucent Liquid Glass panel (toolbox, top bar capsules, zoom pill…).
    func liquidGlass(cornerRadius: CGFloat = 24,
                     interactive: Bool = false,
                     tint: Color? = nil,
                     opacity: Double? = nil) -> some View {
        modifier(LiquidGlassModifier(cornerRadius: cornerRadius,
                                     interactive: interactive,
                                     tint: tint,
                                     opacityOverride: opacity))
    }

    /// Native prominent Liquid Glass toolbar confirmation button: fills 100% of the system
    /// toolbar glass pill/circle edge-to-edge on iOS 26+ (no inner color circle with glass border ring),
    /// and falls back cleanly to `.borderedProminent` on iOS 17–25.
    @ViewBuilder
    func prominentGlassToolbarButton(tint: Color = .markButton) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self
                .buttonStyle(.glassProminent)
                .tint(tint)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .tint(tint)
        }
        #else
        self
            .buttonStyle(.borderedProminent)
            .tint(tint)
        #endif
    }
}

/// Ambient color backdrop so glass surfaces have something to refract.
struct GlassBackdrop: View {
    var body: some View {
        ZStack {
            Color(.systemBackground)
            Circle()
                .fill(Color.blue.opacity(0.35))
                .frame(width: 520, height: 520)
                .blur(radius: 90)
                .offset(x: -260, y: -320)
            Circle()
                .fill(Color.purple.opacity(0.30))
                .frame(width: 460, height: 460)
                .blur(radius: 90)
                .offset(x: 300, y: -180)
            Circle()
                .fill(Color.orange.opacity(0.28))
                .frame(width: 420, height: 420)
                .blur(radius: 100)
                .offset(x: 180, y: 380)
            Circle()
                .fill(Color.teal.opacity(0.26))
                .frame(width: 380, height: 380)
                .blur(radius: 90)
                .offset(x: -320, y: 300)
        }
        .ignoresSafeArea()
    }
}

// MARK: - App Global Theme Color Engine (Presets + ColorPicker + HEX)

struct AppThemePreset: Identifiable, Equatable {
    let id: String
    let name: String
    let hex: String

    static let defaultHex = "#0F57AD"
    static let presets: [AppThemePreset] = [
        AppThemePreset(id: "indigo", name: "经典靛蓝", hex: "#0F57AD"),
        AppThemePreset(id: "teal", name: "极光青", hex: "#0D9488"),
        AppThemePreset(id: "violet", name: "暮山紫", hex: "#6D4AFF"),
        AppThemePreset(id: "coral", name: "珊瑚橘", hex: "#E05A2B"),
        AppThemePreset(id: "forest", name: "松林绿", hex: "#15803D"),
        AppThemePreset(id: "crimson", name: "绯石红", hex: "#C81E3A"),
        AppThemePreset(id: "graphite", name: "曜石炭", hex: "#374151")
    ]
}

final class AppTheme: ObservableObject {
    static let shared = AppTheme()
    static let storageKey = "appThemeColorHex"
    static let defaultHex = AppThemePreset.defaultHex
    static let presets = AppThemePreset.presets

    @Published var themeHex: String {
        didSet {
            UserDefaults.standard.set(themeHex, forKey: Self.storageKey)
        }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.storageKey)
        if let saved, Self.normalizedHex(saved) != nil {
            self.themeHex = Self.normalizedHex(saved)!
        } else {
            self.themeHex = AppThemePreset.defaultHex
        }
    }

    static func normalizedHex(_ raw: String) -> String? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard cleaned.count == 6, cleaned.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + cleaned
    }

    func apply(hex: String) {
        guard let valid = Self.normalizedHex(hex) else { return }
        themeHex = valid
    }

    func resetDefault() {
        themeHex = AppThemePreset.defaultHex
    }

    static var currentHex: String {
        if let raw = UserDefaults.standard.string(forKey: storageKey),
           let valid = normalizedHex(raw) {
            return valid
        }
        return AppThemePreset.defaultHex
    }

    static var buttonUIColor: UIColor {
        UIColor(hex: currentHex)
    }

    static var accentUIColor: UIColor {
        let hex = currentHex
        let light = UIColor(hex: hex)
        return UIColor { traits in
            guard traits.userInterfaceStyle == .dark else { return light }
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            if light.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
                // Keep dark-mode accent vibrant and legible even for deep themes like Indigo or Graphite
                let liftedB = max(0.76, min(1.0, b + 0.34))
                let tunedS = s > 0.08 ? max(0.42, min(0.88, s * 0.85)) : 0.0
                return UIColor(hue: h, saturation: tunedS, brightness: liftedB, alpha: 1.0)
            }
            return light
        }
    }
}

extension Color {
    static var markAccent: Color {
        Color(uiColor: AppTheme.accentUIColor)
    }
    static var markButton: Color {
        Color(uiColor: AppTheme.buttonUIColor)
    }
}

// MARK: - Original Markable Action Icons (Unified across floating bars, menus & top bar)

enum MarkActionIconKind: String {
    case layers
    case duplicate
    case copy
    case paste
    case cut
    case moveUp
    case moveDown
    case group
    case ungroup
    case bringToFront
    case sendToBack
    case exportPage
    case screenshot
    case clearPage
    case clearAllPages
    case mergeLayers
}

struct MarkActionIcon: View {
    let kind: MarkActionIconKind
    var size: CGFloat = 20

    var body: some View {
        Canvas { ctx, sz in
            let s = min(sz.width, sz.height)
            let ox = (sz.width - s) * 0.5
            let oy = (sz.height - s) * 0.5
            ctx.translateBy(x: ox, y: oy)
            Self.draw(kind: kind, in: s, stroke: .foreground, context: &ctx)
        }
        .frame(width: size, height: size)
    }

    static func templateUIImage(_ kind: MarkActionIconKind, size: CGFloat = 18) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { rc in
            let cg = rc.cgContext
            Self.drawCG(kind: kind, in: size, color: .black, cg: cg)
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    private static func draw(kind: MarkActionIconKind, in s: CGFloat, stroke: GraphicsContext.Shading, context ctx: inout GraphicsContext) {
        let lw = max(1.2, s * 0.064)
        let style = StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round)
        let dashStyle = StrokeStyle(lineWidth: lw * 0.92, lineCap: .round, lineJoin: .round, dash: [s * 0.12, s * 0.11])

        switch kind {
        case .layers:
            // Markable stacked rounded plates with side index rail
            let topCard = Path { p in
                p.move(to: CGPoint(x: s * 0.50, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.34))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.54))
                p.addLine(to: CGPoint(x: s * 0.14, y: s * 0.34))
                p.closeSubpath()
            }
            ctx.stroke(topCard, with: stroke, style: style)
            let midPlate = Path { p in
                p.move(to: CGPoint(x: s * 0.18, y: s * 0.54))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.72))
                p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.54))
            }
            ctx.stroke(midPlate, with: stroke, style: style)
            let botPlate = Path { p in
                p.move(to: CGPoint(x: s * 0.22, y: s * 0.72))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.88))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.72))
            }
            ctx.stroke(botPlate, with: stroke, style: style)
            // Small center dot accent on top plate
            ctx.fill(Path(ellipseIn: CGRect(x: s * 0.455, y: s * 0.295, width: s * 0.09, height: s * 0.09)), with: stroke)

        case .duplicate:
            // Open L-shaped dashed back frame stopping cleanly at front card border (no dashed lines inside solid box)
            let back = Path { p in
                p.move(to: CGPoint(x: s * 0.30, y: s * 0.66))
                p.addLine(to: CGPoint(x: s * 0.25, y: s * 0.66))
                p.addQuadCurve(to: CGPoint(x: s * 0.14, y: s * 0.55), control: CGPoint(x: s * 0.14, y: s * 0.66))
                p.addLine(to: CGPoint(x: s * 0.14, y: s * 0.25))
                p.addQuadCurve(to: CGPoint(x: s * 0.25, y: s * 0.14), control: CGPoint(x: s * 0.14, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.55, y: s * 0.14))
                p.addQuadCurve(to: CGPoint(x: s * 0.66, y: s * 0.25), control: CGPoint(x: s * 0.66, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.66, y: s * 0.30))
            }
            ctx.stroke(back, with: stroke, style: dashStyle)
            let front = Path(roundedRect: CGRect(x: s * 0.34, y: s * 0.34, width: s * 0.52, height: s * 0.52), cornerRadius: s * 0.11)
            ctx.stroke(front, with: stroke, style: style)
            let plus = Path { p in
                p.move(to: CGPoint(x: s * 0.60, y: s * 0.48))
                p.addLine(to: CGPoint(x: s * 0.60, y: s * 0.72))
                p.move(to: CGPoint(x: s * 0.48, y: s * 0.60))
                p.addLine(to: CGPoint(x: s * 0.72, y: s * 0.60))
            }
            ctx.stroke(plus, with: stroke, style: style)

        case .copy:
            // Dual offset sheets with clean horizontal text lines on front card
            let back = Path { p in
                p.move(to: CGPoint(x: s * 0.34, y: s * 0.28))
                p.addLine(to: CGPoint(x: s * 0.34, y: s * 0.16))
                p.addQuadCurve(to: CGPoint(x: s * 0.44, y: s * 0.12), control: CGPoint(x: s * 0.34, y: s * 0.12))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.12))
                p.addQuadCurve(to: CGPoint(x: s * 0.86, y: s * 0.20), control: CGPoint(x: s * 0.86, y: s * 0.12))
                p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.62))
                p.addQuadCurve(to: CGPoint(x: s * 0.76, y: s * 0.70), control: CGPoint(x: s * 0.86, y: s * 0.70))
                p.addLine(to: CGPoint(x: s * 0.70, y: s * 0.70))
            }
            ctx.stroke(back, with: stroke, style: style)
            let front = Path(roundedRect: CGRect(x: s * 0.14, y: s * 0.28, width: s * 0.54, height: s * 0.60), cornerRadius: s * 0.10)
            ctx.stroke(front, with: stroke, style: style)
            let lines = Path { p in
                p.move(to: CGPoint(x: s * 0.26, y: s * 0.48))
                p.addLine(to: CGPoint(x: s * 0.56, y: s * 0.48))
                p.move(to: CGPoint(x: s * 0.26, y: s * 0.64))
                p.addLine(to: CGPoint(x: s * 0.48, y: s * 0.64))
            }
            ctx.stroke(lines, with: stroke, style: style)

        case .paste:
            // Rounded board with top clasp + crisp downward insertion arrow
            let board = Path(roundedRect: CGRect(x: s * 0.18, y: s * 0.22, width: s * 0.64, height: s * 0.68), cornerRadius: s * 0.11)
            ctx.stroke(board, with: stroke, style: style)
            let clasp = Path(roundedRect: CGRect(x: s * 0.36, y: s * 0.12, width: s * 0.28, height: s * 0.16), cornerRadius: s * 0.06)
            ctx.stroke(clasp, with: stroke, style: style)
            let arrow = Path { p in
                p.move(to: CGPoint(x: s * 0.50, y: s * 0.40))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.72))
                p.move(to: CGPoint(x: s * 0.37, y: s * 0.60))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.73))
                p.addLine(to: CGPoint(x: s * 0.63, y: s * 0.60))
            }
            ctx.stroke(arrow, with: stroke, style: style)

        case .cut:
            // Clean horizontal minimalist shears matching SF Symbols scissors proportions
            ctx.stroke(Path(ellipseIn: CGRect(x: s * 0.12, y: s * 0.17, width: s * 0.26, height: s * 0.26)), with: stroke, style: style)
            ctx.stroke(Path(ellipseIn: CGRect(x: s * 0.12, y: s * 0.57, width: s * 0.26, height: s * 0.26)), with: stroke, style: style)
            let blades = Path { p in
                p.move(to: CGPoint(x: s * 0.34, y: s * 0.61))
                p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.23))
                p.move(to: CGPoint(x: s * 0.34, y: s * 0.39))
                p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.77))
            }
            ctx.stroke(blades, with: stroke, style: style)

        case .moveUp:
            // Rising solid tile over receding dashed base + crisp upward arrow
            let lower = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.58, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08)
            ctx.stroke(lower, with: stroke, style: dashStyle)
            let upper = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.18, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08)
            ctx.stroke(upper, with: stroke, style: style)
            let upArrow = Path { p in
                p.move(to: CGPoint(x: s * 0.78, y: s * 0.80))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.22))
                p.move(to: CGPoint(x: s * 0.67, y: s * 0.34))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.21))
                p.addLine(to: CGPoint(x: s * 0.89, y: s * 0.34))
            }
            ctx.stroke(upArrow, with: stroke, style: style)

        case .group:
            // Solid bounding box with 4 corner handles enclosing two overlapping rounded elements
            let m = s * 0.14
            let hs = s * 0.11
            let corners = [CGPoint(x: m, y: m), CGPoint(x: s - m, y: m), CGPoint(x: m, y: s - m), CGPoint(x: s - m, y: s - m)]
            for c in corners {
                let rect = CGRect(x: c.x - hs * 0.5, y: c.y - hs * 0.5, width: hs, height: hs)
                ctx.fill(Path(roundedRect: rect, cornerRadius: s * 0.022), with: stroke)
            }
            let frameEdges = Path { p in
                p.move(to: CGPoint(x: m + hs * 0.5, y: m))
                p.addLine(to: CGPoint(x: s - m - hs * 0.5, y: m))
                p.move(to: CGPoint(x: m + hs * 0.5, y: s - m))
                p.addLine(to: CGPoint(x: s - m - hs * 0.5, y: s - m))
                p.move(to: CGPoint(x: m, y: m + hs * 0.5))
                p.addLine(to: CGPoint(x: m, y: s - m - hs * 0.5))
                p.move(to: CGPoint(x: s - m, y: m + hs * 0.5))
                p.addLine(to: CGPoint(x: s - m, y: s - m - hs * 0.5))
            }
            ctx.stroke(frameEdges, with: stroke, style: style)
            let objA = Path(roundedRect: CGRect(x: s * 0.27, y: s * 0.27, width: s * 0.28, height: s * 0.28), cornerRadius: s * 0.06)
            ctx.stroke(objA, with: stroke, style: style)
            let objB = Path { p in
                p.move(to: CGPoint(x: s * 0.55, y: s * 0.45))
                p.addLine(to: CGPoint(x: s * 0.67, y: s * 0.45))
                p.addQuadCurve(to: CGPoint(x: s * 0.73, y: s * 0.51), control: CGPoint(x: s * 0.73, y: s * 0.45))
                p.addLine(to: CGPoint(x: s * 0.73, y: s * 0.67))
                p.addQuadCurve(to: CGPoint(x: s * 0.67, y: s * 0.73), control: CGPoint(x: s * 0.73, y: s * 0.73))
                p.addLine(to: CGPoint(x: s * 0.51, y: s * 0.73))
                p.addQuadCurve(to: CGPoint(x: s * 0.45, y: s * 0.67), control: CGPoint(x: s * 0.45, y: s * 0.73))
                p.addLine(to: CGPoint(x: s * 0.45, y: s * 0.55))
            }
            ctx.stroke(objB, with: stroke, style: style)

        case .ungroup:
            // Dissolved dashed outer frame (no handles) + same two elements clearly separated
            let outer = Path(roundedRect: CGRect(x: s * 0.12, y: s * 0.12, width: s * 0.76, height: s * 0.76), cornerRadius: s * 0.11)
            ctx.stroke(outer, with: stroke, style: dashStyle)
            let objA = Path(roundedRect: CGRect(x: s * 0.23, y: s * 0.23, width: s * 0.24, height: s * 0.24), cornerRadius: s * 0.055)
            ctx.stroke(objA, with: stroke, style: style)
            let objB = Path(roundedRect: CGRect(x: s * 0.53, y: s * 0.53, width: s * 0.24, height: s * 0.24), cornerRadius: s * 0.055)
            ctx.stroke(objB, with: stroke, style: style)

        case .moveDown:
            // Sinking solid tile under receding dashed top + crisp downward arrow
            let upper = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.18, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08)
            ctx.stroke(upper, with: stroke, style: dashStyle)
            let lower = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.58, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08)
            ctx.stroke(lower, with: stroke, style: style)
            let downArrow = Path { p in
                p.move(to: CGPoint(x: s * 0.78, y: s * 0.22))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.80))
                p.move(to: CGPoint(x: s * 0.67, y: s * 0.68))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.81))
                p.addLine(to: CGPoint(x: s * 0.89, y: s * 0.68))
            }
            ctx.stroke(downArrow, with: stroke, style: style)

        case .bringToFront:
            let bar = Path { p in
                p.move(to: CGPoint(x: s * 0.16, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.84, y: s * 0.14))
            }
            ctx.stroke(bar, with: stroke, style: style)
            let card = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.30, width: s * 0.42, height: s * 0.28), cornerRadius: s * 0.08)
            ctx.stroke(card, with: stroke, style: style)
            let base = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.66, width: s * 0.42, height: s * 0.20), cornerRadius: s * 0.06)
            ctx.stroke(base, with: stroke, style: dashStyle)
            let arrow = Path { p in
                p.move(to: CGPoint(x: s * 0.78, y: s * 0.86))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.26))
                p.move(to: CGPoint(x: s * 0.67, y: s * 0.38))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.25))
                p.addLine(to: CGPoint(x: s * 0.89, y: s * 0.38))
            }
            ctx.stroke(arrow, with: stroke, style: style)

        case .sendToBack:
            let bar = Path { p in
                p.move(to: CGPoint(x: s * 0.16, y: s * 0.86))
                p.addLine(to: CGPoint(x: s * 0.84, y: s * 0.86))
            }
            ctx.stroke(bar, with: stroke, style: style)
            let top = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.14, width: s * 0.42, height: s * 0.20), cornerRadius: s * 0.06)
            ctx.stroke(top, with: stroke, style: dashStyle)
            let card = Path(roundedRect: CGRect(x: s * 0.16, y: s * 0.42, width: s * 0.42, height: s * 0.28), cornerRadius: s * 0.08)
            ctx.stroke(card, with: stroke, style: style)
            let arrow = Path { p in
                p.move(to: CGPoint(x: s * 0.78, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.74))
                p.move(to: CGPoint(x: s * 0.67, y: s * 0.62))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.75))
                p.addLine(to: CGPoint(x: s * 0.89, y: s * 0.62))
            }
            ctx.stroke(arrow, with: stroke, style: style)

        case .exportPage:
            // Rounded page sheet with crisp upward export arrow
            let sheet = Path { p in
                p.move(to: CGPoint(x: s * 0.34, y: s * 0.24))
                p.addLine(to: CGPoint(x: s * 0.22, y: s * 0.24))
                p.addQuadCurve(to: CGPoint(x: s * 0.16, y: s * 0.30), control: CGPoint(x: s * 0.16, y: s * 0.24))
                p.addLine(to: CGPoint(x: s * 0.16, y: s * 0.80))
                p.addQuadCurve(to: CGPoint(x: s * 0.22, y: s * 0.86), control: CGPoint(x: s * 0.16, y: s * 0.86))
                p.addLine(to: CGPoint(x: s * 0.78, y: s * 0.86))
                p.addQuadCurve(to: CGPoint(x: s * 0.84, y: s * 0.80), control: CGPoint(x: s * 0.84, y: s * 0.86))
                p.addLine(to: CGPoint(x: s * 0.84, y: s * 0.30))
                p.addQuadCurve(to: CGPoint(x: s * 0.78, y: s * 0.24), control: CGPoint(x: s * 0.84, y: s * 0.24))
                p.addLine(to: CGPoint(x: s * 0.66, y: s * 0.24))
            }
            ctx.stroke(sheet, with: stroke, style: style)
            let arrow = Path { p in
                p.move(to: CGPoint(x: s * 0.50, y: s * 0.62))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.14))
                p.move(to: CGPoint(x: s * 0.36, y: s * 0.28))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.13))
                p.addLine(to: CGPoint(x: s * 0.64, y: s * 0.28))
            }
            ctx.stroke(arrow, with: stroke, style: style)

        case .screenshot:
            // Slender rounded viewfinder corners + inner camera lens ring & shutter dot
            let corners = Path { p in
                // Top-left
                p.move(to: CGPoint(x: s * 0.14, y: s * 0.33))
                p.addLine(to: CGPoint(x: s * 0.14, y: s * 0.21))
                p.addQuadCurve(to: CGPoint(x: s * 0.21, y: s * 0.14), control: CGPoint(x: s * 0.14, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.33, y: s * 0.14))
                // Top-right
                p.move(to: CGPoint(x: s * 0.67, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.79, y: s * 0.14))
                p.addQuadCurve(to: CGPoint(x: s * 0.86, y: s * 0.21), control: CGPoint(x: s * 0.86, y: s * 0.14))
                p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.33))
                // Bottom-right
                p.move(to: CGPoint(x: s * 0.86, y: s * 0.67))
                p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.79))
                p.addQuadCurve(to: CGPoint(x: s * 0.79, y: s * 0.86), control: CGPoint(x: s * 0.86, y: s * 0.86))
                p.addLine(to: CGPoint(x: s * 0.67, y: s * 0.86))
                // Bottom-left
                p.move(to: CGPoint(x: s * 0.33, y: s * 0.86))
                p.addLine(to: CGPoint(x: s * 0.21, y: s * 0.86))
                p.addQuadCurve(to: CGPoint(x: s * 0.14, y: s * 0.79), control: CGPoint(x: s * 0.14, y: s * 0.86))
                p.addLine(to: CGPoint(x: s * 0.14, y: s * 0.67))
            }
            ctx.stroke(corners, with: stroke, style: style)
            let innerFrame = Path(roundedRect: CGRect(x: s * 0.29, y: s * 0.32, width: s * 0.42, height: s * 0.36), cornerRadius: s * 0.08)
            ctx.stroke(innerFrame, with: stroke, style: StrokeStyle(lineWidth: lw * 0.94, lineCap: .round, lineJoin: .round))
            let lens = Path(ellipseIn: CGRect(x: s * 0.41, y: s * 0.41, width: s * 0.18, height: s * 0.18))
            ctx.stroke(lens, with: stroke, style: StrokeStyle(lineWidth: lw * 0.92, lineCap: .round, lineJoin: .round))
            ctx.fill(Path(ellipseIn: CGRect(x: s * 0.60, y: s * 0.37, width: s * 0.06, height: s * 0.06)), with: stroke)

        case .clearPage:
            // Single rounded page silhouette with clean '×' clear mark
            let page = Path(roundedRect: CGRect(x: s * 0.21, y: s * 0.13, width: s * 0.58, height: s * 0.74), cornerRadius: s * 0.10)
            ctx.stroke(page, with: stroke, style: style)
            let marks = Path { p in
                p.move(to: CGPoint(x: s * 0.34, y: s * 0.28))
                p.addLine(to: CGPoint(x: s * 0.56, y: s * 0.28))
                p.move(to: CGPoint(x: s * 0.38, y: s * 0.46))
                p.addLine(to: CGPoint(x: s * 0.62, y: s * 0.70))
                p.move(to: CGPoint(x: s * 0.62, y: s * 0.46))
                p.addLine(to: CGPoint(x: s * 0.38, y: s * 0.70))
            }
            ctx.stroke(marks, with: stroke, style: style)

        case .clearAllPages:
            // Stacked dual pages with clean '×' clear mark on front sheet
            let back = Path { p in
                p.move(to: CGPoint(x: s * 0.34, y: s * 0.27))
                p.addLine(to: CGPoint(x: s * 0.34, y: s * 0.18))
                p.addQuadCurve(to: CGPoint(x: s * 0.43, y: s * 0.12), control: CGPoint(x: s * 0.34, y: s * 0.12))
                p.addLine(to: CGPoint(x: s * 0.77, y: s * 0.12))
                p.addQuadCurve(to: CGPoint(x: s * 0.86, y: s * 0.21), control: CGPoint(x: s * 0.86, y: s * 0.12))
                p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.63))
                p.addQuadCurve(to: CGPoint(x: s * 0.77, y: s * 0.72), control: CGPoint(x: s * 0.86, y: s * 0.72))
                p.addLine(to: CGPoint(x: s * 0.69, y: s * 0.72))
            }
            ctx.stroke(back, with: stroke, style: style)
            let front = Path(roundedRect: CGRect(x: s * 0.14, y: s * 0.27, width: s * 0.55, height: s * 0.61), cornerRadius: s * 0.10)
            ctx.stroke(front, with: stroke, style: style)
            let cross = Path { p in
                p.move(to: CGPoint(x: s * 0.30, y: s * 0.47))
                p.addLine(to: CGPoint(x: s * 0.53, y: s * 0.70))
                p.move(to: CGPoint(x: s * 0.53, y: s * 0.47))
                p.addLine(to: CGPoint(x: s * 0.30, y: s * 0.70))
            }
            ctx.stroke(cross, with: stroke, style: style)

        case .mergeLayers:
            // Symmetrical top/bottom inward arrows merging into opposing horizontal brackets
            let p = Path { p in
                // Top bracket
                p.move(to: CGPoint(x: s * 0.18, y: s * 0.27))
                p.addLine(to: CGPoint(x: s * 0.18, y: s * 0.42))
                p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.42))
                p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.27))
                // Top inward arrow
                p.move(to: CGPoint(x: s * 0.50, y: s * 0.13))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.33))
                p.move(to: CGPoint(x: s * 0.39, y: s * 0.24))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.34))
                p.addLine(to: CGPoint(x: s * 0.61, y: s * 0.24))
                // Bottom bracket
                p.move(to: CGPoint(x: s * 0.18, y: s * 0.73))
                p.addLine(to: CGPoint(x: s * 0.18, y: s * 0.58))
                p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.58))
                p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.73))
                // Bottom inward arrow
                p.move(to: CGPoint(x: s * 0.50, y: s * 0.87))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.67))
                p.move(to: CGPoint(x: s * 0.39, y: s * 0.76))
                p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.66))
                p.addLine(to: CGPoint(x: s * 0.61, y: s * 0.76))
            }
            ctx.stroke(p, with: stroke, style: style)
        }
    }

    private static func drawCG(kind: MarkActionIconKind, in s: CGFloat, color: UIColor, cg: CGContext) {
        let lw = max(1.2, s * 0.064)
        cg.setStrokeColor(color.cgColor)
        cg.setFillColor(color.cgColor)
        cg.setLineWidth(lw)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        func strokeSolid(_ p: CGPath) {
            cg.setLineDash(phase: 0, lengths: [])
            cg.setLineWidth(lw)
            cg.addPath(p)
            cg.strokePath()
        }
        func strokeDashed(_ p: CGPath) {
            cg.setLineDash(phase: 0, lengths: [s * 0.12, s * 0.11])
            cg.setLineWidth(lw * 0.92)
            cg.addPath(p)
            cg.strokePath()
            cg.setLineDash(phase: 0, lengths: [])
        }

        switch kind {
        case .layers:
            let top = CGMutablePath()
            top.move(to: CGPoint(x: s * 0.50, y: s * 0.14))
            top.addLine(to: CGPoint(x: s * 0.86, y: s * 0.34))
            top.addLine(to: CGPoint(x: s * 0.50, y: s * 0.54))
            top.addLine(to: CGPoint(x: s * 0.14, y: s * 0.34))
            top.closeSubpath()
            strokeSolid(top)
            let mid = CGMutablePath()
            mid.move(to: CGPoint(x: s * 0.18, y: s * 0.54))
            mid.addLine(to: CGPoint(x: s * 0.50, y: s * 0.72))
            mid.addLine(to: CGPoint(x: s * 0.82, y: s * 0.54))
            strokeSolid(mid)
            let bot = CGMutablePath()
            bot.move(to: CGPoint(x: s * 0.22, y: s * 0.72))
            bot.addLine(to: CGPoint(x: s * 0.50, y: s * 0.88))
            bot.addLine(to: CGPoint(x: s * 0.78, y: s * 0.72))
            strokeSolid(bot)
            cg.fillEllipse(in: CGRect(x: s * 0.455, y: s * 0.295, width: s * 0.09, height: s * 0.09))

        case .duplicate:
            let back = CGMutablePath()
            back.move(to: CGPoint(x: s * 0.30, y: s * 0.66))
            back.addLine(to: CGPoint(x: s * 0.25, y: s * 0.66))
            back.addQuadCurve(to: CGPoint(x: s * 0.14, y: s * 0.55), control: CGPoint(x: s * 0.14, y: s * 0.66))
            back.addLine(to: CGPoint(x: s * 0.14, y: s * 0.25))
            back.addQuadCurve(to: CGPoint(x: s * 0.25, y: s * 0.14), control: CGPoint(x: s * 0.14, y: s * 0.14))
            back.addLine(to: CGPoint(x: s * 0.55, y: s * 0.14))
            back.addQuadCurve(to: CGPoint(x: s * 0.66, y: s * 0.25), control: CGPoint(x: s * 0.66, y: s * 0.14))
            back.addLine(to: CGPoint(x: s * 0.66, y: s * 0.30))
            strokeDashed(back)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.34, y: s * 0.34, width: s * 0.52, height: s * 0.52), cornerRadius: s * 0.11).cgPath)
            let plus = CGMutablePath()
            plus.move(to: CGPoint(x: s * 0.60, y: s * 0.48))
            plus.addLine(to: CGPoint(x: s * 0.60, y: s * 0.72))
            plus.move(to: CGPoint(x: s * 0.48, y: s * 0.60))
            plus.addLine(to: CGPoint(x: s * 0.72, y: s * 0.60))
            strokeSolid(plus)

        case .copy:
            let back = CGMutablePath()
            back.move(to: CGPoint(x: s * 0.34, y: s * 0.28))
            back.addLine(to: CGPoint(x: s * 0.34, y: s * 0.16))
            back.addQuadCurve(to: CGPoint(x: s * 0.44, y: s * 0.12), control: CGPoint(x: s * 0.34, y: s * 0.12))
            back.addLine(to: CGPoint(x: s * 0.78, y: s * 0.12))
            back.addQuadCurve(to: CGPoint(x: s * 0.86, y: s * 0.20), control: CGPoint(x: s * 0.86, y: s * 0.12))
            back.addLine(to: CGPoint(x: s * 0.86, y: s * 0.62))
            back.addQuadCurve(to: CGPoint(x: s * 0.76, y: s * 0.70), control: CGPoint(x: s * 0.86, y: s * 0.70))
            back.addLine(to: CGPoint(x: s * 0.70, y: s * 0.70))
            strokeSolid(back)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.14, y: s * 0.28, width: s * 0.54, height: s * 0.60), cornerRadius: s * 0.10).cgPath)
            let lines = CGMutablePath()
            lines.move(to: CGPoint(x: s * 0.26, y: s * 0.48))
            lines.addLine(to: CGPoint(x: s * 0.56, y: s * 0.48))
            lines.move(to: CGPoint(x: s * 0.26, y: s * 0.64))
            lines.addLine(to: CGPoint(x: s * 0.48, y: s * 0.64))
            strokeSolid(lines)

        case .paste:
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.18, y: s * 0.22, width: s * 0.64, height: s * 0.68), cornerRadius: s * 0.11).cgPath)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.36, y: s * 0.12, width: s * 0.28, height: s * 0.16), cornerRadius: s * 0.06).cgPath)
            let arrow = CGMutablePath()
            arrow.move(to: CGPoint(x: s * 0.50, y: s * 0.40))
            arrow.addLine(to: CGPoint(x: s * 0.50, y: s * 0.72))
            arrow.move(to: CGPoint(x: s * 0.37, y: s * 0.60))
            arrow.addLine(to: CGPoint(x: s * 0.50, y: s * 0.73))
            arrow.addLine(to: CGPoint(x: s * 0.63, y: s * 0.60))
            strokeSolid(arrow)

        case .cut:
            strokeSolid(CGPath(ellipseIn: CGRect(x: s * 0.12, y: s * 0.17, width: s * 0.26, height: s * 0.26), transform: nil))
            strokeSolid(CGPath(ellipseIn: CGRect(x: s * 0.12, y: s * 0.57, width: s * 0.26, height: s * 0.26), transform: nil))
            let blades = CGMutablePath()
            blades.move(to: CGPoint(x: s * 0.34, y: s * 0.61))
            blades.addLine(to: CGPoint(x: s * 0.86, y: s * 0.23))
            blades.move(to: CGPoint(x: s * 0.34, y: s * 0.39))
            blades.addLine(to: CGPoint(x: s * 0.86, y: s * 0.77))
            strokeSolid(blades)

        case .moveUp:
            strokeDashed(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.58, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08).cgPath)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.18, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08).cgPath)
            let up = CGMutablePath()
            up.move(to: CGPoint(x: s * 0.78, y: s * 0.80))
            up.addLine(to: CGPoint(x: s * 0.78, y: s * 0.22))
            up.move(to: CGPoint(x: s * 0.67, y: s * 0.34))
            up.addLine(to: CGPoint(x: s * 0.78, y: s * 0.21))
            up.addLine(to: CGPoint(x: s * 0.89, y: s * 0.34))
            strokeSolid(up)

        case .group:
            let m = s * 0.14
            let hs = s * 0.11
            let corners = [CGPoint(x: m, y: m), CGPoint(x: s - m, y: m), CGPoint(x: m, y: s - m), CGPoint(x: s - m, y: s - m)]
            cg.setFillColor(color.cgColor)
            for c in corners {
                let rect = CGRect(x: c.x - hs * 0.5, y: c.y - hs * 0.5, width: hs, height: hs)
                cg.addPath(UIBezierPath(roundedRect: rect, cornerRadius: s * 0.022).cgPath)
                cg.fillPath()
            }
            let frameEdges = CGMutablePath()
            frameEdges.move(to: CGPoint(x: m + hs * 0.5, y: m))
            frameEdges.addLine(to: CGPoint(x: s - m - hs * 0.5, y: m))
            frameEdges.move(to: CGPoint(x: m + hs * 0.5, y: s - m))
            frameEdges.addLine(to: CGPoint(x: s - m - hs * 0.5, y: s - m))
            frameEdges.move(to: CGPoint(x: m, y: m + hs * 0.5))
            frameEdges.addLine(to: CGPoint(x: m, y: s - m - hs * 0.5))
            frameEdges.move(to: CGPoint(x: s - m, y: m + hs * 0.5))
            frameEdges.addLine(to: CGPoint(x: s - m, y: s - m - hs * 0.5))
            strokeSolid(frameEdges)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.27, y: s * 0.27, width: s * 0.28, height: s * 0.28), cornerRadius: s * 0.06).cgPath)
            let objB = CGMutablePath()
            objB.move(to: CGPoint(x: s * 0.55, y: s * 0.45))
            objB.addLine(to: CGPoint(x: s * 0.67, y: s * 0.45))
            objB.addQuadCurve(to: CGPoint(x: s * 0.73, y: s * 0.51), control: CGPoint(x: s * 0.73, y: s * 0.45))
            objB.addLine(to: CGPoint(x: s * 0.73, y: s * 0.67))
            objB.addQuadCurve(to: CGPoint(x: s * 0.67, y: s * 0.73), control: CGPoint(x: s * 0.73, y: s * 0.73))
            objB.addLine(to: CGPoint(x: s * 0.51, y: s * 0.73))
            objB.addQuadCurve(to: CGPoint(x: s * 0.45, y: s * 0.67), control: CGPoint(x: s * 0.45, y: s * 0.73))
            objB.addLine(to: CGPoint(x: s * 0.45, y: s * 0.55))
            strokeSolid(objB)

        case .ungroup:
            strokeDashed(UIBezierPath(roundedRect: CGRect(x: s * 0.12, y: s * 0.12, width: s * 0.76, height: s * 0.76), cornerRadius: s * 0.11).cgPath)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.23, y: s * 0.23, width: s * 0.24, height: s * 0.24), cornerRadius: s * 0.055).cgPath)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.53, y: s * 0.53, width: s * 0.24, height: s * 0.24), cornerRadius: s * 0.055).cgPath)

        case .moveDown:
            strokeDashed(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.18, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08).cgPath)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.58, width: s * 0.44, height: s * 0.28), cornerRadius: s * 0.08).cgPath)
            let down = CGMutablePath()
            down.move(to: CGPoint(x: s * 0.78, y: s * 0.22))
            down.addLine(to: CGPoint(x: s * 0.78, y: s * 0.80))
            down.move(to: CGPoint(x: s * 0.67, y: s * 0.68))
            down.addLine(to: CGPoint(x: s * 0.78, y: s * 0.81))
            down.addLine(to: CGPoint(x: s * 0.89, y: s * 0.68))
            strokeSolid(down)

        case .bringToFront:
            let bar = CGMutablePath()
            bar.move(to: CGPoint(x: s * 0.16, y: s * 0.14))
            bar.addLine(to: CGPoint(x: s * 0.84, y: s * 0.14))
            strokeSolid(bar)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.30, width: s * 0.42, height: s * 0.28), cornerRadius: s * 0.08).cgPath)
            strokeDashed(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.66, width: s * 0.42, height: s * 0.20), cornerRadius: s * 0.06).cgPath)
            let arrow = CGMutablePath()
            arrow.move(to: CGPoint(x: s * 0.78, y: s * 0.86))
            arrow.addLine(to: CGPoint(x: s * 0.78, y: s * 0.26))
            arrow.move(to: CGPoint(x: s * 0.67, y: s * 0.38))
            arrow.addLine(to: CGPoint(x: s * 0.78, y: s * 0.25))
            arrow.addLine(to: CGPoint(x: s * 0.89, y: s * 0.38))
            strokeSolid(arrow)

        case .sendToBack:
            let bar = CGMutablePath()
            bar.move(to: CGPoint(x: s * 0.16, y: s * 0.86))
            bar.addLine(to: CGPoint(x: s * 0.84, y: s * 0.86))
            strokeSolid(bar)
            strokeDashed(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.14, width: s * 0.42, height: s * 0.20), cornerRadius: s * 0.06).cgPath)
            strokeSolid(UIBezierPath(roundedRect: CGRect(x: s * 0.16, y: s * 0.42, width: s * 0.42, height: s * 0.28), cornerRadius: s * 0.08).cgPath)
            let arrow = CGMutablePath()
            arrow.move(to: CGPoint(x: s * 0.78, y: s * 0.14))
            arrow.addLine(to: CGPoint(x: s * 0.78, y: s * 0.74))
            arrow.move(to: CGPoint(x: s * 0.67, y: s * 0.62))
            arrow.addLine(to: CGPoint(x: s * 0.78, y: s * 0.75))
            arrow.addLine(to: CGPoint(x: s * 0.89, y: s * 0.62))
            strokeSolid(arrow)

        case .exportPage:
            let sheet = CGMutablePath()
            sheet.move(to: CGPoint(x: s * 0.34, y: s * 0.24))
            sheet.addLine(to: CGPoint(x: s * 0.22, y: s * 0.24))
            sheet.addQuadCurve(to: CGPoint(x: s * 0.16, y: s * 0.30), control: CGPoint(x: s * 0.16, y: s * 0.24))
            sheet.addLine(to: CGPoint(x: s * 0.16, y: s * 0.80))
            sheet.addQuadCurve(to: CGPoint(x: s * 0.22, y: s * 0.86), control: CGPoint(x: s * 0.16, y: s * 0.86))
            sheet.addLine(to: CGPoint(x: s * 0.78, y: s * 0.86))
            sheet.addQuadCurve(to: CGPoint(x: s * 0.84, y: s * 0.80), control: CGPoint(x: s * 0.84, y: s * 0.86))
            sheet.addLine(to: CGPoint(x: s * 0.84, y: s * 0.30))
            sheet.addQuadCurve(to: CGPoint(x: s * 0.78, y: s * 0.24), control: CGPoint(x: s * 0.84, y: s * 0.24))
            sheet.addLine(to: CGPoint(x: s * 0.66, y: s * 0.24))
            strokeSolid(sheet)
            let arrow = CGMutablePath()
            arrow.move(to: CGPoint(x: s * 0.50, y: s * 0.62))
            arrow.addLine(to: CGPoint(x: s * 0.50, y: s * 0.14))
            arrow.move(to: CGPoint(x: s * 0.36, y: s * 0.28))
            arrow.addLine(to: CGPoint(x: s * 0.50, y: s * 0.13))
            arrow.addLine(to: CGPoint(x: s * 0.64, y: s * 0.28))
            strokeSolid(arrow)

        case .screenshot:
            let corners = CGMutablePath()
            corners.move(to: CGPoint(x: s * 0.14, y: s * 0.33))
            corners.addLine(to: CGPoint(x: s * 0.14, y: s * 0.21))
            corners.addQuadCurve(to: CGPoint(x: s * 0.21, y: s * 0.14), control: CGPoint(x: s * 0.14, y: s * 0.14))
            corners.addLine(to: CGPoint(x: s * 0.33, y: s * 0.14))
            corners.move(to: CGPoint(x: s * 0.67, y: s * 0.14))
            corners.addLine(to: CGPoint(x: s * 0.79, y: s * 0.14))
            corners.addQuadCurve(to: CGPoint(x: s * 0.86, y: s * 0.21), control: CGPoint(x: s * 0.86, y: s * 0.14))
            corners.addLine(to: CGPoint(x: s * 0.86, y: s * 0.33))
            corners.move(to: CGPoint(x: s * 0.86, y: s * 0.67))
            corners.addLine(to: CGPoint(x: s * 0.86, y: s * 0.79))
            corners.addQuadCurve(to: CGPoint(x: s * 0.79, y: s * 0.86), control: CGPoint(x: s * 0.86, y: s * 0.86))
            corners.addLine(to: CGPoint(x: s * 0.67, y: s * 0.86))
            corners.move(to: CGPoint(x: s * 0.33, y: s * 0.86))
            corners.addLine(to: CGPoint(x: s * 0.21, y: s * 0.86))
            corners.addQuadCurve(to: CGPoint(x: s * 0.14, y: s * 0.79), control: CGPoint(x: s * 0.14, y: s * 0.86))
            corners.addLine(to: CGPoint(x: s * 0.14, y: s * 0.67))
            strokeSolid(corners)
            cg.setLineWidth(lw * 0.94)
            cg.addPath(UIBezierPath(roundedRect: CGRect(x: s * 0.29, y: s * 0.32, width: s * 0.42, height: s * 0.36), cornerRadius: s * 0.08).cgPath)
            cg.strokePath()
            cg.setLineWidth(lw * 0.92)
            cg.strokeEllipse(in: CGRect(x: s * 0.41, y: s * 0.41, width: s * 0.18, height: s * 0.18))
            cg.fillEllipse(in: CGRect(x: s * 0.60, y: s * 0.37, width: s * 0.06, height: s * 0.06))

        case .clearPage:
            cg.setLineWidth(lw)
            cg.addPath(UIBezierPath(roundedRect: CGRect(x: s * 0.21, y: s * 0.13, width: s * 0.58, height: s * 0.74), cornerRadius: s * 0.10).cgPath)
            cg.strokePath()
            let marks = CGMutablePath()
            marks.move(to: CGPoint(x: s * 0.34, y: s * 0.28))
            marks.addLine(to: CGPoint(x: s * 0.56, y: s * 0.28))
            marks.move(to: CGPoint(x: s * 0.38, y: s * 0.46))
            marks.addLine(to: CGPoint(x: s * 0.62, y: s * 0.70))
            marks.move(to: CGPoint(x: s * 0.62, y: s * 0.46))
            marks.addLine(to: CGPoint(x: s * 0.38, y: s * 0.70))
            strokeSolid(marks)

        case .clearAllPages:
            let back = CGMutablePath()
            back.move(to: CGPoint(x: s * 0.34, y: s * 0.27))
            back.addLine(to: CGPoint(x: s * 0.34, y: s * 0.18))
            back.addQuadCurve(to: CGPoint(x: s * 0.43, y: s * 0.12), control: CGPoint(x: s * 0.34, y: s * 0.12))
            back.addLine(to: CGPoint(x: s * 0.77, y: s * 0.12))
            back.addQuadCurve(to: CGPoint(x: s * 0.86, y: s * 0.21), control: CGPoint(x: s * 0.86, y: s * 0.12))
            back.addLine(to: CGPoint(x: s * 0.86, y: s * 0.63))
            back.addQuadCurve(to: CGPoint(x: s * 0.77, y: s * 0.72), control: CGPoint(x: s * 0.86, y: s * 0.72))
            back.addLine(to: CGPoint(x: s * 0.69, y: s * 0.72))
            strokeSolid(back)
            cg.setLineWidth(lw)
            cg.addPath(UIBezierPath(roundedRect: CGRect(x: s * 0.14, y: s * 0.27, width: s * 0.55, height: s * 0.61), cornerRadius: s * 0.10).cgPath)
            cg.strokePath()
            let cross = CGMutablePath()
            cross.move(to: CGPoint(x: s * 0.30, y: s * 0.47))
            cross.addLine(to: CGPoint(x: s * 0.53, y: s * 0.70))
            cross.move(to: CGPoint(x: s * 0.53, y: s * 0.47))
            cross.addLine(to: CGPoint(x: s * 0.30, y: s * 0.70))
            strokeSolid(cross)

        case .mergeLayers:
            let p = CGMutablePath()
            p.move(to: CGPoint(x: s * 0.18, y: s * 0.27))
            p.addLine(to: CGPoint(x: s * 0.18, y: s * 0.42))
            p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.42))
            p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.27))
            p.move(to: CGPoint(x: s * 0.50, y: s * 0.13))
            p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.33))
            p.move(to: CGPoint(x: s * 0.39, y: s * 0.24))
            p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.34))
            p.addLine(to: CGPoint(x: s * 0.61, y: s * 0.24))
            p.move(to: CGPoint(x: s * 0.18, y: s * 0.73))
            p.addLine(to: CGPoint(x: s * 0.18, y: s * 0.58))
            p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.58))
            p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.73))
            p.move(to: CGPoint(x: s * 0.50, y: s * 0.87))
            p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.67))
            p.move(to: CGPoint(x: s * 0.39, y: s * 0.76))
            p.addLine(to: CGPoint(x: s * 0.50, y: s * 0.66))
            p.addLine(to: CGPoint(x: s * 0.61, y: s * 0.76))
            strokeSolid(p)
        }
    }
}

struct MarkTool: View {
    let tool: ToolKind
    var hex:String? = nil
    @Environment(\.colorScheme) private var scheme
    @AppStorage(NightPaper.enabledKey) private var nightPaper = true
    @AppStorage(NightPaper.grayKey) private var nightPaperGray = NightPaper.defaultGray
    var body: some View {
        let _ = nightPaperGray
        if tool == .calligraphyBrush {
            let bodyColor = Color(hex: scheme == .dark ? "#DFEBFE" : "#163558")
            let inkColor: Color = {
                if let hex {
                    return Color(hex: (scheme == .dark && nightPaper) ? NightPaper.hex(hex) : hex)
                }
                return bodyColor
            }()
            CalligraphyBrushIcon(bodyColor: bodyColor, inkColor: inkColor)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(tool.title)
        } else {
            let name = tool == .fountainPen || tool == .inkFeather ? "aeroPen" : tool.rawValue
            if let hex, ["aeroPen","ballpoint","pencil","highlighter","laserPointer"].contains(name) {
            ZStack {
                Image("Tool"+name+"Body").renderingMode(.template).resizable().scaledToFit()
                    .foregroundStyle(Color(hex:scheme == .dark ? "#DFEBFE" : "#163558"))
                Image("Tool"+name+"Detail").renderingMode(.template).resizable().scaledToFit()
                    .foregroundStyle(Color(hex:(scheme == .dark && nightPaper) ? NightPaper.hex(hex) : hex))
            }.accessibilityElement(children:.ignore).accessibilityLabel(tool.title)
            } else {
                Image("Tool" + name + (scheme == .dark ? "Night" : ""))
                    .renderingMode(.original).resizable().scaledToFit().accessibilityLabel(tool.title)
            }
        }
    }
}

/// Unified pointed calligraphy brush icon matching SF Symbol `paintbrush.pointed.fill`
/// silhouette, with the handle in `bodyColor` and the pointed brush tip in active `inkColor`.
private struct CalligraphyBrushIcon: View {
    let bodyColor: Color
    let inkColor: Color

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * s, y: oy + y * s)
            }

            let bodyStroke = StrokeStyle(lineWidth: 2.1 * s, lineCap: .round, lineJoin: .round)
            let tipStroke = StrokeStyle(lineWidth: 2.15 * s, lineCap: .round, lineJoin: .round)
            let accentStroke = StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round)

            // Hollow S-curved brush head / tuft (笔头) tinted in active brush ink color
            var tip = Path()
            tip.move(to: pt(12.2, 15.6))
            tip.addCurve(to: pt(3.6, 27.6),
                         control1: pt(7.6, 17.5),
                         control2: pt(7.4, 24.4))
            tip.addCurve(to: pt(16.4, 19.8),
                         control1: pt(9.4, 28.4),
                         control2: pt(15.2, 24.8))
            tip.closeSubpath()
            ctx.fill(tip, with: .color(inkColor.opacity(0.15)))
            ctx.stroke(tip, with: .color(inkColor), style: tipStroke)

            // Inner bristle accent line (matching ToolaeroPenDetail / ToolpencilDetail wireframe language)
            var innerInk = Path()
            innerInk.move(to: pt(6.0, 25.8))
            innerInk.addCurve(to: pt(12.2, 20.4),
                              control1: pt(8.4, 24.4),
                              control2: pt(10.4, 22.6))
            ctx.stroke(innerInk, with: .color(inkColor), style: accentStroke)

            // Hollow tapered brush handle + ferrule collar (matching 2.1pt wireframe toolbar icons)
            var handle = Path()
            handle.move(to: pt(12.2, 15.6))
            handle.addCurve(to: pt(26.4, 3.8),
                            control1: pt(16.5, 11.0),
                            control2: pt(22.0, 6.4))
            handle.addQuadCurve(to: pt(28.2, 5.6), control: pt(28.1, 3.9))
            handle.addCurve(to: pt(16.4, 19.8),
                            control1: pt(25.6, 10.0),
                            control2: pt(21.0, 15.5))
            handle.closeSubpath()
            ctx.stroke(handle, with: .color(bodyColor), style: bodyStroke)

            var collar = Path()
            collar.move(to: pt(14.3, 13.6))
            collar.addLine(to: pt(18.4, 17.7))
            ctx.stroke(collar, with: .color(bodyColor), style: bodyStroke)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

extension Color {
    static func markSample(_ hex: String) -> Color {
        let ink = UIColor(hex: hex)
        return Color(uiColor: UIColor { traits in
            guard traits.userInterfaceStyle == .dark, NightPaper.isEnabled else { return ink }
            return UIColor(hex: NightPaper.hex(hex))
        })
    }
}
