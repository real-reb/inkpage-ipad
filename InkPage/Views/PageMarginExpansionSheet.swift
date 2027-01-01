import PDFKit
import SwiftUI
import UIKit

/// Visual per-page / all-pages margin expansion sheet ("页面留白 / 拓展页面")
/// accessible from the editor `…` menu.
struct PageMarginExpansionSheet: View {
    @ObservedObject var viewModel: EditorViewModel
    let targetPage: Int
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appTheme = AppTheme.shared

    @State private var leftPercent: Double = 0
    @State private var rightPercent: Double = 35
    @State private var topPercent: Double = 0
    @State private var bottomPercent: Double = 0
    @State private var applyToAllPages: Bool = false
    @State private var usePageTemplate: Bool = true
    @State private var pagePreview: UIImage?
    @State private var basePageSize: CGSize = CGSize(width: 595, height: 842)
    @State private var isApplying: Bool = false

    private var hasAnyMargin: Bool {
        leftPercent >= 1 || rightPercent >= 1 || topPercent >= 1 || bottomPercent >= 1
    }

    private var expandedSize: CGSize {
        let l = (basePageSize.width * CGFloat(leftPercent / 100.0)).rounded()
        let r = (basePageSize.width * CGFloat(rightPercent / 100.0)).rounded()
        let t = (basePageSize.height * CGFloat(topPercent / 100.0)).rounded()
        let b = (basePageSize.height * CGFloat(bottomPercent / 100.0)).rounded()
        return CGSize(width: basePageSize.width + l + r, height: basePageSize.height + t + b)
    }

