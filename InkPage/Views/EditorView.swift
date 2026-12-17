import SwiftUI
import UIKit

struct EditorView: View {
    @StateObject private var viewModel: EditorViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingSettings = false
    @State private var exportItem: ExportItem?
    @State private var confirmingClearPage = false
    @State private var confirmingDeletePage = false

    init(item: LibraryItem, store: DocumentStore) {
        _viewModel = StateObject(wrappedValue: EditorViewModel(item: item, store: store))
    }

    private var settings: ToolSettings { viewModel.settings }
    private var tool: ToolKind { settings.selectedTool }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack(alignment: .bottom) {
                PDFCanvasView(viewModel: viewModel)
                    .ignoresSafeArea(edges: .bottom)
                toolPalette
                    .padding(.bottom, 14)
                HStack {
                    Spacer()
                    pageIndicator
                }
                .padding(.trailing, 16)
                .padding(.bottom, 14)
            }
        }
        .navigationBarHidden(true)
        .sheet(item: $exportItem) { item in
            ActivityView(items: [item.url])
        }
        .alert("出错了", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .confirmationDialog("清空本页所有批注？", isPresented: $confirmingClearPage,
                            titleVisibility: .visible) {
            Button("清空本页", role: .destructive) { viewModel.clearCurrentPage() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除当前页？此操作不能撤销。", isPresented: $confirmingDeletePage,
                            titleVisibility: .visible) {
            Button("删除本页", role: .destructive) { viewModel.deleteCurrentPage() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel("返回")

            VStack(alignment: .leading, spacing: 1) {
                Text(viewModel.item.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("第 \(viewModel.currentPage + 1) / \(viewModel.pageCount) 页")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 180, alignment: .leading)

            Divider().frame(height: 28)

            HStack(spacing: 4) {
                Button { viewModel.undo() } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 34, height: 34)
                }
                .disabled(!viewModel.canUndo)
                Button { viewModel.redo() } label: {
                    Image(systemName: "arrow.uturn.forward").frame(width: 34, height: 34)
                }
                .disabled(!viewModel.canRedo)
            }

            Spacer(minLength: 0)

            favoritesBar

            Button { showingSettings = true } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 36, height: 36)
            }
            .accessibilityLabel("笔刷设置")
            .popover(isPresented: $showingSettings) {
                BrushSettingsView(viewModel: viewModel)
                    .frame(width: 340, height: 560)
            }

            Menu {
                Button { viewModel.addBlankPageAfterCurrent() } label: {
                    Label("在后面添加空白页", systemImage: "doc.badge.plus")
                }
                Button(role: .destructive) { confirmingDeletePage = true } label: {
                    Label("删除当前页", systemImage: "trash")
                }
                Divider()
                Menu {
                    ForEach(PageTemplate.allCases) { template in
                        Button {
                            viewModel.setTemplate(template)
                        } label: {
                            if viewModel.ink.template == template {
                                Label(template.title, systemImage: "checkmark")
                            } else {
                                Text(template.title)
                            }
                        }
                    }
                } label: {
                    Label("纸张模板", systemImage: "square.grid.3x3")
                }
                Button(role: .destructive) { confirmingClearPage = true } label: {
                    Label("清空本页批注", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 36, height: 36)
            }
            .accessibilityLabel("页面操作")

            Button {
                if let url = viewModel.exportPDF() {
                    exportItem = ExportItem(url: url)
                }
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Color.accentColor, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .animation(.easeOut(duration: 0.22), value: tool)
    }


    /// Floating toolbox (Notability-style): tools on top, color/width below.
    private var toolPalette: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(ToolKind.allCases) { kind in
                    toolButton(kind)
                }
            }
            if tool.isDrawingTool {
                HStack(spacing: 12) {
                    colorPalette
                    Divider().frame(height: 24)
                    widthControl
                }
            }
            if tool == .eraser {
                HStack(spacing: 12) {
                    Picker("橡皮擦模式", selection: Binding(
                        get: { settings.eraserMode },
                        set: { viewModel.settings.eraserMode = $0 }
                    )) {
                        ForEach(EraserMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 130)
                    widthControl
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
        .animation(.easeOut(duration: 0.22), value: tool)
    }

    private func toolButton(_ kind: ToolKind) -> some View {
        let selected = tool == kind
        return Button {
            viewModel.settings.selectedTool = kind
        } label: {
            VStack(spacing: 1) {
                Image(systemName: kind.systemImage)
                    .font(.system(size: 19))
                Text(kind.title)
                    .font(.system(size: 9))
            }
            .frame(width: 46, height: 42)
            .background(selected ? Color.accentColor.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
        }
        .accessibilityLabel(kind.title)
    }

    private var colorPalette: some View {
        let hexes = ["#1C1C1E", "#0A5CFF", "#FF3B30", "#34C759",
                     "#FF9500", "#AF52DE", "#FFD60A", "#64D2FF"]
        return HStack(spacing: 6) {
            ForEach(hexes, id: \.self) { hex in
                let selected = settings.colorHex(for: tool).uppercased() == hex
                Button {
                    viewModel.settings.setColorHex(hex, for: tool)
                } label: {
                    Circle()
                        .fill(Color(hex: hex))
                        .frame(width: 22, height: 22)
                        .overlay(
                            Circle().stroke(Color.primary.opacity(selected ? 0.7 : 0.12),
                                            lineWidth: selected ? 2 : 1)
                        )
                }
                .accessibilityLabel("颜色 \(hex)")
            }
            ColorPicker("", selection: Binding(
                get: { Color(hex: settings.colorHex(for: tool)) },
                set: { viewModel.settings.setColorHex($0.hexString, for: tool) }
            ))
            .labelsHidden()
            .frame(width: 30)
        }
    }

    private var widthControl: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tool == .eraser ? Color.secondary : Color(hex: settings.colorHex(for: tool)))
                .frame(width: min(max(settings.width(for: tool), 3), 22),
                       height: min(max(settings.width(for: tool), 3), 22))
                .frame(width: 24, height: 24)
            Slider(
                value: Binding(
                    get: { settings.width(for: tool) },
                    set: { viewModel.settings.setWidth($0, for: tool) }
                ),
                in: tool.widthRange
            )
            .frame(width: 110)
            Text(String(format: "%.1f", settings.width(for: tool)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
        }
    }

    private var favoritesBar: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { slot in
                let favorite = settings.favorites[slot]
                Button {
                    if favorite != nil {
                        viewModel.applyFavorite(slot: slot)
                    } else {
                        viewModel.saveFavorite(slot: slot)
                    }
                } label: {
                    Image(systemName: favorite == nil ? "star" : "star.fill")
                        .font(.system(size: 14))
                        .frame(width: 30, height: 30)
                        .foregroundStyle(favorite == nil ? Color.secondary : Color.orange)
                }
                .simultaneousGesture(LongPressGesture().onEnded { _ in
                    viewModel.saveFavorite(slot: slot)
                })
                .accessibilityLabel("收藏笔 \(slot + 1)，长按保存当前笔")
            }
        }
    }

    private var pageIndicator: some View {
        HStack(spacing: 14) {
            Button { viewModel.goToPage(viewModel.currentPage - 1) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(viewModel.currentPage <= 0)
            Text("\(viewModel.currentPage + 1) / \(viewModel.pageCount)")
                .font(.subheadline.monospacedDigit())
            Button { viewModel.goToPage(viewModel.currentPage + 1) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(viewModel.currentPage >= viewModel.pageCount - 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
    }
}

// MARK: Brush settings popover

struct BrushSettingsView: View {
    @ObservedObject var viewModel: EditorViewModel

    var body: some View {
        Form {
            Section("书写手感") {
                sliderRow(title: "笔画稳定器", value: binding(\.stabilization),
                          hint: "越高越平滑，太高会拖尾")
                sliderRow(title: "压感灵敏度", value: binding(\.pressureSensitivity),
                          hint: "越高轻压越容易出粗线")
                sliderRow(title: "笔尖锐度", value: binding(\.tipSharpness),
                          hint: "起笔收笔的收锋程度")
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("钢笔笔尖角度")
                        Spacer()
                        Text("\(Int(viewModel.settings.nibAngleDegrees))°")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: Binding(
                        get: { viewModel.settings.nibAngleDegrees },
                        set: { viewModel.settings.nibAngleDegrees = $0 }
                    ), in: -90...90, step: 5)
                }
                Toggle("速度变细", isOn: Binding(
                    get: { viewModel.settings.velocityThinning },
                    set: { viewModel.settings.velocityThinning = $0 }
                ))
            }
            Section("橡皮擦") {
                Picker("模式", selection: Binding(
                    get: { viewModel.settings.eraserMode },
                    set: { viewModel.settings.eraserMode = $0 }
                )) {
                    ForEach(EraserMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Toggle("整笔模式仅擦荧光笔", isOn: Binding(
                    get: { viewModel.settings.eraserHighlighterOnly },
                    set: { viewModel.settings.eraserHighlighterOnly = $0 }
                ))
            }
            Section("输入") {
                Toggle("手指也可以书写", isOn: Binding(
                    get: { viewModel.settings.fingerDrawing },
                    set: { viewModel.settings.fingerDrawing = $0 }
                ))
                Text("关闭时手指滚动/缩放页面，Apple Pencil 书写，防误触最好。双击 Pencil 切换橡皮擦，Pencil Pro 挤压按住为橡皮擦。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func binding(_ keyPath: WritableKeyPath<ToolSettings, Double>) -> Binding<Double> {
        Binding(
            get: { viewModel.settings[keyPath: keyPath] },
            set: { viewModel.settings[keyPath: keyPath] = $0 }
        )
    }

    private func sliderRow(title: String, value: Binding<Double>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue * 100))%")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: 0...1)
            Text(hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Share sheet

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ExportItem: Identifiable {
    let url: URL
    var id: String { url.path }
}
