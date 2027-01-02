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
        min(max(opacityOverride ?? envOpacity, 0.08), 0.96)
    }

    func body(content: Content) -> some View {
        let isCapsule = cornerRadius >= 900
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // Map `surfaceOpacity` (0.10...0.90) smoothly across the FULL visual translucency spectrum:
            //   10%-30%: `Glass.clear` with zero opaque backing (ultra-clear pure glass)
            //   30%-90%: `Glass.regular` + progressive frosted systemBackground fill up to 78% solid
            // so adjusting the Settings slider from min to max produces an unmistakable visual difference!
            let t = min(max((surfaceOpacity - 0.10) / 0.80, 0.0), 1.0)
            let baseColor = tint ?? Color(uiColor: .systemBackground)
            let backFillOpacity = t <= 0.22 ? 0.0 : pow((t - 0.22) / 0.78, 1.15) * 0.78
            let glass: Glass = t < 0.30
                ? Glass.clear.tint(baseColor.opacity(t * 0.45))
                : Glass.regular.tint(baseColor.opacity(0.16 + (t - 0.30) * 0.95))
            if isCapsule {
                content
                    .background(baseColor.opacity(backFillOpacity))
                    .clipShape(Capsule())
                    .glassEffect(interactive ? glass.interactive() : glass, in: Capsule())
            } else {
                let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                content
                    .background(baseColor.opacity(backFillOpacity))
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
        let t = min(max((surfaceOpacity - 0.10) / 0.80, 0.0), 1.0)
        let baseColor = tint ?? Color(uiColor: .systemBackground)
        return ZStack {
            shape
                .fill(.ultraThinMaterial)
                .opacity(0.22 + 0.78 * t)
            shape
                .fill(baseColor.opacity(pow(t, 1.2) * 0.76))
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

    /// Native iOS 26 interactive Liquid Glass capsule button tinted with a theme color at custom opacity
    /// (e.g. 60% theme accent for floating batch export pills), with frosted glass fallback on iOS 16–25.
    @ViewBuilder
    func themedLiquidGlassCapsule(tint: Color = .markAccent, opacity: Double = 0.60) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self
                .clipShape(Capsule())
                .glassEffect(Glass.regular.tint(tint.opacity(opacity)).interactive(), in: Capsule())
        } else {
            self
                .background(
                    ZStack {
                        Capsule().fill(.ultraThinMaterial)
                        Capsule().fill(tint.opacity(opacity))
                        Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.75)
                    }
                )
                .shadow(color: tint.opacity(0.24), radius: 12, y: 5)
        }
        #else
        self
            .background(
                ZStack {
                    Capsule().fill(.ultraThinMaterial)
                    Capsule().fill(tint.opacity(opacity))
                    Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.75)
                }
            )
            .shadow(color: tint.opacity(0.24), radius: 12, y: 5)
        #endif
    }

    /// Native system Liquid Glass modal card (pure refractive `Glass.regular` on iOS 26+ with zero opaque fill,
    /// matching system alert/dialog styling; clean ultra-thin material fallback on iOS 16–25).
    @ViewBuilder
    func systemLiquidGlassCard(cornerRadius: CGFloat = 28) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self
                .clipShape(shape)
                .glassEffect(.regular, in: shape)
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
                )
        }
        #else
        self
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
            )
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

    static func accentColor(for hex: String, isDark: Bool) -> Color {
        let base = UIColor(hex: hex)
        guard isDark else { return Color(hex: hex) }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        if base.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
            let liftedB = max(0.76, min(1.0, b + 0.34))
            let tunedS = s > 0.08 ? max(0.42, min(0.88, s * 0.85)) : 0.0
            return Color(hue: Double(h), saturation: Double(tunedS), brightness: Double(liftedB))
        }
        return Color(hex: hex)
    }

    static func contrastingTextColor(for hex: String) -> Color {
        let ui = UIColor(hex: hex)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        if !ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var w: CGFloat = 0
            if ui.getWhite(&w, alpha: &a) { r = w; g = w; b = w }
        }
        func linear(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let lum = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        return lum > 0.68 ? Color(hex: "#163558") : .white
    }

    static func blend(_ c1: UIColor, with c2: UIColor, ratio: CGFloat) -> Color {
        let t = max(0, min(1, ratio))
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 1
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 1
        if !c1.getRed(&r1, green: &g1, blue: &b1, alpha: &a1) {
            var w: CGFloat = 0; if c1.getWhite(&w, alpha: &a1) { r1 = w; g1 = w; b1 = w }
        }
        if !c2.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) {
            var w: CGFloat = 0; if c2.getWhite(&w, alpha: &a2) { r2 = w; g2 = w; b2 = w }
        }
        return Color(
            red: Double(r1 * (1 - t) + r2 * t),
            green: Double(g1 * (1 - t) + g2 * t),
            blue: Double(b1 * (1 - t) + b2 * t)
        )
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
    var hex: String? = nil
    var lineStyle: StrokeLineStyle? = nil
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var appTheme = AppTheme.shared
    @AppStorage(NightPaper.enabledKey) private var nightPaper = true
    @AppStorage(NightPaper.grayKey) private var nightPaperGray = NightPaper.defaultGray
    var body: some View {
        let _ = nightPaperGray
        let isDark = scheme == .dark
        let bodyColor = Color(hex: isDark ? "#DFEBFE" : "#163558")
        let themeAccent = AppTheme.accentColor(for: appTheme.themeHex, isDark: isDark)
        let name = (tool == .fountainPen || tool == .inkFeather) ? "aeroPen" : tool.rawValue

        if ["aeroPen", "ballpoint", "highlighter", "calligraphyBrush", "laserPointer", "pencil"].contains(name) {
            let defaultHex: String = switch name {
            case "highlighter": "#FFBC25"
            case "laserPointer": "#FF4455"
            case "pencil": "#D59B55"
            default: "#328EFA"
            }
            let rawHex = hex ?? defaultHex
            let effectiveHex = (isDark && nightPaper) ? NightPaper.hex(rawHex) : rawHex
            let metrics = InkIconMetrics(bodyColor: bodyColor, inkHex: effectiveHex, isDark: isDark)
            let resolvedStyle: StrokeLineStyle? = lineStyle ?? (name == "highlighter" ? .uniform : nil)
            Group {
                switch name {
                case "aeroPen":
                    AeroPenIcon(metrics: metrics, lineStyle: resolvedStyle)
                case "ballpoint":
                    BallpointPenIcon(metrics: metrics, lineStyle: resolvedStyle)
                case "highlighter":
                    HighlighterIcon(metrics: metrics, lineStyle: resolvedStyle ?? .uniform)
                case "calligraphyBrush":
                    CalligraphyBrushIcon(metrics: metrics, lineStyle: resolvedStyle)
                case "pencil":
                    PencilIcon(metrics: metrics, lineStyle: resolvedStyle)
                default:
                    LaserPointerIcon(metrics: metrics)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tool.title)
        } else if ["eraser", "text", "shape", "lasso", "tape", "hand"].contains(name) {
            Group {
                switch name {
                case "eraser":
                    EraserIcon(bodyColor: bodyColor, accentColor: themeAccent, isDark: isDark)
                case "text":
                    TextToolIcon(bodyColor: bodyColor, accentColor: themeAccent, isDark: isDark)
                case "shape":
                    ShapeToolIcon(bodyColor: bodyColor, accentColor: themeAccent, isDark: isDark)
                case "lasso":
                    LassoToolIcon(bodyColor: bodyColor, accentColor: themeAccent)
                case "tape":
                    TapeToolIcon(bodyColor: bodyColor, accentColor: themeAccent, isDark: isDark)
                default:
                    HandToolIcon(bodyColor: bodyColor, accentColor: themeAccent)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tool.title)
        } else {
            Image("Tool" + name + (isDark ? "Night" : ""))
                .renderingMode(.original).resizable().scaledToFit().accessibilityLabel(tool.title)
        }
    }
}

/// 自适应主题色与深浅模式的 Markable 品牌徽标（首页侧栏、欢迎横幅与设置预览共用）
struct MarkableLogoView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var appTheme = AppTheme.shared

    var body: some View {
        let isDark = scheme == .dark
        let themeHex = appTheme.themeHex
        let baseThemeUI = UIColor(hex: themeHex)
        let darkAccent = AppTheme.accentColor(for: themeHex, isDark: true)
        let darkAccentUI = UIColor(darkAccent)

        let barrelLight = isDark
            ? AppTheme.blend(UIColor(hex: "#DCE9FA"), with: darkAccentUI, ratio: 0.16)
            : AppTheme.blend(UIColor(hex: "#9EB8DA"), with: baseThemeUI, ratio: 0.16)
        let barrelDark = isDark
            ? AppTheme.blend(UIColor(hex: "#324D73"), with: darkAccentUI, ratio: 0.24)
            : AppTheme.blend(UIColor(hex: "#12396F"), with: baseThemeUI, ratio: 0.22)
        let coneColor = isDark
            ? Color(hex: "#EEF4FD")
            : AppTheme.blend(UIColor(hex: "#CBDBEB"), with: baseThemeUI, ratio: 0.08)
        let tipColor = isDark
            ? AppTheme.blend(UIColor.white, with: darkAccentUI, ratio: 0.22)
            : AppTheme.blend(UIColor(hex: "#091F3C"), with: baseThemeUI, ratio: 0.18)
        let ribbonStart = isDark ? darkAccent : Color(hex: themeHex)
        let ribbonEnd = isDark
            ? AppTheme.blend(darkAccentUI, with: UIColor.white, ratio: 0.28)
            : AppTheme.blend(baseThemeUI, with: UIColor.white, ratio: 0.20)

        Canvas { ctx, size in
            // Preserve HomeMark.svg exact viewBox (360, 260, 1440, 1550)
            let vbX: CGFloat = 360, vbY: CGFloat = 260, vbW: CGFloat = 1440, vbH: CGFloat = 1550
            let s = min(size.width / vbW, size.height / vbH)
            let ox = (size.width - vbW * s) * 0.5 - vbX * s
            let oy = (size.height - vbH * s) * 0.5 - vbY * s
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            var barrel = Path()
            barrel.move(to: pt(1320, 435))
            barrel.addLine(to: pt(1434, 321))
            barrel.addQuadCurve(to: pt(1531, 321), control: pt(1483, 280))
            barrel.addLine(to: pt(1658, 449))
            barrel.addQuadCurve(to: pt(1658, 544), control: pt(1698, 497))
            barrel.addLine(to: pt(1544, 659))
            barrel.closeSubpath()
            barrel.move(to: pt(654, 1101))
            barrel.addLine(to: pt(1258, 497))
            barrel.addLine(to: pt(1482, 721))
            barrel.addLine(to: pt(878, 1325))
            barrel.closeSubpath()

            var barrelShadow = Path()
            barrelShadow.move(to: pt(1320, 435))
            barrelShadow.addLine(to: pt(1434, 321))
            barrelShadow.addQuadCurve(to: pt(1531, 321), control: pt(1483, 280))
            barrelShadow.addLine(to: pt(1627, 417))
            barrelShadow.addLine(to: pt(1465, 580))
            barrelShadow.closeSubpath()
            barrelShadow.move(to: pt(654, 1101))
            barrelShadow.addLine(to: pt(1258, 497))
            barrelShadow.addLine(to: pt(1403, 642))
            barrelShadow.addLine(to: pt(799, 1246))
            barrelShadow.closeSubpath()

            var cone = Path()
            cone.move(to: pt(654, 1101))
            cone.addLine(to: pt(878, 1325))
            cone.addLine(to: pt(544, 1432))
            cone.closeSubpath()

            var tip = Path()
            tip.move(to: pt(593, 1286))
            tip.addLine(to: pt(691, 1384))
            tip.addLine(to: pt(544, 1432))
            tip.closeSubpath()

            var ribbon = Path()
            ribbon.move(to: pt(530, 1433))
            ribbon.addQuadCurve(to: pt(537, 1444), control: pt(546, 1429))
            ribbon.addCurve(to: pt(936, 1575), control1: pt(318, 1692), control2: pt(647, 1707))
            ribbon.addCurve(to: pt(1398, 1426), control1: pt(1110, 1496), control2: pt(1256, 1426))
            ribbon.addCurve(to: pt(1704, 1630), control1: pt(1552, 1426), control2: pt(1684, 1506))
            ribbon.addCurve(to: pt(1030, 1667), control1: pt(1571, 1454), control2: pt(1332, 1536))
            ribbon.addCurve(to: pt(441, 1695), control1: pt(757, 1788), control2: pt(539, 1804))
            ribbon.addCurve(to: pt(530, 1433), control1: pt(362, 1607), control2: pt(421, 1490))
            ribbon.closeSubpath()

            ctx.fill(barrel, with: .color(barrelLight))
            ctx.fill(barrelShadow, with: .color(barrelDark))
            ctx.fill(cone, with: .color(coneColor))
            ctx.fill(tip, with: .color(tipColor))
            if isDark {
                ctx.stroke(cone, with: .color(Color.white.opacity(0.28)),
                           style: StrokeStyle(lineWidth: 28 * s, lineJoin: .round))
            }
            ctx.fill(ribbon, with: .linearGradient(
                Gradient(colors: [ribbonStart, ribbonEnd]),
                startPoint: pt(440, 1700),
                endPoint: pt(1680, 1450)
            ))
        }
        .aspectRatio(144.0 / 155.0, contentMode: .fit)
    }
}

