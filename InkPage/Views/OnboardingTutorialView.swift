import SwiftUI
import UIKit

// MARK: - Onboarding Spotlight Anchor Preferences

enum OnboardingAnchorID: Hashable {
    case libraryNewButton
    case editorBrushTools
    case editorWaveStyleButton
    case editorLassoTool
    case editorTapeTool
    case editorTopRightCapsule
}

struct OnboardingAnchorKey: PreferenceKey {
    static var defaultValue: [OnboardingAnchorID: Anchor<CGRect>] = [:]
    static func reduce(value: inout [OnboardingAnchorID: Anchor<CGRect>], nextValue: () -> [OnboardingAnchorID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func onboardingAnchor(_ id: OnboardingAnchorID) -> some View {
        anchorPreference(key: OnboardingAnchorKey.self, value: .bounds) { [id: $0] }
    }
}

// MARK: - Interactive Onboarding State Machine

@MainActor
final class OnboardingTourManager: ObservableObject {
    static let shared = OnboardingTourManager()

    static let showcaseSeenKey = "onboardingShowcaseSeenV1"
    static let tourCompletedKey = "onboardingTourCompletedV1"

    enum TourStep: Int, CaseIterable, Identifiable {
        case createNote = 0
        case pickBrush
        case drawAndFill
        case lassoAndStyle
        case tapeAndHighlight
        case topRightControls

        var id: Int { rawValue }

        var isLibraryStep: Bool { self == .createNote }

        var stepNumberText: String { "\(rawValue + 1) / \(Self.allCases.count)" }

        var icon: String {
            switch self {
            case .createNote: return "plus.circle.fill"
            case .pickBrush: return "paintbrush.pointed.fill"
            case .drawAndFill: return "scribble.variable"
            case .lassoAndStyle: return "lasso"
            case .tapeAndHighlight: return "theatermask.and.paintbrush"
            case .topRightControls: return "rectangle.split.2x1"
            }
        }

        var titleKey: String {
            switch self {
            case .createNote: return "第 1 步 · 创建你的第一份笔记"
            case .pickBrush: return "第 2 步 · 选择笔刷与笔锋样式"
            case .drawAndFill: return "第 3 步 · 自由书写与闭合填充"
            case .lassoAndStyle: return "第 4 步 · 套索圈选与样式修改"
            case .tapeAndHighlight: return "第 5 步 · 胶带记忆与智能高亮"
            case .topRightControls: return "第 6 步 · 图层、双开与高清导出"
            }
        }

        var bodyKey: String {
            switch self {
            case .createNote:
                return "轻点右上角「+ 新建」挑选模板，或双击直接快速新建默认笔记本，长按还可拖拽选择白板或导入文档。"
            case .pickBrush:
                return "点击底部工具栏的书法笔或钢笔开始书写；再次点击或轻点右侧波浪线按钮，可切换均匀、笔锋、虚线与防抖设置。"
            case .drawAndFill:
                return "在纸面任意写下一笔，或画一个闭合图形后用笔尖长按内部 0.4 秒，即可智能填充纯色、荧光或石墨纹理。"
            case .lassoAndStyle:
                return "点击「套索」工具圈选笔迹，即可拖动旋转、点「样式」修改粗细和虚线，或一键将手写转换为文本与公式。"
            case .tapeAndHighlight:
                return "选择「胶带」涂抹遮挡重点公式，轻点即可揭示背诵；在 PDF 上长按荧光笔可自动对齐文字行高。"
            case .topRightControls:
                return "右上角液态玻璃胶囊集成了图层管理、页面搜索、左右/上下双开分屏，以及无损 .mark / 矢量 PDF 导出。"
            }
        }

        var actionHintKey: String? {
            switch self {
            case .createNote: return "试一试：点按右上角「+ 新建」打开或创建笔记"
            case .pickBrush: return "试一试：点击工具栏画笔或波浪样式按钮"
            case .drawAndFill: return "试一试：在画布上写一笔（或画闭合图形长按填充）"
            case .lassoAndStyle: return "试一试：点选套索工具，并尝试圈选刚才的笔迹"
            case .tapeAndHighlight: return "试一试：切换胶带或荧光笔工具"
            case .topRightControls: return nil
            }
        }

        var anchorID: OnboardingAnchorID? {
            switch self {
            case .createNote: return .libraryNewButton
            case .pickBrush: return .editorBrushTools
            case .drawAndFill: return nil
            case .lassoAndStyle: return .editorLassoTool
            case .tapeAndHighlight: return .editorTapeTool
            case .topRightControls: return .editorTopRightCapsule
            }
        }
    }

    @Published var showingShowcase = false
    @Published var isTourActive = false
    @Published var currentStep: TourStep = .createNote
    @Published var completedStepBanner = false

    private var didScheduleAdvance = false
    private var baselineInkVersion: Int?

    private init() {}

    func triggerFirstLaunchShowcaseIfNeeded() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: Self.showcaseSeenKey) else { return }
        d.set(true, forKey: Self.showcaseSeenKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.showingShowcase = true
        }
    }

