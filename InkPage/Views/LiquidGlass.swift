import SwiftUI

/// Liquid Glass surface (iOS 26/27 design language).
/// On iOS 26/27 with a new enough SDK this uses the real `glassEffect`
/// (.clear variant for the extra transparency Lou asked for; on iOS 27 it
/// also follows the system Liquid Glass slider automatically);
/// on older systems it falls back to a hand-tuned glass material with
/// specular edge highlight, so the look stays consistent everywhere.
struct LiquidGlassModifier: ViewModifier {
    var cornerRadius: CGFloat = 24
    var interactive: Bool = false
    var tint: Color? = nil

    func body(content: Content) -> some View {
        #if swift(>=6.2)
        if #available(iOS 26.0, *) {
            return AnyView(
                content.glassEffect(
                    interactive ? .clear.interactive() : .clear,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
            )
        }
        #endif
        return AnyView(fallback(content))
    }

    private func fallback(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .background {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay {
                        // Specular sheen sweeping from top-left.
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.16),
                                    Color.white.opacity(0.03),
                                    Color.clear,
                                    Color.white.opacity(0.06)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
                    .overlay {
                        if let tint {
                            shape.fill(tint.opacity(0.16))
                        }
                    }
                    .overlay {
                        // Bright rim light, strongest along the top edge.
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.55),
                                    Color.white.opacity(0.15),
                                    Color.white.opacity(0.30)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                    }
                    .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
                    .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            }
    }
}

extension View {
    /// Floating Liquid Glass panel (toolbox, selection bar, page pill…).
    func liquidGlass(cornerRadius: CGFloat = 24,
                     interactive: Bool = false,
                     tint: Color? = nil) -> some View {
        modifier(LiquidGlassModifier(cornerRadius: cornerRadius,
                                     interactive: interactive,
                                     tint: tint))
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