/// Shared color & contrast metrics for pen toolbar icons so light, dark, and pure-white inks remain sharp.
private struct InkIconMetrics {
    let bodyColor: Color
    let inkColor: Color
    let inkLuminance: Double
    let isNearWhite: Bool
    let isDark: Bool

    init(bodyColor: Color, inkHex: String, isDark: Bool) {
        self.bodyColor = bodyColor
        self.inkColor = Color(hex: inkHex)
        self.isDark = isDark
        let ui = UIColor(hex: inkHex)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        if !ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var w: CGFloat = 0
            if ui.getWhite(&w, alpha: &a) { r = w; g = w; b = w }
        }
        func linear(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let lum = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        self.inkLuminance = lum
        self.isNearWhite = min(r, g, b) > 0.78 && lum > 0.80
    }

    var bevelColor: Color { Color(hex: "#163558").opacity(isDark ? 0.14 : 0.09) }
    var collarFillColor: Color { (inkLuminance > 0.72 ? bodyColor : inkColor).opacity(inkLuminance > 0.72 ? 0.08 : 0.18) }
    var detailColor: Color { inkLuminance > 0.62 ? Color(hex: "#163558").opacity(0.92) : Color.white.opacity(0.95) }
}

/// 在笔刷图标右下方绘制 Notability 风格的当前笔刷样式指示条（均匀实线 / 压感粗细变化 / 虚线 / 点线），
/// 随当前所选墨水颜色自适应高对比描边。
private func drawBrushStyleIndicator(
    in ctx: inout GraphicsContext,
    metrics: InkIconMetrics,
    style: StrokeLineStyle?,
    ox: CGFloat,
    oy: CGFloat,
    s: CGFloat
) {
    guard let style else { return }
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
    let needsLightFrame = metrics.isNearWhite && !metrics.isDark
    let needsDarkRim = metrics.inkLuminance < 0.14 && metrics.isDark
    let contrastBacking: Color? = needsLightFrame
        ? Color(hex: "#163558").opacity(0.65)
        : (needsDarkRim ? metrics.bodyColor.opacity(0.45) : nil)

    switch style {
    case .uniform:
        var swipe = Path()
        swipe.move(to: pt(14.2, 27.6))
        swipe.addLine(to: pt(27.6, 27.6))
        if let backing = contrastBacking {
            ctx.stroke(swipe, with: .color(backing),
                       style: StrokeStyle(lineWidth: 3.6 * s, lineCap: .round))
            ctx.stroke(swipe, with: .color(metrics.inkColor),
                       style: StrokeStyle(lineWidth: 2.2 * s, lineCap: .round))
        } else {
            ctx.stroke(swipe, with: .color(metrics.inkColor.opacity(0.92)),
                       style: StrokeStyle(lineWidth: 2.9 * s, lineCap: .round))
        }

    case .variable:
        // 压感笔锋示意：左起细尖 -> 中段饱满膨胀 -> 右尾顺滑收锋
        let yBase: CGFloat = 27.5
        let x0: CGFloat = 13.8
        let x1: CGFloat = 28.0
        let samples = 20
        var top: [CGPoint] = []
        var bottom: [CGPoint] = []
        top.reserveCapacity(samples + 1)
        bottom.reserveCapacity(samples + 1)
        for i in 0...samples {
            let t = CGFloat(i) / CGFloat(samples)
            let x = x0 + (x1 - x0) * t
            let env = sin(t * .pi)
            let swell = env * (0.55 + 0.45 * (1.0 - t))
            let halfH = 0.36 + 1.55 * pow(max(0, swell), 0.85)
            top.append(pt(x, yBase - halfH))
            bottom.append(pt(x, yBase + halfH))
        }
        var ribbon = Path()
        if let first = top.first {
            ribbon.move(to: first)
            for p in top.dropFirst() { ribbon.addLine(to: p) }
            for p in bottom.reversed() { ribbon.addLine(to: p) }
            ribbon.closeSubpath()
        }
        if let backing = contrastBacking {
            ctx.stroke(ribbon, with: .color(backing),
                       style: StrokeStyle(lineWidth: 1.45 * s, lineCap: .round, lineJoin: .round))
            ctx.fill(ribbon, with: .color(metrics.inkColor))
        } else {
            ctx.fill(ribbon, with: .color(metrics.inkColor.opacity(0.94)))
        }

    case .dashed:
        // 明确拉开三段虚线间距，避免 round 线帽扩张后粘连成实线
        let segments: [(CGFloat, CGFloat)] = [(12.0, 14.5), (19.0, 21.5), (26.0, 28.5)]
        var dashes = Path()
        for (a, b) in segments {
            dashes.move(to: pt(a, 27.6))
            dashes.addLine(to: pt(b, 27.6))
        }
        if let backing = contrastBacking {
            ctx.stroke(dashes, with: .color(backing),
                       style: StrokeStyle(lineWidth: 2.95 * s, lineCap: .round))
            ctx.stroke(dashes, with: .color(metrics.inkColor),
                       style: StrokeStyle(lineWidth: 1.95 * s, lineCap: .round))
        } else {
            ctx.stroke(dashes, with: .color(metrics.inkColor.opacity(0.92)),
                       style: StrokeStyle(lineWidth: 2.15 * s, lineCap: .round))
        }

    case .dotted:
        let xs: [CGFloat] = [13.6, 18.4, 23.2, 28.0]
        for x in xs {
            let c = pt(x, 27.6)
            if let backing = contrastBacking {
                let rOut = 1.65 * s
                let rIn = 1.12 * s
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - rOut, y: c.y - rOut, width: rOut * 2, height: rOut * 2)),
                         with: .color(backing))
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - rIn, y: c.y - rIn, width: rIn * 2, height: rIn * 2)),
                         with: .color(metrics.inkColor))
            } else {
                let r = 1.32 * s
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                         with: .color(metrics.inkColor.opacity(0.92)))
            }
        }
    }
}