    func openShowcase() {
        showingShowcase = true
    }

    func startInteractiveTour(fromInsideEditor: Bool) {
        showingShowcase = false
        didScheduleAdvance = false
        baselineInkVersion = nil
        completedStepBanner = false
        currentStep = fromInsideEditor ? .pickBrush : .createNote
        isTourActive = true
    }

    func endTour(completed: Bool = false) {
        isTourActive = false
        didScheduleAdvance = false
        completedStepBanner = false
        if completed {
            UserDefaults.standard.set(true, forKey: Self.tourCompletedKey)
        }
    }

    func advanceStep() {
        didScheduleAdvance = false
        completedStepBanner = false
        guard let next = TourStep(rawValue: currentStep.rawValue + 1) else {
            endTour(completed: true)
            return
        }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            currentStep = next
        }
    }

    func previousStep(inEditor: Bool) {
        didScheduleAdvance = false
        completedStepBanner = false
        let minStep = inEditor ? TourStep.pickBrush.rawValue : 0
        guard currentStep.rawValue > minStep,
              let prev = TourStep(rawValue: currentStep.rawValue - 1) else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            currentStep = prev
        }
    }

    // MARK: - Live Step Completion Hooks

    func notifyEnteredEditor(inkVersion: Int) {
        baselineInkVersion = inkVersion
        guard isTourActive, currentStep == .createNote else { return }
        triggerStepCompletion()
    }

    func notifyToolOrPopoverInteracted(tool: ToolKind, openedBrushPopover: Bool = false) {
        guard isTourActive else { return }
        switch currentStep {
        case .pickBrush:
            if openedBrushPopover || [.calligraphyBrush, .aeroPen, .fountainPen, .ballpoint, .pencil].contains(tool) {
                triggerStepCompletion()
            }
        case .lassoAndStyle:
            if tool == .lasso {
                triggerStepCompletion(delay: 1.1)
            }
        case .tapeAndHighlight:
            if tool == .tape || tool == .highlighter {
                triggerStepCompletion()
            }
        default:
            break
        }
    }

    func notifyInkVersionChanged(_ newVersion: Int) {
        guard isTourActive else { return }
        if currentStep == .drawAndFill {
            if let base = baselineInkVersion, newVersion > base {
                baselineInkVersion = newVersion
                triggerStepCompletion()
            } else if baselineInkVersion == nil {
                baselineInkVersion = newVersion
            }
        } else {
            baselineInkVersion = newVersion
        }
    }

    func notifySelectionCreated() {
        guard isTourActive, currentStep == .lassoAndStyle else { return }
        triggerStepCompletion(delay: 1.0)
    }

    private func triggerStepCompletion(delay: TimeInterval = 0.75) {
        guard !didScheduleAdvance else { return }
        didScheduleAdvance = true
        withAnimation(.easeOut(duration: 0.18)) {
            completedStepBanner = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isTourActive else { return }
            self.advanceStep()
        }
    }
}

// MARK: - Notability & GoodNotes Style Welcome + Feature Showcase Sheet

