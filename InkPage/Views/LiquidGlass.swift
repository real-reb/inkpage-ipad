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

extension Color {
    static let markAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red:0.41,green:0.76,blue:1,alpha:1)
            : UIColor(red:0.05,green:0.34,blue:0.69,alpha:1)
    })
    static let markButton = Color(red:0.06,green:0.34,blue:0.68)
}

struct MarkTool: View {
    let tool: ToolKind
    var hex:String? = nil
    @Environment(\.colorScheme) private var scheme
    @AppStorage(NightPaper.enabledKey) private var nightPaper = true
    @AppStorage(NightPaper.grayKey) private var nightPaperGray = NightPaper.defaultGray
    var body: some View {
        let _ = nightPaperGray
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

extension Color {
    static func markSample(_ hex: String) -> Color {
        let ink = UIColor(hex: hex)
        return Color(uiColor: UIColor { traits in
            guard traits.userInterfaceStyle == .dark, NightPaper.isEnabled else { return ink }
            return UIColor(hex: NightPaper.hex(hex))
        })
    }
}