/// Unified pointed calligraphy brush icon in the AeroPen style: full ink-filled S-curved tuft,
/// subtle bevel on near-white ink, unbroken outer wireframe ON TOP, and luminance-adaptive ink sheen.
private struct CalligraphyBrushIcon: View {
    let metrics: InkIconMetrics
    var lineStyle: StrokeLineStyle? = nil

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

            var tip = Path()
            tip.move(to: pt(11.6, 14.4))
            tip.addCurve(to: pt(3.4, 27.8), control1: pt(6.2, 16.8), control2: pt(6.6, 24.0))
            tip.addCurve(to: pt(17.6, 20.4), control1: pt(9.8, 29.2), control2: pt(16.6, 25.4))
            tip.closeSubpath()

            var handle = Path()
            handle.move(to: pt(11.6, 14.4))
            handle.addCurve(to: pt(26.5, 3.6), control1: pt(16.0, 10.0), control2: pt(21.8, 5.6))
            handle.addQuadCurve(to: pt(28.4, 5.5), control: pt(28.3, 3.7))
            handle.addCurve(to: pt(17.6, 20.4), control1: pt(26.2, 10.2), control2: pt(21.8, 16.0))
            handle.closeSubpath()

            var ferrule = Path()
            ferrule.move(to: pt(11.6, 14.4))
            ferrule.addLine(to: pt(14.4, 11.8))
            ferrule.addLine(to: pt(20.2, 17.6))
            ferrule.addLine(to: pt(17.6, 20.4))
            ferrule.closeSubpath()

            ctx.fill(tip, with: .color(metrics.inkColor))
            if metrics.inkLuminance > 0.72 {
                var bevel = Path()
                bevel.move(to: pt(3.4, 27.8))
                bevel.addLine(to: pt(14.6, 17.4))
                bevel.addLine(to: pt(17.6, 20.4))
                bevel.addCurve(to: pt(3.4, 27.8), control1: pt(16.6, 25.4), control2: pt(9.8, 29.2))
                bevel.closeSubpath()
                ctx.fill(bevel, with: .color(metrics.bevelColor))
            }
            ctx.fill(handle, with: .color(metrics.collarFillColor))
            ctx.fill(ferrule, with: .color(metrics.inkColor.opacity(metrics.inkLuminance <= 0.72 ? 0.25 : 0.14)))