struct OnboardingShowcaseView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appTheme = AppTheme.shared
    @State private var selectedPage = 0

    let inEditor: Bool
    let onStartInteractiveTour: () -> Void
    let onOpenDemoNote: (() -> Void)?

    private struct FeatureSlide: Identifiable {
        let id: Int
        let badgeKey: String
        let titleKey: String
        let subtitleKey: String
        let accent: Color
        let bullets: [(icon: String, textKey: String)]
    }

    private var slides: [FeatureSlide] {
        [
            FeatureSlide(
                id: 0,
                badgeKey: "笔刷与智能填充",
                titleKey: "纸感矢量墨水引擎",
                subtitleKey: "每一笔都以 120Hz Metal GPU 实时拟合与无损矢量持久化，缩放 800% 依然锐利。",
                accent: Color(hex: appTheme.themeHex),
                bullets: [
                    ("paintbrush.pointed.fill", "书法笔支持起收锋压感、倾斜侧锋与独立稳定性调节"),
                    ("pencil.tip", "铅笔支持笔杆旋转角、倾斜浓淡与纸面石墨粒子渲染"),
                    ("drop.fill", "闭合图形长按内部 0.4 秒，自动识别空洞并智能平滑填充")
                ]
            ),
            FeatureSlide(
                id: 1,
                badgeKey: "液态玻璃工作区",
                titleKey: "自适应工具栏与分屏双开",
                subtitleKey: "为 iPadOS 26 液态玻璃原生打造，支持自由停靠工具栏与同屏双笔记联动。",
                accent: Color(red: 0.05, green: 0.58, blue: 0.53),
                bullets: [
                    ("menubar.dock.rectangle", "拖拽工具栏可停靠顶部、底部或左右两侧，自动避让系统窗口按键"),
                    ("rectangle.split.2x1", "右上角一键开启左右或上下分屏双开，拖拽中间手柄自由调比例"),
                    ("eyedropper", "调色盘支持吸管全屏清屏取色与预设拖拽排序")
                ]
            ),
            FeatureSlide(
                id: 2,
                badgeKey: "PDF 精读与主动回忆",
                titleKey: "离线 OCR 全文检索与记忆胶带",
                subtitleKey: "本地 Apple Vision 与 CoreGraphics 双引擎解析，扫描版讲义也能选词搜索。",
                accent: Color(red: 0.88, green: 0.35, blue: 0.17),
                bullets: [
                    ("highlighter", "长按荧光笔沿 PDF 文字精确对齐，支持选中后叠加下划线与删除线"),
                    ("doc.text.magnifyingglass", "纯扫描件 PDF 同样支持笔记内与全局书架关键词搜索及高亮定位"),
                    ("theatermask.and.paintbrush", "用胶带遮盖重点定义或公式，点按即可揭示背诵，一键全部遮盖/揭示")
                ]
            ),
            FeatureSlide(
                id: 3,
                badgeKey: "录音同步与手势",
                titleKey: "音画时间轴同步与直觉手势",
                subtitleKey: "边听课边记笔记，点选任意旧笔迹直接回溯录音当刻声音。",
                accent: Color(red: 0.43, green: 0.29, blue: 1.0),
                bullets: [
                    ("waveform", "录音时书写的每一笔自动绑定时间戳，支持设备端实时转写字幕"),
                    ("hand.tap", "双指轻点撤销、三指轻点重做；Pencil Pro 挤压即擦，松手即回写"),
                    ("square.and.arrow.up", "一键导出矢量 PDF、高清白板图片或无损可编辑 .mark 原生工程")
                ]
            )
        ]
    }

    var body: some View {
        let accent = AppTheme.accentColor(for: appTheme.themeHex)
        VStack(spacing: 0) {
            // Top bar
            HStack {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(accent.gradient)
                            .frame(width: 40, height: 40)
                        Image(systemName: "pencil.and.scribble")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("欢迎使用 Markable")
                            .font(.headline.weight(.bold))
                        Text("手写笔记 · 无限白板 · PDF 智能批注")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 10)

            TabView(selection: $selectedPage) {
                ForEach(slides) { slide in
                    slideCard(slide)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                        .tag(slide.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .frame(minHeight: 350, maxHeight: 410)

            Divider()
                .padding(.horizontal, 24)

            // Bottom CTA strip
            VStack(spacing: 10) {
                Button {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        onStartInteractiveTour()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "hand.point.up.left.fill")
                        Text(inEditor ? "开始画布交互引导" : "开始新手交互引导（手把手带练）")
                            .font(.headline)
                    }
                    .foregroundStyle(AppTheme.contrastingTextColor(for: appTheme.themeHex))
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)

                HStack(spacing: 12) {
                    if !inEditor, let onOpenDemoNote {
                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                onOpenDemoNote()
                            }
                        } label: {
                            Label("先看示例笔记", systemImage: "doc.richtext")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }

                    Button {
                        dismiss()
                    } label: {
                        Text("自己先探索")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(Color.secondary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .background(Color(uiColor: .systemBackground))
    }

    @ViewBuilder
    private func slideCard(_ slide: FeatureSlide) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(LocalizedStringKey(slide.badgeKey))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(slide.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(slide.accent.opacity(0.14), in: Capsule())
                Spacer()
                Text("\(slide.id + 1) / \(slides.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(LocalizedStringKey(slide.titleKey))
                .font(.title2.weight(.bold))

            Text(LocalizedStringKey(slide.subtitleKey))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(slide.bullets.enumerated()), id: \.offset) { _, bullet in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: bullet.icon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(slide.accent)
                            .frame(width: 32, height: 32)
                            .background(slide.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        Text(LocalizedStringKey(bullet.textKey))
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Live Spotlight & Floating Coach Card Overlay

struct OnboardingCoachOverlay: View {
    let anchors: [OnboardingAnchorID: Anchor<CGRect>]
    let inEditor: Bool
    @ObservedObject var tour: OnboardingTourManager
    @ObservedObject private var appTheme = AppTheme.shared
    @State private var pulse = false

    var body: some View {
        if tour.isTourActive && (inEditor != tour.currentStep.isLibraryStep) {
            GeometryReader { geo in
                let step = tour.currentStep
                let spotlightRect: CGRect? = step.anchorID.flatMap { anchorID in
                    anchors[anchorID].map { geo[$0] }
                }
                let paddedSpot = spotlightRect?.insetBy(dx: -8, dy: -6)

                ZStack(alignment: .topLeading) {
                    // Non-blocking translucent spotlight mask so real UI taps pass straight through!
                    if let spot = paddedSpot {
                        Canvas { ctx, size in
                            var outer = Path(CGRect(origin: .zero, size: size))
                            outer.addRoundedRect(in: spot, cornerSize: CGSize(width: 22, height: 22))
                            ctx.fill(outer, with: .color(.black.opacity(0.24)), style: FillStyle(eoFill: true))
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)

                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(AppTheme.accentColor(for: appTheme.themeHex), lineWidth: 2.5)
                            .frame(width: spot.width, height: spot.height)
                            .scaleEffect(pulse ? 1.04 : 1.0)
                            .opacity(pulse ? 0.72 : 1.0)
                            .position(x: spot.midX, y: spot.midY)
                            .allowsHitTesting(false)
                            .onAppear {
                                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                                    pulse = true
                                }
                            }
                    }

                    // Positioned interactive Coach Card
                    let cardW: CGFloat = min(356, max(260, geo.size.width - 28))
                    let cardPos = coachCardPosition(in: geo.size, spot: paddedSpot, cardWidth: cardW)

                    coachCard(step: step, cardWidth: cardW)
                        .position(x: cardPos.x, y: cardPos.y)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: tour.currentStep)
        }
    }

    private func coachCardPosition(in container: CGSize, spot: CGRect?, cardWidth: CGFloat) -> CGPoint {
        let margin: CGFloat = 14
        let approxCardH: CGFloat = 186
        guard let spot else {
            return CGPoint(
                x: container.width * 0.5,
                y: min(max(approxCardH * 0.5 + 76, container.height * 0.20), container.height - approxCardH * 0.5 - 24)
            )
        }
        let minX = cardWidth * 0.5 + margin
        let maxX = max(minX, container.width - cardWidth * 0.5 - margin)
        let x = min(max(minX, spot.midX), maxX)

        let spaceBelow = container.height - spot.maxY
        let spaceAbove = spot.minY
        let rawY: CGFloat
        if spaceBelow >= approxCardH + 20 || spaceBelow >= spaceAbove {
            rawY = spot.maxY + 14 + approxCardH * 0.5
        } else {
            rawY = spot.minY - 14 - approxCardH * 0.5
        }
        let minY = approxCardH * 0.5 + margin
        let maxY = max(minY, container.height - approxCardH * 0.5 - margin)
        return CGPoint(x: x, y: min(max(minY, rawY), maxY))
    }

    @ViewBuilder
    private func coachCard(step: OnboardingTourManager.TourStep, cardWidth: CGFloat) -> some View {
        let accent = AppTheme.accentColor(for: appTheme.themeHex)
        let isLast = step == .topRightControls
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: tour.completedStepBanner ? "checkmark.circle.fill" : step.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tour.completedStepBanner ? Color.green : accent)
                Text(LocalizedStringKey(step.titleKey))
                    .font(.subheadline.weight(.bold))
                    .lineLimit(2)
                Spacer()
                Text(step.stepNumberText)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }

            Text(LocalizedStringKey(step.bodyKey))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let hint = step.actionHintKey {
                HStack(spacing: 6) {
                    Image(systemName: tour.completedStepBanner ? "checkmark.seal.fill" : "hand.point.up.left")
                        .font(.caption)
                    Text(LocalizedStringKey(tour.completedStepBanner ? "已完成此步！" : hint))
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(tour.completedStepBanner ? Color.green : accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background((tour.completedStepBanner ? Color.green : accent).opacity(0.12), in: Capsule())
            }

            HStack(spacing: 8) {
                Button {
                    tour.endTour(completed: false)
                } label: {
                    Text("退出引导")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)

                Spacer()

                if (!inEditor && step.rawValue > 0) || (inEditor && step.rawValue > OnboardingTourManager.TourStep.pickBrush.rawValue) {
                    Button {
                        tour.previousStep(inEditor: inEditor)
                    } label: {
                        Text("上一步")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    if isLast {
                        tour.endTour(completed: true)
                    } else {
                        tour.advanceStep()
                    }
                } label: {
                    Text(LocalizedStringKey(isLast ? "完成引导" : "下一步"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.contrastingTextColor(for: appTheme.themeHex))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: cardWidth, alignment: .leading)
        .liquidGlass(cornerRadius: 20, interactive: true, opacity: 0.90)
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
    }
}
