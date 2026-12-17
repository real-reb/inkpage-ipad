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
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                glassBackground(in: shape)
            }
    }

    @ViewBuilder
    private func glassBackground(in shape: RoundedRectangle) -> some View {
        #if swift(>=6.2)
        if #available(iOS 26.0, *) {
            shape
                .fill(.clear)
                .glassEffect(
                    interactive ? .clear.interactive() : .clear,
                    in: shape
                )
                .opacity(min(1.0, surfaceOpacity * 1.45))
                .overlay {
                    if let tint {
                        shape.fill(tint.opacity(0.10 * surfaceOpacity))
                    }
                }
        } else {
            fallbackBackground(in: shape)
        }
        #else
        fallbackBackground(in: shape)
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
