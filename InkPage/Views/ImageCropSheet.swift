import SwiftUI
import UIKit

/// Non-destructive image crop editor supporting both Rectangle (with aspect presets)
/// and Goodnotes-style Freehand contour cropping, with full original-image recovery.
struct ImageCropSheet: View {
    enum CropMode: String, CaseIterable, Identifiable {
        case rectangle = "矩形"
        case freehand = "自由裁剪"
        var id: String { rawValue }
    }

    enum AspectPreset: String, CaseIterable, Identifiable {
        case free = "自由"
        case original = "原比例"
        case square = "1:1"
        case ratio4x3 = "4:3"
        case ratio16x9 = "16:9"
        case ratio3x4 = "3:4"

        var id: String { rawValue }

        func ratio(imageAspect: CGFloat) -> CGFloat? {
            switch self {
            case .free: return nil
            case .original: return max(0.1, imageAspect)
            case .square: return 1.0
            case .ratio4x3: return 4.0 / 3.0
            case .ratio16x9: return 16.0 / 9.0
            case .ratio3x4: return 3.0 / 4.0
            }
        }
    }

    private enum DragHandle {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
    }

    let annotation: ImageAnnotation
    let sourceImage: UIImage
    let onApply: (_ cropRect: NormalizedCropRect?, _ cropMaskPoints: [NormalizedCropPoint]?) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var mode: CropMode
    @State private var aspectPreset: AspectPreset = .free
    /// Visual-space normalized crop rect (already reflects mirroredX/mirroredY so UI matches canvas).
    @State private var visualRect: NormalizedCropRect
    /// Visual-space normalized freehand polygon points.
    @State private var visualMaskPoints: [NormalizedCropPoint]
    @State private var activeHandle: DragHandle? = nil
    @State private var dragStartRect: NormalizedCropRect = .full
    @State private var isDrawingFreehand = false

    private var mirroredX: Bool { annotation.mirroredX == true }
    private var mirroredY: Bool { annotation.mirroredY == true }

    private var imageAspect: CGFloat {
        let size = sourceImage.size
        guard size.height > 0 else { return 1 }
        return max(0.1, size.width / size.height)
    }

    private var hasModifiedCrop: Bool {
        if mode == .freehand && visualMaskPoints.count >= 3 { return true }
        return !visualRect.isFull || !visualMaskPoints.isEmpty
    }