            let stroke = StrokeStyle(lineWidth: 1.98 * s, lineCap: .round, lineJoin: .round)
            ctx.stroke(tip, with: .color(metrics.bodyColor), style: stroke)
            ctx.stroke(handle, with: .color(metrics.bodyColor), style: stroke)

            var collarLine = Path()
            collarLine.move(to: pt(14.4, 11.8))
            collarLine.addLine(to: pt(20.2, 17.6))
            ctx.stroke(collarLine, with: .color(metrics.bodyColor), style: stroke)

            var inner = Path()
            inner.move(to: pt(8.2, 22.8))
            inner.addCurve(to: pt(12.2, 17.8), control1: pt(9.8, 21.3), control2: pt(11.2, 19.6))
            ctx.stroke(inner, with: .color(metrics.detailColor),
                       style: StrokeStyle(lineWidth: 1.30 * s, lineCap: .round, lineJoin: .round))
            drawBrushStyleIndicator(in: &ctx, metrics: metrics, style: lineStyle, ox: ox, oy: oy, s: s)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Fountain / AeroPen icon with solid ink-filled nib chamber, intact outer wireframe tip,
/// and luminance-adaptive slit & breather hole so pure white (`#FFFFFF`) ink stays razor-crisp on any glass surface.
private struct AeroPenIcon: View {
    let metrics: InkIconMetrics
    var lineStyle: StrokeLineStyle? = nil

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

            var nib = Path()
            nib.move(to: pt(5, 27))
            nib.addLine(to: pt(9, 14))
            nib.addLine(to: pt(18, 8))
            nib.addLine(to: pt(24, 14))
            nib.addLine(to: pt(18, 23))
            nib.closeSubpath()

            var collar = Path()
            collar.move(to: pt(17, 7))
            collar.addLine(to: pt(21, 3))
            collar.addLine(to: pt(29, 11))
            collar.addLine(to: pt(25, 15))
            collar.closeSubpath()

            ctx.fill(nib, with: .color(metrics.inkColor))
            if metrics.inkLuminance > 0.72 {
                var bevel = Path()
                bevel.move(to: pt(5, 27))
                bevel.addLine(to: pt(16, 16))
                bevel.addLine(to: pt(24, 14))
                bevel.addLine(to: pt(18, 23))
                bevel.closeSubpath()
                ctx.fill(bevel, with: .color(metrics.bevelColor))
            }
            ctx.fill(collar, with: .color(metrics.collarFillColor))

            let bodyStroke = StrokeStyle(lineWidth: 2.05 * s, lineCap: .round, lineJoin: .round)
            ctx.stroke(nib, with: .color(metrics.bodyColor), style: bodyStroke)
            ctx.stroke(collar, with: .color(metrics.bodyColor), style: bodyStroke)

            var slit = Path()
            slit.move(to: pt(6.2, 25.8))
            slit.addLine(to: pt(14.5, 17.5))
            ctx.stroke(slit, with: .color(metrics.detailColor),
                       style: StrokeStyle(lineWidth: 1.75 * s, lineCap: .round, lineJoin: .round))

            let hole = Path(ellipseIn: CGRect(
                x: ox + (16.0 - 1.8) * s,
                y: oy + (16.0 - 1.8) * s,
                width: 3.6 * s,
                height: 3.6 * s
            ))
            ctx.fill(hole, with: .color(metrics.detailColor))
            drawBrushStyleIndicator(in: &ctx, metrics: metrics, style: lineStyle, ox: ox, oy: oy, s: s)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Ballpoint pen icon in the AeroPen style: ink-filled cylindrical barrel, tapered cone,
/// pocket clip, clicker ring, and framed ball nib visible on white and dark glass.
private struct BallpointPenIcon: View {
    let metrics: InkIconMetrics
    var lineStyle: StrokeLineStyle? = nil

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

            var barrel = Path()
            barrel.move(to: pt(9.0, 17.0))
            barrel.addLine(to: pt(20.6, 5.4))
            barrel.addQuadCurve(to: pt(24.6, 5.4), control: pt(22.6, 3.4))
            barrel.addLine(to: pt(26.6, 7.4))
            barrel.addQuadCurve(to: pt(26.6, 11.4), control: pt(28.6, 9.4))
            barrel.addLine(to: pt(15.0, 23.0))
            barrel.closeSubpath()

            var cone = Path()
            cone.move(to: pt(9.0, 17.0))
            cone.addLine(to: pt(15.0, 23.0))
            cone.addLine(to: pt(7.2, 26.2))
            cone.addLine(to: pt(5.8, 24.8))
            cone.closeSubpath()

            ctx.fill(barrel, with: .color(metrics.inkColor))
            if metrics.inkLuminance > 0.72 {
                var bevel = Path()
                bevel.move(to: pt(12.0, 20.0))
                bevel.addLine(to: pt(23.6, 8.4))
                bevel.addLine(to: pt(26.6, 11.4))
                bevel.addLine(to: pt(15.0, 23.0))
                bevel.closeSubpath()
                ctx.fill(bevel, with: .color(metrics.bevelColor))
            }
            ctx.fill(cone, with: .color(metrics.collarFillColor))

            let bodyStroke = StrokeStyle(lineWidth: 2.05 * s, lineCap: .round, lineJoin: .round)
            ctx.stroke(barrel, with: .color(metrics.bodyColor), style: bodyStroke)
            ctx.stroke(cone, with: .color(metrics.bodyColor), style: bodyStroke)

            var clip = Path()
            clip.move(to: pt(26.4, 11.6))
            clip.addLine(to: pt(27.9, 13.1))
            clip.addQuadCurve(to: pt(27.9, 15.3), control: pt(29.0, 14.2))
            clip.addLine(to: pt(22.6, 20.6))
            ctx.stroke(clip, with: .color(metrics.bodyColor),
                       style: StrokeStyle(lineWidth: 1.95 * s, lineCap: .round, lineJoin: .round))

            var clickerRing = Path()
            clickerRing.move(to: pt(19.2, 7.0))
            clickerRing.addLine(to: pt(25.0, 12.8))
            ctx.stroke(clickerRing, with: .color(metrics.detailColor),
                       style: StrokeStyle(lineWidth: 1.55 * s, lineCap: .round, lineJoin: .round))

            var glint = Path()
            glint.move(to: pt(12.8, 17.0))
            glint.addLine(to: pt(17.8, 12.0))
            ctx.stroke(glint, with: .color(metrics.detailColor),
                       style: StrokeStyle(lineWidth: 1.50 * s, lineCap: .round, lineJoin: .round))