    var body: some View {
        let _ = appTheme.themeHex
        return NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    previewStage
                    presetBar
                    slidersCard
                    optionsCard
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("页面留白（拓展页面）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("取消")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        applyExpansion()
                    } label: {
                        if isApplying {
                            ProgressView()
                        } else {
                            Text("应用")
                                .fontWeight(.semibold)
                        }
                    }
                    .prominentGlassToolbarButton(tint: Color.markButton)
                    .disabled(!hasAnyMargin || isApplying)
                }
            }
        }
        .tint(Color.markAccent)
        .onAppear(perform: loadPagePreview)
        .appLocaleScope()
    }

    // MARK: - Visual Drafting Preview

    private var previewStage: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                let maxW = max(80, geo.size.width - 28)
                let maxH = max(80, geo.size.height - 24)
                let totalW = max(1, expandedSize.width)
                let totalH = max(1, expandedSize.height)
                let scale = min(maxW / totalW, maxH / totalH)
                let drawTotalW = totalW * scale
                let drawTotalH = totalH * scale
                let origW = basePageSize.width * scale
                let origH = basePageSize.height * scale
                let leftW = (basePageSize.width * CGFloat(leftPercent / 100.0)).rounded() * scale
                let topH = (basePageSize.height * CGFloat(topPercent / 100.0)).rounded() * scale

                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemFill))

                    // Expanded canvas outer sheet
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(Color(uiColor: .systemBackground).opacity(0.92))
                            .overlay {
                                if usePageTemplate {
                                    marginGridOverlay
                                }
                            }
                            .shadow(color: .black.opacity(0.16), radius: 8, y: 3)

                        // Original page content anchored at (leftW, topH)
                        ZStack {
                            if let img = pagePreview {
                                Image(uiImage: img)
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: origW, height: origH)
                            } else {
                                Rectangle()
                                    .fill(Color.white)
                                    .frame(width: origW, height: origH)
                            }
                            Rectangle()
                                .strokeBorder(
                                    Color.markAccent.opacity(0.85),
                                    style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])
                                )
                                .frame(width: origW, height: origH)
                        }
                        .offset(x: leftW, y: topH)
                    }
                    .frame(width: drawTotalW, height: drawTotalH)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .frame(height: 210)

            HStack {
                Text(L10nFormat("第 %d / %d 页", targetPage + 1, max(1, viewModel.pageCount)))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(basePageSize.width.rounded()))×\(Int(basePageSize.height.rounded())) → \(Int(expandedSize.width.rounded()))×\(Int(expandedSize.height.rounded())) pt")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
        }
    }

    private var marginGridOverlay: some View {
        Canvas { ctx, size in
            let step: CGFloat = 10
            var path = Path()
            var x: CGFloat = step
            while x < size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = step
            while y < size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            ctx.stroke(path, with: .color(Color.secondary.opacity(0.16)), lineWidth: 0.5)
        }
    }

    // MARK: - Quick Presets

    private var presetBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                presetChip("左侧拓展", systemImage: "arrow.left.to.line") {
                    setMargins(l: 40, r: 0, t: 0, b: 0)
                }
                presetChip("右侧拓展", systemImage: "arrow.right.to.line") {
                    setMargins(l: 0, r: 40, t: 0, b: 0)
                }
                presetChip("两侧拓展", systemImage: "arrow.left.and.right") {
                    setMargins(l: 35, r: 35, t: 0, b: 0)
                }
                presetChip("上下拓展", systemImage: "arrow.up.and.down") {
                    setMargins(l: 0, r: 0, t: 25, b: 25)
                }
                presetChip("四周留白", systemImage: "arrow.up.left.and.arrow.down.right") {
                    setMargins(l: 25, r: 25, t: 20, b: 20)
                }
                presetChip("重置", systemImage: "arrow.counterclockwise") {
                    setMargins(l: 0, r: 0, t: 0, b: 0)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func presetChip(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                action()
            }
        } label: {
            Label(LocalizedStringKey(title), systemImage: systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func setMargins(l: Double, r: Double, t: Double, b: Double) {
        leftPercent = l
        rightPercent = r
        topPercent = t
        bottomPercent = b
    }

    // MARK: - Fine Margin Sliders

    private var slidersCard: some View {
        VStack(spacing: 0) {
            marginSliderRow(title: "左侧留白", value: $leftPercent)
            Divider().padding(.leading, 16)
            marginSliderRow(title: "右侧留白", value: $rightPercent)
            Divider().padding(.leading, 16)
            marginSliderRow(title: "顶部留白", value: $topPercent)
            Divider().padding(.leading, 16)
            marginSliderRow(title: "底部留白", value: $bottomPercent)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func marginSliderRow(title: String, value: Binding<Double>) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(LocalizedStringKey(title))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(Int(value.wrappedValue.rounded()))%")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(value.wrappedValue > 0 ? Color.markAccent : .secondary)
            }
            Slider(value: value, in: 0...120, step: 5)
                .tint(Color.markAccent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Scope & Background Options

    private var optionsCard: some View {
        VStack(spacing: 0) {
            Toggle(isOn: $usePageTemplate) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("留白区域套用纸张样式")
                        .font(.subheadline.weight(.medium))
                    Text("在拓展的空白区域延续当前页面的背景色与底纹模板")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Color.markAccent)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if viewModel.pageCount > 1 {
                Divider().padding(.leading, 16)
                Toggle(isOn: $applyToAllPages) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("应用至所有页面")
                            .font(.subheadline.weight(.medium))
                        Text(applyToAllPages
                             ? L10nFormat("将按比例拓展全部 %d 页，并自动保持所有已有笔迹与批注位置不变", viewModel.pageCount)
                             : L10nFormat("仅拓展当前第 %d 页，并自动保持本页笔迹与批注位置不变", targetPage + 1))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(Color.markAccent)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Preview & Commit

    private func loadPagePreview() {
        guard let doc = viewModel.document,
              targetPage >= 0, targetPage < doc.pageCount,
              let page = doc.page(at: targetPage) else { return }
        let bounds = page.bounds(for: .cropBox)
        if bounds.width > 10 && bounds.height > 10 {
            basePageSize = bounds.size
        }
        let inkContent = viewModel.ink.content(for: targetPage)
        let layers = viewModel.ink.layers
        let paperStyle = viewModel.ink.effectivePaperStyle(for: targetPage)
        DispatchQueue.global(qos: .userInitiated).async {
            let maxSide: CGFloat = 320
            let scale = min(maxSide / max(1, bounds.width), maxSide / max(1, bounds.height))
            let renderSize = CGSize(width: max(20, (bounds.width * scale).rounded()),
                                    height: max(20, (bounds.height * scale).rounded()))
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 2
            fmt.opaque = true
            let img = UIGraphicsImageRenderer(size: renderSize, format: fmt).image { ctx in
                let cg = ctx.cgContext
                UIColor.white.setFill()
                cg.fill(CGRect(origin: .zero, size: renderSize))
                cg.saveGState()
                cg.scaleBy(x: scale, y: scale)
                cg.saveGState()
                cg.translateBy(x: 0, y: bounds.height)
                cg.scaleBy(x: 1, y: -1)
                cg.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
                page.draw(with: .cropBox, to: cg)
                cg.restoreGState()
                StrokeRenderer.drawPage(
                    template: paperStyle.template,
                    content: inkContent,
                    layers: layers,
                    in: CGRect(origin: .zero, size: bounds.size),
                    context: cg,
                    paperStyle: paperStyle
                )
                cg.restoreGState()
            }
            DispatchQueue.main.async {
                pagePreview = img
            }
        }
    }

    private func applyExpansion() {
        guard hasAnyMargin, !isApplying else { return }
        isApplying = true
        let l = CGFloat(leftPercent / 100.0)
        let r = CGFloat(rightPercent / 100.0)
        let t = CGFloat(topPercent / 100.0)
        let b = CGFloat(bottomPercent / 100.0)
        let all = applyToAllPages
        let tpl = usePageTemplate
        viewModel.expandPageMargins(
            pageIndex: targetPage,
            leftRatio: l,
            rightRatio: r,
            topRatio: t,
            bottomRatio: b,
            applyToAllPages: all,
            usePageTemplate: tpl
        )
        isApplying = false
        dismiss()
    }
}