    init(
        annotation: ImageAnnotation,
        sourceImage: UIImage,
        onApply: @escaping (_ cropRect: NormalizedCropRect?, _ cropMaskPoints: [NormalizedCropPoint]?) -> Void
    ) {
        self.annotation = annotation
        self.sourceImage = sourceImage
        self.onApply = onApply

        let mx = annotation.mirroredX == true
        let my = annotation.mirroredY == true
        let storedRect = annotation.cropRect?.clamped() ?? .full
        let initialVisualRect = Self.toVisual(rect: storedRect, mirroredX: mx, mirroredY: my)
        let storedMask = annotation.cropMaskPoints ?? []
        let initialVisualMask = storedMask.map { Self.toVisual(point: $0, mirroredX: mx, mirroredY: my) }

        _mode = State(initialValue: initialVisualMask.count >= 3 ? .freehand : .rectangle)
        _visualRect = State(initialValue: initialVisualRect)
        _visualMaskPoints = State(initialValue: initialVisualMask)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                cropCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .secondarySystemBackground))

                bottomControls
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Color(uiColor: .systemBackground))
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Picker("裁剪模式", selection: $mode) {
                        ForEach(CropMode.allCases) { item in
                            Text(LocalizedStringKey(item.rawValue)).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 196)
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button("还原原图") {
                        resetToOriginal()
                    }
                    .disabled(!hasModifiedCrop)

                    Button("完成") {
                        commitCrop()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(Color.markAccent)
        .modifier(LargePageSheetSizingModifier())
    }

    // MARK: - Main Interactive Crop Canvas

    private var cropCanvas: some View {
        GeometryReader { geo in
            let insetBounds = CGRect(origin: .zero, size: geo.size).insetBy(dx: 12, dy: 12)
            let imageFrame = fittedFrame(aspect: imageAspect, in: insetBounds)

            ZStack {
                // Crisp light checkerboard backing scoped strictly to the image frame so transparent
                // or dark-ink images stay 100% legible without turning the modal pitch-black.
                CropCheckerboardBackground()
                    .frame(width: imageFrame.width, height: imageFrame.height)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 2)
                    .position(x: imageFrame.midX, y: imageFrame.midY)
                    .allowsHitTesting(false)

                Image(uiImage: sourceImage)
                    .resizable()
                    .interpolation(.high)
                    .scaleEffect(x: mirroredX ? -1 : 1, y: mirroredY ? -1 : 1)
                    .frame(width: imageFrame.width, height: imageFrame.height)
                    .position(x: imageFrame.midX, y: imageFrame.midY)

                if mode == .rectangle {
                    rectangleOverlay(in: imageFrame, containerSize: geo.size)
                } else {
                    freehandOverlay(in: imageFrame, containerSize: geo.size)
                }
            }
            .contentShape(Rectangle())
            .gesture(cropDragGesture(in: imageFrame))
        }
    }

    // MARK: - Rectangle Overlay & Gesture

    @ViewBuilder
    private func rectangleOverlay(in imageFrame: CGRect, containerSize: CGSize) -> some View {
        let cropBox = CGRect(
            x: imageFrame.minX + CGFloat(visualRect.x) * imageFrame.width,
            y: imageFrame.minY + CGFloat(visualRect.y) * imageFrame.height,
            width: CGFloat(visualRect.width) * imageFrame.width,
            height: CGFloat(visualRect.height) * imageFrame.height
        )

        // Dim only the cropped-out area inside the image frame (never blacken the surrounding canvas).
        Path { path in
            path.addRect(imageFrame)
            path.addRect(cropBox)
        }
        .fill(Color.black.opacity(0.46), style: FillStyle(eoFill: true))
        .allowsHitTesting(false)

        // Rule-of-thirds grid + crisp border with subtle contrast shadow so handles stay legible on white paper.
        Path { path in
            path.addRect(cropBox)
            let thirdW = cropBox.width / 3
            let thirdH = cropBox.height / 3
            for i in 1...2 {
                let x = cropBox.minX + thirdW * CGFloat(i)
                path.move(to: CGPoint(x: x, y: cropBox.minY))
                path.addLine(to: CGPoint(x: x, y: cropBox.maxY))
                let y = cropBox.minY + thirdH * CGFloat(i)
                path.move(to: CGPoint(x: cropBox.minX, y: y))
                path.addLine(to: CGPoint(x: cropBox.maxX, y: y))
            }
        }
        .stroke(Color.white.opacity(0.65), lineWidth: 1)
        .shadow(color: .black.opacity(0.35), radius: 1)
        .allowsHitTesting(false)

        Rectangle()
            .stroke(Color.white, lineWidth: 1.5)
            .shadow(color: .black.opacity(0.45), radius: 1.5)
            .frame(width: cropBox.width, height: cropBox.height)
            .position(x: cropBox.midX, y: cropBox.midY)
            .allowsHitTesting(false)

        // Corner L-brackets and edge midpoint handles.
        cropHandlesView(for: cropBox)
            .shadow(color: .black.opacity(0.5), radius: 1.5)
            .allowsHitTesting(false)
    }

    private func cropHandlesView(for box: CGRect) -> some View {
        let cornerLen: CGFloat = min(20, min(box.width, box.height) * 0.35)
        let edgeLen: CGFloat = min(24, min(box.width, box.height) * 0.35)
        return Path { path in
            // Top-left
            path.move(to: CGPoint(x: box.minX, y: box.minY + cornerLen))
            path.addLine(to: CGPoint(x: box.minX, y: box.minY))
            path.addLine(to: CGPoint(x: box.minX + cornerLen, y: box.minY))
            // Top-right
            path.move(to: CGPoint(x: box.maxX - cornerLen, y: box.minY))
            path.addLine(to: CGPoint(x: box.maxX, y: box.minY))
            path.addLine(to: CGPoint(x: box.maxX, y: box.minY + cornerLen))
            // Bottom-left
            path.move(to: CGPoint(x: box.minX, y: box.maxY - cornerLen))
            path.addLine(to: CGPoint(x: box.minX, y: box.maxY))
            path.addLine(to: CGPoint(x: box.minX + cornerLen, y: box.maxY))
            // Bottom-right
            path.move(to: CGPoint(x: box.maxX - cornerLen, y: box.maxY))
            path.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
            path.addLine(to: CGPoint(x: box.maxX, y: box.maxY - cornerLen))
            // Edge midpoints
            path.move(to: CGPoint(x: box.midX - edgeLen / 2, y: box.minY))
            path.addLine(to: CGPoint(x: box.midX + edgeLen / 2, y: box.minY))
            path.move(to: CGPoint(x: box.midX - edgeLen / 2, y: box.maxY))
            path.addLine(to: CGPoint(x: box.midX + edgeLen / 2, y: box.maxY))
            path.move(to: CGPoint(x: box.minX, y: box.midY - edgeLen / 2))
            path.addLine(to: CGPoint(x: box.minX, y: box.midY + edgeLen / 2))
            path.move(to: CGPoint(x: box.maxX, y: box.midY - edgeLen / 2))
            path.addLine(to: CGPoint(x: box.maxX, y: box.midY + edgeLen / 2))
        }
        .stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
    }

    private func cropDragGesture(in imageFrame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard imageFrame.width > 1, imageFrame.height > 1 else { return }
                if mode == .rectangle {
                    if activeHandle == nil {
                        dragStartRect = visualRect
                        activeHandle = hitTestHandle(at: value.startLocation, in: imageFrame, rect: visualRect)
                    }
                    guard let handle = activeHandle else { return }
                    let dx = Double(value.translation.width / imageFrame.width)
                    let dy = Double(value.translation.height / imageFrame.height)
                    visualRect = updatedRect(from: dragStartRect, handle: handle, dx: dx, dy: dy)
                } else {
                    let nx = max(0, min(1, Double((value.location.x - imageFrame.minX) / imageFrame.width)))
                    let ny = max(0, min(1, Double((value.location.y - imageFrame.minY) / imageFrame.height)))
                    if !isDrawingFreehand {
                        isDrawingFreehand = true
                        visualMaskPoints = [NormalizedCropPoint(x: nx, y: ny)]
                    } else if let last = visualMaskPoints.last {
                        let rawDist = hypot(nx - last.x, ny - last.y)
                        // Fine 0.003 step + gentle input smoothing eliminates hand tremor without lag.
                        if rawDist >= 0.003 {
                            let alpha = min(0.82, max(0.45, rawDist * 28.0))
                            let sx = max(0, min(1, last.x + (nx - last.x) * alpha))
                            let sy = max(0, min(1, last.y + (ny - last.y) * alpha))
                            visualMaskPoints.append(NormalizedCropPoint(x: sx, y: sy))
                        }
                    }
                }
            }
            .onEnded { _ in
                if mode == .rectangle {
                    activeHandle = nil
                } else {
                    isDrawingFreehand = false
                    if visualMaskPoints.count < 3 {
                        visualMaskPoints = []
                    } else {
                        visualMaskPoints = Self.smoothClosedContour(visualMaskPoints)
                    }
                }
            }
    }

    private func hitTestHandle(at point: CGPoint, in imageFrame: CGRect, rect: NormalizedCropRect) -> DragHandle? {
        let box = CGRect(
            x: imageFrame.minX + CGFloat(rect.x) * imageFrame.width,
            y: imageFrame.minY + CGFloat(rect.y) * imageFrame.height,
            width: CGFloat(rect.width) * imageFrame.width,
            height: CGFloat(rect.height) * imageFrame.height
        )
        let cornerRadius: CGFloat = 28
        let corners: [(DragHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: box.minX, y: box.minY)),
            (.topRight, CGPoint(x: box.maxX, y: box.minY)),
            (.bottomLeft, CGPoint(x: box.minX, y: box.maxY)),
            (.bottomRight, CGPoint(x: box.maxX, y: box.maxY))
        ]
        if let nearest = corners.min(by: { hypot($0.1.x - point.x, $0.1.y - point.y) < hypot($1.1.x - point.x, $1.1.y - point.y) }),
           hypot(nearest.1.x - point.x, nearest.1.y - point.y) <= cornerRadius {
            return nearest.0
        }
        let edgeBand: CGFloat = 24
        if abs(point.y - box.minY) <= edgeBand && point.x >= box.minX - edgeBand && point.x <= box.maxX + edgeBand { return .top }
        if abs(point.y - box.maxY) <= edgeBand && point.x >= box.minX - edgeBand && point.x <= box.maxX + edgeBand { return .bottom }
        if abs(point.x - box.minX) <= edgeBand && point.y >= box.minY - edgeBand && point.y <= box.maxY + edgeBand { return .left }
        if abs(point.x - box.maxX) <= edgeBand && point.y >= box.minY - edgeBand && point.y <= box.maxY + edgeBand { return .right }
        if box.contains(point) { return .move }
        return nil
    }

    private func updatedRect(from start: NormalizedCropRect, handle: DragHandle, dx: Double, dy: Double) -> NormalizedCropRect {
        let minSide = 0.06
        var minX = start.x
        var maxX = start.x + start.width
        var minY = start.y
        var maxY = start.y + start.height

        switch handle {
        case .move:
            let nx = max(0, min(1 - start.width, start.x + dx))
            let ny = max(0, min(1 - start.height, start.y + dy))
            return NormalizedCropRect(x: nx, y: ny, width: start.width, height: start.height)
        case .topLeft:
            minX = max(0, min(maxX - minSide, start.x + dx))
            minY = max(0, min(maxY - minSide, start.y + dy))
        case .topRight:
            maxX = min(1, max(minX + minSide, start.x + start.width + dx))
            minY = max(0, min(maxY - minSide, start.y + dy))
        case .bottomLeft:
            minX = max(0, min(maxX - minSide, start.x + dx))
            maxY = min(1, max(minY + minSide, start.y + start.height + dy))
        case .bottomRight:
            maxX = min(1, max(minX + minSide, start.x + start.width + dx))
            maxY = min(1, max(minY + minSide, start.y + start.height + dy))
        case .top:
            minY = max(0, min(maxY - minSide, start.y + dy))
        case .bottom:
            maxY = min(1, max(minY + minSide, start.y + start.height + dy))
        case .left:
            minX = max(0, min(maxX - minSide, start.x + dx))
        case .right:
            maxX = min(1, max(minX + minSide, start.x + start.width + dx))
        }

        if let targetVisualRatio = aspectPreset.ratio(imageAspect: imageAspect) {
            // Convert desired pixel/visual aspect ratio into normalized coordinate ratio (w / h).
            let normRatio = Double(targetVisualRatio / imageAspect)
            var w = maxX - minX
            var h = maxY - minY
            switch handle {
            case .left, .right:
                h = w / normRatio
                let midY = (minY + maxY) / 2
                minY = midY - h / 2
                maxY = midY + h / 2
                if minY < 0 { maxY = min(1, maxY - minY); minY = 0 }
                if maxY > 1 { minY = max(0, minY - (maxY - 1)); maxY = 1 }
                h = maxY - minY
                w = h * normRatio
                if handle == .left { minX = max(0, maxX - w) } else { maxX = min(1, minX + w) }
            case .top, .bottom:
                w = h * normRatio
                let midX = (minX + maxX) / 2
                minX = midX - w / 2
                maxX = midX + w / 2
                if minX < 0 { maxX = min(1, maxX - minX); minX = 0 }
                if maxX > 1 { minX = max(0, minX - (maxX - 1)); maxX = 1 }
                w = maxX - minX
                h = w / normRatio
                if handle == .top { minY = max(0, maxY - h) } else { maxY = min(1, minY + h) }
            default:
                // Corner drag: fit within available anchor-to-edge bounds.
                let anchorX = (handle == .topLeft || handle == .bottomLeft) ? maxX : minX
                let anchorY = (handle == .topLeft || handle == .topRight) ? maxY : minY
                let maxAvailW = (handle == .topLeft || handle == .bottomLeft) ? anchorX : (1 - anchorX)
                let maxAvailH = (handle == .topLeft || handle == .topRight) ? anchorY : (1 - anchorY)
                if w / max(h, 0.0001) > normRatio {
                    h = w / normRatio
                } else {
                    w = h * normRatio
                }
                if w > maxAvailW { w = maxAvailW; h = w / normRatio }
                if h > maxAvailH { h = maxAvailH; w = h * normRatio }
                w = max(minSide, w)
                h = max(minSide, h)
                if handle == .topLeft || handle == .bottomLeft { minX = anchorX - w; maxX = anchorX }
                else { minX = anchorX; maxX = anchorX + w }
                if handle == .topLeft || handle == .topRight { minY = anchorY - h; maxY = anchorY }
                else { minY = anchorY; maxY = anchorY + h }
            }
        }

        return NormalizedCropRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).clamped()
    }

    // MARK: - Freehand Overlay & Gesture

    @ViewBuilder
    private func freehandOverlay(in imageFrame: CGRect, containerSize: CGSize) -> some View {
        let screenPoints = visualMaskPoints.map { pt in
            CGPoint(
                x: imageFrame.minX + CGFloat(pt.x) * imageFrame.width,
                y: imageFrame.minY + CGFloat(pt.y) * imageFrame.height
            )
        }

        if screenPoints.count >= 3 {
            Path { path in
                path.addRect(imageFrame)
                Self.appendSmoothLoop(screenPoints, closed: true, to: &path)
            }
            .fill(Color.black.opacity(0.46), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            Path { path in
                Self.appendSmoothLoop(screenPoints, closed: !isDrawingFreehand, to: &path)
            }
            .stroke(
                Color.markAccent,
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round, dash: isDrawingFreehand ? [] : [7, 5])
            )
            .allowsHitTesting(false)
        } else {
            // Subtle highlight border on the image frame when no freehand contour is drawn yet.
            Rectangle()
                .strokeBorder(Color.markAccent.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .frame(width: imageFrame.width, height: imageFrame.height)
                .position(x: imageFrame.midX, y: imageFrame.midY)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Bottom Bar

    @ViewBuilder
    private var bottomControls: some View {
        if mode == .rectangle {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(AspectPreset.allCases) { preset in
                        let selected = aspectPreset == preset
                        Button {
                            aspectPreset = preset
                            applyAspectPreset(preset)
                        } label: {
                            Text(LocalizedStringKey(preset.rawValue))
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.markAccent : .primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule().fill(selected ? Color.markAccent.opacity(0.15) : Color.secondary.opacity(0.12))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            HStack {
                Label("在图片上直接手绘需要保留的轮廓", systemImage: "lasso")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    // MARK: - Actions & Coordinate Conversion

    private func applyAspectPreset(_ preset: AspectPreset) {
        guard let targetVisualRatio = preset.ratio(imageAspect: imageAspect) else { return }
        let normRatio = Double(targetVisualRatio / imageAspect)
        let cx = visualRect.x + visualRect.width / 2
        let cy = visualRect.y + visualRect.height / 2
        var w = visualRect.width
        var h = w / normRatio
        if h > 1.0 { h = 1.0; w = h * normRatio }
        if w > 1.0 { w = 1.0; h = w / normRatio }
        let nx = max(0, min(1 - w, cx - w / 2))
        let ny = max(0, min(1 - h, cy - h / 2))
        visualRect = NormalizedCropRect(x: nx, y: ny, width: w, height: h).clamped()
    }

    private func resetToOriginal() {
        aspectPreset = .free
        visualRect = .full
        visualMaskPoints = []
    }

    private func commitCrop() {
        if mode == .freehand && visualMaskPoints.count >= 3 {
            let unflippedMask = visualMaskPoints.map { Self.fromVisual(point: $0, mirroredX: mirroredX, mirroredY: mirroredY) }
            let xs = unflippedMask.map(\.x)
            let ys = unflippedMask.map(\.y)
            if let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() {
                let bounds = NormalizedCropRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).clamped()
                onApply(bounds, unflippedMask)
                return
            }
        }
        let unflippedRect = Self.fromVisual(rect: visualRect, mirroredX: mirroredX, mirroredY: mirroredY).clamped()
        onApply(unflippedRect.isFull ? nil : unflippedRect, nil)
    }

    private func fittedFrame(aspect: CGFloat, in bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let containerAspect = bounds.width / bounds.height
        let size: CGSize
        if aspect > containerAspect {
            size = CGSize(width: bounds.width, height: bounds.width / aspect)
        } else {
            size = CGSize(width: bounds.height * aspect, height: bounds.height)
        }
        return CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Appends a C1-continuous quadratic midpoint Bézier curve so freehand crop contours have zero jagged corners.
    private static func appendSmoothLoop(_ pts: [CGPoint], closed: Bool, to path: inout Path) {
        guard pts.count >= 2 else { return }
        if closed && pts.count >= 3 {
            let n = pts.count
            let start = CGPoint(x: (pts[n - 1].x + pts[0].x) * 0.5, y: (pts[n - 1].y + pts[0].y) * 0.5)
            path.move(to: start)
            for i in 0..<n {
                let next = pts[(i + 1) % n]
                let mid = CGPoint(x: (pts[i].x + next.x) * 0.5, y: (pts[i].y + next.y) * 0.5)
                path.addQuadCurve(to: mid, control: pts[i])
            }
            path.closeSubpath()
        } else {
            path.move(to: pts[0])
            if pts.count == 2 {
                path.addLine(to: pts[1])
                return
            }
            for i in 1..<(pts.count - 1) {
                let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) * 0.5, y: (pts[i].y + pts[i + 1].y) * 0.5)
                path.addQuadCurve(to: mid, control: pts[i])
            }
            path.addLine(to: pts[pts.count - 1])
        }
    }

    /// Gently removes micro-jitter & sharp kinks on pen-up while preserving the overall freehand silhouette.
    private static func smoothClosedContour(_ raw: [NormalizedCropPoint]) -> [NormalizedCropPoint] {
        guard raw.count >= 4 else { return raw }
        // First drop near-duplicate samples so Laplacian smoothing operates over uniform arc spacing.
        var pts: [NormalizedCropPoint] = [raw[0]]
        for p in raw.dropFirst() {
            let last = pts[pts.count - 1]
            if hypot(p.x - last.x, p.y - last.y) >= 0.004 {
                pts.append(p)
            }
        }
        if pts.count >= 4, let f = pts.first, let l = pts.last, hypot(f.x - l.x, f.y - l.y) < 0.004 {
            pts.removeLast()
        }
        guard pts.count >= 4 else { return raw }
        for _ in 0..<2 {
            let n = pts.count
            var next = [NormalizedCropPoint]()
            next.reserveCapacity(n)
            for i in 0..<n {
                let prev = pts[(i - 1 + n) % n]
                let curr = pts[i]
                let after = pts[(i + 1) % n]
                let sx = max(0, min(1, 0.22 * prev.x + 0.56 * curr.x + 0.22 * after.x))
                let sy = max(0, min(1, 0.22 * prev.y + 0.56 * curr.y + 0.22 * after.y))
                next.append(NormalizedCropPoint(x: sx, y: sy))
            }
            pts = next
        }
        return pts
    }

    private static func toVisual(rect: NormalizedCropRect, mirroredX: Bool, mirroredY: Bool) -> NormalizedCropRect {
        NormalizedCropRect(
            x: mirroredX ? max(0, 1 - rect.x - rect.width) : rect.x,
            y: mirroredY ? max(0, 1 - rect.y - rect.height) : rect.y,
            width: rect.width,
            height: rect.height
        )
    }

    private static func fromVisual(rect: NormalizedCropRect, mirroredX: Bool, mirroredY: Bool) -> NormalizedCropRect {
        toVisual(rect: rect, mirroredX: mirroredX, mirroredY: mirroredY)
    }

    private static func toVisual(point: NormalizedCropPoint, mirroredX: Bool, mirroredY: Bool) -> NormalizedCropPoint {
        NormalizedCropPoint(
            x: mirroredX ? (1 - point.x) : point.x,
            y: mirroredY ? (1 - point.y) : point.y
        )
    }

    private static func fromVisual(point: NormalizedCropPoint, mirroredX: Bool, mirroredY: Bool) -> NormalizedCropPoint {
        toVisual(point: point, mirroredX: mirroredX, mirroredY: mirroredY)
    }
}


/// Shared sheet sizing modifier so iPad sheets (image crop, paper template picker) open spaciously
/// instead of cramped default formSheets.
struct LargePageSheetSizingModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .presentationSizing(.page)
                .presentationDetents([.large])
        } else {
            content
                .presentationDetents([.large])
        }
    }
}

/// Subtle neutral checkerboard rendered strictly behind the image in ImageCropSheet so transparent
/// or dark-ink images remain clearly visible.
private struct CropCheckerboardBackground: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.96)))
            let tile: CGFloat = 12
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            var path = Path()
            for r in 0..<rows {
                for c in 0..<cols where (r + c).isMultiple(of: 2) {
                    path.addRect(CGRect(x: CGFloat(c) * tile, y: CGFloat(r) * tile, width: tile, height: tile))
                }
            }
            context.fill(path, with: .color(Color(white: 0.89)))
        }
    }
}