            var tip = Path()
            tip.move(to: pt(6.2, 25.8))
            tip.addLine(to: pt(3.9, 28.1))
            if metrics.isNearWhite && !metrics.isDark {
                ctx.stroke(tip, with: .color(Color(hex: "#163558").opacity(0.90)),
                           style: StrokeStyle(lineWidth: 2.55 * s, lineCap: .round))
                ctx.stroke(tip, with: .color(metrics.inkColor),
                           style: StrokeStyle(lineWidth: 1.20 * s, lineCap: .round))
            } else {
                ctx.stroke(tip, with: .color(metrics.bodyColor),
                           style: StrokeStyle(lineWidth: 2.25 * s, lineCap: .round))
                let ball = Path(ellipseIn: CGRect(x: ox + (3.9 - 1.2) * s, y: oy + (28.1 - 1.2) * s, width: 2.4 * s, height: 2.4 * s))
                ctx.fill(ball, with: .color(metrics.inkColor))
            }
            drawBrushStyleIndicator(in: &ctx, metrics: metrics, style: lineStyle, ox: ox, oy: oy, s: s)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Chunky chisel-tip highlighter icon in the AeroPen style: ink-filled barrel and chisel nib
/// with unbroken body wireframe and adaptive highlight underline.
private struct HighlighterIcon: View {
    let metrics: InkIconMetrics
    var lineStyle: StrokeLineStyle = .uniform

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

            var barrel = Path()
            barrel.move(to: pt(10.0, 14.8))
            barrel.addLine(to: pt(20.6, 4.2))
            barrel.addQuadCurve(to: pt(25.0, 4.4), control: pt(22.8, 2.2))
            barrel.addLine(to: pt(27.6, 7.0))
            barrel.addQuadCurve(to: pt(27.8, 11.4), control: pt(29.8, 9.2))
            barrel.addLine(to: pt(17.2, 22.0))
            barrel.closeSubpath()

            var collar = Path()
            collar.move(to: pt(10.0, 14.8))
            collar.addLine(to: pt(17.2, 22.0))
            collar.addLine(to: pt(14.0, 25.2))
            collar.addLine(to: pt(6.8, 18.0))
            collar.closeSubpath()

            var chisel = Path()
            chisel.move(to: pt(7.2, 18.8))
            chisel.addLine(to: pt(12.8, 24.4))
            chisel.addLine(to: pt(9.0, 26.9))
            chisel.addLine(to: pt(4.0, 26.9))
            chisel.addLine(to: pt(4.0, 25.0))
            chisel.closeSubpath()

            ctx.fill(barrel, with: .color(metrics.inkColor))
            ctx.fill(chisel, with: .color(metrics.inkColor))
            if metrics.inkLuminance > 0.72 {
                var bevelBarrel = Path()
                bevelBarrel.move(to: pt(13.6, 18.4))
                bevelBarrel.addLine(to: pt(24.8, 7.2))
                bevelBarrel.addLine(to: pt(27.8, 11.4))
                bevelBarrel.addLine(to: pt(17.2, 22.0))
                bevelBarrel.closeSubpath()
                ctx.fill(bevelBarrel, with: .color(metrics.bevelColor))

                var bevelChisel = Path()
                bevelChisel.move(to: pt(10.0, 21.6))
                bevelChisel.addLine(to: pt(12.8, 24.4))
                bevelChisel.addLine(to: pt(9.0, 26.9))
                bevelChisel.addLine(to: pt(5.5, 26.9))
                bevelChisel.closeSubpath()
                ctx.fill(bevelChisel, with: .color(metrics.bevelColor))
            }
            ctx.fill(collar, with: .color(metrics.collarFillColor))

            let bodyStroke = StrokeStyle(lineWidth: 2.05 * s, lineCap: .round, lineJoin: .round)
            ctx.stroke(barrel, with: .color(metrics.bodyColor), style: bodyStroke)
            ctx.stroke(collar, with: .color(metrics.bodyColor), style: bodyStroke)
            ctx.stroke(chisel, with: .color(metrics.bodyColor),
                       style: StrokeStyle(lineWidth: 1.95 * s, lineCap: .round, lineJoin: .round))

            var glint = Path()
            glint.move(to: pt(14.6, 14.8))
            glint.addLine(to: pt(21.2, 8.2))
            ctx.stroke(glint, with: .color(metrics.detailColor),
                       style: StrokeStyle(lineWidth: 1.45 * s, lineCap: .round))

            drawBrushStyleIndicator(in: &ctx, metrics: metrics, style: lineStyle, ox: ox, oy: oy, s: s)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Presenter laser pointer icon in the AeroPen style: ink-lit emitter head, indicator dot,
/// and three crisp radial burst rays readable on light, dark, white, and bright yellow palettes.
private struct LaserPointerIcon: View {
    let metrics: InkIconMetrics

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

            var wand = Path()
            wand.move(to: pt(3.6, 24.8))
            wand.addLine(to: pt(16.2, 12.2))
            wand.addLine(to: pt(19.8, 15.8))
            wand.addLine(to: pt(7.2, 28.4))
            wand.addQuadCurve(to: pt(3.8, 28.0), control: pt(5.1, 29.6))
            wand.addQuadCurve(to: pt(3.6, 24.8), control: pt(2.4, 26.5))
            wand.closeSubpath()

            var lowerGrip = Path()
            lowerGrip.move(to: pt(3.6, 24.8))
            lowerGrip.addLine(to: pt(12.8, 15.6))
            lowerGrip.addLine(to: pt(16.4, 19.2))
            lowerGrip.addLine(to: pt(7.2, 28.4))
            lowerGrip.closeSubpath()

            var emitterHead = Path()
            emitterHead.move(to: pt(12.8, 15.6))
            emitterHead.addLine(to: pt(16.2, 12.2))
            emitterHead.addLine(to: pt(19.8, 15.8))
            emitterHead.addLine(to: pt(16.4, 19.2))
            emitterHead.closeSubpath()

            ctx.fill(lowerGrip, with: .color(metrics.collarFillColor))
            ctx.fill(emitterHead, with: .color(metrics.inkColor))
            if metrics.inkLuminance > 0.72 {
                var bevel = Path()
                bevel.move(to: pt(14.6, 17.4))
                bevel.addLine(to: pt(18.0, 14.0))
                bevel.addLine(to: pt(19.8, 15.8))
                bevel.addLine(to: pt(16.4, 19.2))
                bevel.closeSubpath()
                ctx.fill(bevel, with: .color(metrics.bevelColor))
            }

            let bodyStroke = StrokeStyle(lineWidth: 2.05 * s, lineCap: .round, lineJoin: .round)
            ctx.stroke(wand, with: .color(metrics.bodyColor), style: bodyStroke)

            var collar = Path()
            collar.move(to: pt(12.8, 15.6))
            collar.addLine(to: pt(16.4, 19.2))
            ctx.stroke(collar, with: .color(metrics.bodyColor), style: bodyStroke)

            let rDot = 1.4 * s
            let dotCenter = pt(9.8, 22.0)
            if metrics.isNearWhite && !metrics.isDark {
                let outer = Path(ellipseIn: CGRect(x: dotCenter.x - rDot * 1.25, y: dotCenter.y - rDot * 1.25, width: rDot * 2.5, height: rDot * 2.5))
                let inner = Path(ellipseIn: CGRect(x: dotCenter.x - rDot * 0.65, y: dotCenter.y - rDot * 0.65, width: rDot * 1.3, height: rDot * 1.3))
                ctx.fill(outer, with: .color(Color(hex: "#163558").opacity(0.85)))
                ctx.fill(inner, with: .color(metrics.inkColor))
            } else {
                let dot = Path(ellipseIn: CGRect(x: dotCenter.x - rDot, y: dotCenter.y - rDot, width: rDot * 2.0, height: rDot * 2.0))
                ctx.fill(dot, with: .color(metrics.inkColor))
            }

            var rays = Path()
            rays.move(to: pt(22.1, 9.9)); rays.addLine(to: pt(27.0, 5.0))
            rays.move(to: pt(18.0, 7.6)); rays.addLine(to: pt(18.0, 3.5))
            rays.move(to: pt(24.4, 14.0)); rays.addLine(to: pt(28.5, 14.0))

            let orbCenter = pt(19.8, 12.2)
            if metrics.isNearWhite && !metrics.isDark {
                let frameColor = Color(hex: "#163558").opacity(0.78)
                let orbOuter = Path(ellipseIn: CGRect(x: orbCenter.x - 2.05 * s, y: orbCenter.y - 2.05 * s, width: 4.1 * s, height: 4.1 * s))
                let orbInner = Path(ellipseIn: CGRect(x: orbCenter.x - 1.15 * s, y: orbCenter.y - 1.15 * s, width: 2.3 * s, height: 2.3 * s))
                ctx.stroke(rays, with: .color(frameColor), style: StrokeStyle(lineWidth: 2.95 * s, lineCap: .round))
                ctx.fill(orbOuter, with: .color(frameColor))
                ctx.stroke(rays, with: .color(metrics.inkColor), style: StrokeStyle(lineWidth: 1.45 * s, lineCap: .round))
                ctx.fill(orbInner, with: .color(metrics.inkColor))
            } else if metrics.inkLuminance < 0.14 && metrics.isDark {
                let rimColor = metrics.bodyColor.opacity(0.55)
                let orbOuter = Path(ellipseIn: CGRect(x: orbCenter.x - 2.1 * s, y: orbCenter.y - 2.1 * s, width: 4.2 * s, height: 4.2 * s))
                let orbInner = Path(ellipseIn: CGRect(x: orbCenter.x - 1.3 * s, y: orbCenter.y - 1.3 * s, width: 2.6 * s, height: 2.6 * s))
                ctx.stroke(rays, with: .color(rimColor), style: StrokeStyle(lineWidth: 3.2 * s, lineCap: .round))
                ctx.fill(orbOuter, with: .color(rimColor))
                ctx.stroke(rays, with: .color(metrics.inkColor), style: StrokeStyle(lineWidth: 1.8 * s, lineCap: .round))
                ctx.fill(orbInner, with: .color(metrics.inkColor))
            } else {
                let auraColor: Color = (!metrics.isDark && metrics.inkLuminance > 0.70)
                    ? Color(hex: "#163558").opacity(0.18)
                    : metrics.inkColor.opacity(0.28)
                ctx.stroke(rays, with: .color(auraColor), style: StrokeStyle(lineWidth: 3.5 * s, lineCap: .round))
                ctx.stroke(rays, with: .color(metrics.inkColor), style: StrokeStyle(lineWidth: 2.05 * s, lineCap: .round))
                let orb = Path(ellipseIn: CGRect(x: orbCenter.x - 2.0 * s, y: orbCenter.y - 2.0 * s, width: 4.0 * s, height: 4.0 * s))
                ctx.fill(orb, with: .color(metrics.inkColor))
                let coreColor = metrics.inkLuminance < 0.15 ? Color(hex: "#DFEBFE").opacity(0.90) : Color.white.opacity(0.95)
                let core = Path(ellipseIn: CGRect(x: orbCenter.x - 0.85 * s, y: orbCenter.y - 0.85 * s, width: 1.7 * s, height: 1.7 * s))
                ctx.fill(core, with: .color(coreColor))
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Wooden graphite pencil icon in the AeroPen style: ink-filled barrel and sharpened lead tip,
/// unbroken body wireframe ON TOP, subtle bevel on white ink, and adaptive hexagonal center ridge.
private struct PencilIcon: View {
    let metrics: InkIconMetrics
    var lineStyle: StrokeLineStyle? = nil

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

            var cone = Path()
            cone.move(to: pt(4.0, 28.0))
            cone.addLine(to: pt(7.5, 18.0))
            cone.addLine(to: pt(14.0, 24.5))
            cone.closeSubpath()

            var lead = Path()
            lead.move(to: pt(4.0, 28.0))
            lead.addLine(to: pt(6.2, 21.8))
            lead.addLine(to: pt(10.2, 25.8))
            lead.closeSubpath()

            var barrel = Path()
            barrel.move(to: pt(7.5, 18.0))
            barrel.addLine(to: pt(18.8, 6.7))
            barrel.addLine(to: pt(25.3, 13.2))
            barrel.addLine(to: pt(14.0, 24.5))
            barrel.closeSubpath()

            var eraser = Path()
            eraser.move(to: pt(18.8, 6.7))
            eraser.addLine(to: pt(21.4, 4.1))
            eraser.addQuadCurve(to: pt(24.9, 4.2), control: pt(23.1, 2.4))
            eraser.addLine(to: pt(27.8, 7.1))
            eraser.addQuadCurve(to: pt(27.9, 10.6), control: pt(29.6, 8.9))
            eraser.addLine(to: pt(25.3, 13.2))
            eraser.closeSubpath()

            ctx.fill(barrel, with: .color(metrics.inkColor))
            ctx.fill(cone, with: .color(metrics.collarFillColor))
            ctx.fill(lead, with: .color(metrics.inkColor))
            if metrics.inkLuminance > 0.72 {
                var bevel = Path()
                bevel.move(to: pt(10.8, 21.2))
                bevel.addLine(to: pt(22.0, 10.0))
                bevel.addLine(to: pt(25.3, 13.2))
                bevel.addLine(to: pt(14.0, 24.5))
                bevel.closeSubpath()
                ctx.fill(bevel, with: .color(metrics.bevelColor))
            }
            ctx.fill(eraser, with: .color(metrics.collarFillColor))

            let bodyStroke = StrokeStyle(lineWidth: 2.05 * s, lineCap: .round, lineJoin: .round)
            ctx.stroke(barrel, with: .color(metrics.bodyColor), style: bodyStroke)
            ctx.stroke(cone, with: .color(metrics.bodyColor), style: bodyStroke)
            ctx.stroke(eraser, with: .color(metrics.bodyColor), style: bodyStroke)

            var ferrule = Path()
            ferrule.move(to: pt(20.6, 4.9))
            ferrule.addLine(to: pt(27.1, 11.4))
            ctx.stroke(ferrule, with: .color(metrics.bodyColor),
                       style: StrokeStyle(lineWidth: 1.85 * s, lineCap: .round))

            var ridge = Path()
            ridge.move(to: pt(11.6, 19.8))
            ridge.addLine(to: pt(18.8, 12.6))
            ctx.stroke(ridge, with: .color(metrics.detailColor),
                       style: StrokeStyle(lineWidth: 1.45 * s, lineCap: .round))

            if metrics.isNearWhite && !metrics.isDark {
                var leadEdge = Path()
                leadEdge.move(to: pt(6.2, 21.8))
                leadEdge.addLine(to: pt(10.2, 25.8))
                ctx.stroke(leadEdge, with: .color(Color(hex: "#163558").opacity(0.75)),
                           style: StrokeStyle(lineWidth: 1.35 * s, lineCap: .round))
            } else if metrics.inkLuminance < 0.14 && metrics.isDark {
                var leadEdge = Path()
                leadEdge.move(to: pt(6.2, 21.8))
                leadEdge.addLine(to: pt(10.2, 25.8))
                ctx.stroke(leadEdge, with: .color(metrics.bodyColor.opacity(0.55)),
                           style: StrokeStyle(lineWidth: 1.35 * s, lineCap: .round))
            }
            drawBrushStyleIndicator(in: &ctx, metrics: metrics, style: lineStyle, ox: ox, oy: oy, s: s)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 橡皮擦工具图标（珊瑚粉橡皮头 + 主题色胶套衬底 + 底部擦除短线）
private struct EraserIcon: View {
    let bodyColor: Color
    let accentColor: Color
    let isDark: Bool

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            let center = pt(15.6, 14.9)
            var transform = CGAffineTransform(translationX: center.x, y: center.y)
            transform = transform.rotated(by: -.pi / 4.0)

            let bodyRect = CGRect(x: -10.8 * s, y: -6.5 * s, width: 21.6 * s, height: 13.0 * s)
            let outerPath = Path(roundedRect: bodyRect, cornerRadius: 3.1 * s)
                .applying(transform)

            ctx.drawLayer { inner in
                inner.clip(to: outerPath)
                let topRubber = Path(CGRect(x: -0.2 * s, y: -8.0 * s, width: 13.0 * s, height: 16.0 * s))
                    .applying(transform)
                let sleeve = Path(CGRect(x: -12.8 * s, y: -8.0 * s, width: 12.6 * s, height: 16.0 * s))
                    .applying(transform)
                inner.fill(topRubber, with: .color(Color(hex: "#FF6482").opacity(isDark ? 0.36 : 0.28)))
                inner.fill(sleeve, with: .color(accentColor.opacity(isDark ? 0.20 : 0.14)))
            }

            var divider = Path()
            divider.move(to: CGPoint(x: -0.2 * s, y: -6.4 * s))
            divider.addLine(to: CGPoint(x: -0.2 * s, y: 6.4 * s))
            ctx.stroke(divider.applying(transform), with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 1.95 * s, lineCap: .round, lineJoin: .round))

            var sheen = Path()
            sheen.move(to: CGPoint(x: 2.2 * s, y: -4.1 * s))
            sheen.addLine(to: CGPoint(x: 7.4 * s, y: -4.1 * s))
            ctx.stroke(sheen.applying(transform), with: .color(Color.white.opacity(isDark ? 0.32 : 0.55)),
                       style: StrokeStyle(lineWidth: 1.25 * s, lineCap: .round))

            ctx.stroke(outerPath, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.05 * s, lineCap: .round, lineJoin: .round))

            var eraseMark = Path()
            eraseMark.move(to: pt(15.6, 27.6))
            eraseMark.addLine(to: pt(28.2, 27.6))
            ctx.stroke(eraseMark, with: .color(bodyColor.opacity(0.48)),
                       style: StrokeStyle(lineWidth: 1.95 * s, lineCap: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 文本框工具图标（圆角边框 + 主题色衬线字母 T）
private struct TextToolIcon: View {
    let bodyColor: Color
    let accentColor: Color
    let isDark: Bool

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            let box = Path(roundedRect: CGRect(x: ox + 4.6 * s, y: oy + 4.6 * s, width: 22.8 * s, height: 22.8 * s),
                           cornerRadius: 4.5 * s)
            ctx.fill(box, with: .color(accentColor.opacity(isDark ? 0.14 : 0.10)))
            ctx.stroke(box, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round))

            var glyph = Path()
            glyph.move(to: pt(10.2, 12.2))
            glyph.addLine(to: pt(10.2, 10.4))
            glyph.addLine(to: pt(21.8, 10.4))
            glyph.addLine(to: pt(21.8, 12.2))
            glyph.move(to: pt(16.0, 10.4))
            glyph.addLine(to: pt(16.0, 22.0))
            glyph.move(to: pt(13.2, 22.0))
            glyph.addLine(to: pt(18.8, 22.0))
            ctx.stroke(glyph, with: .color(accentColor),
                       style: StrokeStyle(lineWidth: 2.1 * s, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 形状工具图标（前圆后方叠加 + 主题色填充 + 间隙切割）
private struct ShapeToolIcon: View {
    let bodyColor: Color
    let accentColor: Color
    let isDark: Bool

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            let sqPath = Path(roundedRect: CGRect(x: ox + 4.4 * s, y: oy + 4.4 * s, width: 14.2 * s, height: 14.2 * s),
                              cornerRadius: 3.6 * s)
            let circleCenter = pt(20.0, 20.0)

            ctx.drawLayer { inner in
                inner.fill(sqPath, with: .color(accentColor.opacity(isDark ? 0.18 : 0.13)))
                inner.stroke(sqPath, with: .color(bodyColor),
                             style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round))
                let halo = Path(ellipseIn: CGRect(x: circleCenter.x - 9.0 * s, y: circleCenter.y - 9.0 * s, width: 18.0 * s, height: 18.0 * s))
                inner.blendMode = .destinationOut
                inner.fill(halo, with: .color(.black))
            }

            let circlePath = Path(ellipseIn: CGRect(x: circleCenter.x - 7.6 * s, y: circleCenter.y - 7.6 * s, width: 15.2 * s, height: 15.2 * s))
            ctx.fill(circlePath, with: .color(accentColor.opacity(isDark ? 0.30 : 0.22)))
            ctx.stroke(circlePath, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 套索工具图标（保持原虚线套索轮廓，内圈绳结线跟随主题色切换）
private struct LassoToolIcon: View {
    let bodyColor: Color
    let accentColor: Color

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            var outerLoop = Path()
            outerLoop.move(to: pt(12, 23))
            outerLoop.addCurve(to: pt(15, 5), control1: pt(-3, 21), control2: pt(3, 6))
            outerLoop.addCurve(to: pt(19, 23), control1: pt(30, 3), control2: pt(34, 20))
            ctx.stroke(outerLoop, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.1 * s, lineCap: .round, lineJoin: .round,
                                          dash: [3.0 * s, 3.0 * s]))

            var knotCord = Path()
            knotCord.move(to: pt(13, 23))
            knotCord.addCurve(to: pt(17, 23), control1: pt(10, 17), control2: pt(19, 17))
            knotCord.addCurve(to: pt(7, 27), control1: pt(16, 27), control2: pt(10, 29))
            ctx.stroke(knotCord, with: .color(accentColor),
                       style: StrokeStyle(lineWidth: 2.4 * s, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 胶带工具图标（保持原胶带座外框，内部滚芯圆环与拉出条带跟随主题色切换）
struct TapeToolIcon: View {
    let bodyColor: Color
    let accentColor: Color
    let isDark: Bool

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            let coreCenter = pt(13, 15)
            let coreDisk = Path(ellipseIn: CGRect(x: coreCenter.x - 4.0 * s, y: coreCenter.y - 4.0 * s,
                                                  width: 8.0 * s, height: 8.0 * s))
            ctx.fill(coreDisk, with: .color(accentColor.opacity(isDark ? 0.16 : 0.11)))

            // Match Tooltape.svg arc M13 25 A10 10 0 1 1 22 19 -> L29 19 L27 22 L29 25 Z
            let dispenser = UIBezierPath()
            dispenser.move(to: pt(13, 25))
            dispenser.addArc(withCenter: pt(12.834, 15.001), radius: 10.0 * s,
                             startAngle: 1.5542, endAngle: 0.4114, clockwise: true)
            dispenser.addLine(to: pt(29, 19))
            dispenser.addLine(to: pt(27, 22))
            dispenser.addLine(to: pt(29, 25))
            dispenser.close()
            ctx.stroke(Path(dispenser.cgPath), with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.1 * s, lineCap: .round, lineJoin: .round))

            ctx.stroke(coreDisk, with: .color(accentColor),
                       style: StrokeStyle(lineWidth: 2.4 * s, lineCap: .round, lineJoin: .round))

            var strip = Path()
            strip.move(to: pt(17, 19))
            strip.addLine(to: pt(22, 19))
            ctx.stroke(strip, with: .color(accentColor),
                       style: StrokeStyle(lineWidth: 2.4 * s, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 手型浏览工具图标（保持原五指轮廓，掌心弧线跟随主题色切换）
private struct HandToolIcon: View {
    let bodyColor: Color
    let accentColor: Color

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            var hand = Path()
            hand.move(to: pt(10, 17))
            hand.addLine(to: pt(10, 8))
            hand.addQuadCurve(to: pt(14, 8), control: pt(12, 4))
            hand.addLine(to: pt(14, 14))
            hand.addLine(to: pt(14, 5))
            hand.addQuadCurve(to: pt(18, 5), control: pt(16, 1))
            hand.addLine(to: pt(18, 14))
            hand.addLine(to: pt(18, 7))
            hand.addQuadCurve(to: pt(22, 7), control: pt(20, 3))
            hand.addLine(to: pt(22, 16))
            hand.addLine(to: pt(22, 11))
            hand.addQuadCurve(to: pt(26, 12), control: pt(26, 7))
            hand.addLine(to: pt(26, 21))
            hand.addQuadCurve(to: pt(18, 29), control: pt(26, 29))
            hand.addLine(to: pt(15, 29))
            hand.addQuadCurve(to: pt(8, 23), control: pt(11, 29))
            hand.addLine(to: pt(4, 16))
            hand.addQuadCurve(to: pt(10, 17), control: pt(5, 12))
            hand.closeSubpath()
            ctx.stroke(hand, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.1 * s, lineCap: .round, lineJoin: .round))

            var palmArc = Path()
            palmArc.move(to: pt(13, 20))
            palmArc.addQuadCurve(to: pt(19, 24), control: pt(18, 19))
            ctx.stroke(palmArc, with: .color(accentColor),
                       style: StrokeStyle(lineWidth: 2.4 * s, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 工具栏麦克风图标（支持录音中红色状态与跟随主题色衬底的 AeroPen 线条样式）
struct ToolbarMicIcon: View {
    var isRecording: Bool = false
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var appTheme = AppTheme.shared

    var body: some View {
        let isDark = scheme == .dark
        let themeAccent = AppTheme.accentColor(for: appTheme.themeHex, isDark: isDark)
        let bodyColor = isRecording ? Color.red : Color(hex: isDark ? "#DFEBFE" : "#163558")
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            let pillPath = Path(roundedRect: CGRect(x: ox + 11.6 * s, y: oy + 3.8 * s, width: 8.8 * s, height: 14.0 * s),
                                cornerRadius: 4.4 * s)
            let pillFill = isRecording
                ? Color.red.opacity(0.28)
                : themeAccent.opacity(isDark ? 0.24 : 0.16)
            ctx.fill(pillPath, with: .color(pillFill))

            if isRecording {
                let dot = Path(ellipseIn: CGRect(x: ox + 14.0 * s, y: oy + 8.8 * s, width: 4.0 * s, height: 4.0 * s))
                ctx.fill(dot, with: .color(Color.red))
            } else {
                var grille = Path()
                grille.move(to: pt(14.2, 8.8))
                grille.addLine(to: pt(17.8, 8.8))
                grille.move(to: pt(14.2, 11.6))
                grille.addLine(to: pt(17.8, 11.6))
                ctx.stroke(grille, with: .color(bodyColor.opacity(0.45)),
                           style: StrokeStyle(lineWidth: 1.4 * s, lineCap: .round))
            }

            ctx.stroke(pillPath, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round))

            let cradleBezier = UIBezierPath(arcCenter: pt(16.0, 13.4), radius: 8.2 * s,
                                            startAngle: 0, endAngle: .pi, clockwise: true)
            let cradlePath = Path(cradleBezier.cgPath)
            ctx.stroke(cradlePath, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round))

            var stand = Path()
            stand.move(to: pt(16.0, 21.6))
            stand.addLine(to: pt(16.0, 27.6))
            stand.move(to: pt(11.4, 27.6))
            stand.addLine(to: pt(20.6, 27.6))
            ctx.stroke(stand, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 工具栏搜索图标（光学镜面 + 反光弧 + 主题色镜片高光与领环粗手柄）
struct ToolbarSearchIcon: View {
    var isActive: Bool = false
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var appTheme = AppTheme.shared

    var body: some View {
        let isDark = scheme == .dark
        let themeAccent = AppTheme.accentColor(for: appTheme.themeHex, isDark: isDark)
        let bodyColor = isActive ? themeAccent : Color(hex: isDark ? "#DFEBFE" : "#163558")
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 32.0
            let ox = (size.width - 32.0 * s) * 0.5
            let oy = (size.height - 32.0 * s) * 0.5
            let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }

            let lensCenter = pt(13.6, 13.6)
            let lensPath = Path(ellipseIn: CGRect(x: lensCenter.x - 8.4 * s, y: lensCenter.y - 8.4 * s,
                                                  width: 16.8 * s, height: 16.8 * s))
            let lensTint = themeAccent
                .opacity(isDark ? (isActive ? 0.26 : 0.16) : (isActive ? 0.18 : 0.11))
            ctx.fill(lensPath, with: .color(lensTint))

            let sheenBezier = UIBezierPath(arcCenter: lensCenter, radius: 5.2 * s,
                                           startAngle: 1.12 * .pi, endAngle: 1.46 * .pi, clockwise: true)
            ctx.stroke(Path(sheenBezier.cgPath), with: .color(Color.white.opacity(isDark ? 0.35 : 0.72)),
                       style: StrokeStyle(lineWidth: 1.4 * s, lineCap: .round))

            ctx.stroke(lensPath, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.0 * s, lineCap: .round, lineJoin: .round))

            var neck = Path()
            neck.move(to: pt(19.6, 19.6))
            neck.addLine(to: pt(22.0, 22.0))
            ctx.stroke(neck, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 2.1 * s, lineCap: .round))

            var grip = Path()
            grip.move(to: pt(22.2, 22.2))
            grip.addLine(to: pt(27.2, 27.2))
            ctx.stroke(grip, with: .color(bodyColor),
                       style: StrokeStyle(lineWidth: 3.4 * s, lineCap: .round))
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
