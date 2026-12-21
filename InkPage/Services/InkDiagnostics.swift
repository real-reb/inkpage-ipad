import UIKit

/// Session-only aggregate timings. No document identifiers, queries or input points.
@MainActor
final class InkDiagnostics: NSObject {
    static let shared = InkDiagnostics()
    private var rows: [String] = []
    private var link: CADisplayLink?
    private var started = 0.0
    private var previous = 0.0
    private var longest = 0.0
    private var renderMax = 0.0
    private var frames = 0
    private var slow = 0
    private var streak = 0
    private var worstStreak = 0
    private var drawTimes: [Double] = []
    private var budget = 1.0 / 60

    private var sampleTime = 0.0
    private var sampleMax = 0.0
    func sampled(_ timestamp: Double) { sampleTime = timestamp }

    // Use the same display-link frame budget for navigation and handwriting.
    // A pen-down takes precedence over an unfinished scroll.
    private var navigation: (board: Bool, zoom: CGFloat, last: Double, updates: Int)?
    func viewportChanged(screen: UIScreen, board: Bool, zoom: CGFloat) {
        if navigation == nil {
            guard link == nil else { return }
            start(screen: screen)
        }
        navigation = (board, zoom, CACurrentMediaTime(), (navigation?.updates ?? 0) + 1)
    }

    private func finishNavigation() {
        guard let session = navigation else { return }
        navigation = nil
        finish(tool: .hand, count: session.updates, zoom: session.zoom, whiteboard: session.board)
    }

    func start(screen: UIScreen) {
        finishNavigation()
        sampleTime = 0
        sampleMax = 0
        link?.invalidate()
        started = CACurrentMediaTime()
        previous = started
        longest = 0
        renderMax = 0
        frames = 0
        slow = 0
        streak = 0
        worstStreak = 0
        budget = 1.0 / Double(max(1, screen.maximumFramesPerSecond))
        drawTimes.removeAll(keepingCapacity: true)
        let display = CADisplayLink(target: self, selector: #selector(tick))
        let hz = Float(max(1, screen.maximumFramesPerSecond))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: min(100, hz), maximum: hz, preferred: hz)
        display.add(to: .main, forMode: .common)
        link = display
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let gap = now - previous
        longest = max(longest, gap)
        if gap > 0.025 { slow += 1 }
        streak = gap > 1.5 * budget ? streak + 1 : 0
        worstStreak = max(worstStreak, streak)
        frames += 1
        previous = now
        if let navigation {
            if gap > 1.5*budget {
                record("navigation gap_us=\(Int(gap*1e6)) zoom=\(Int(navigation.zoom*100)) board=\(navigation.board) peak_draw_us=\(Int(renderMax*1e6))")
            }
            if now-navigation.last > 0.12 { finishNavigation() }
        }
    }

    func rendered(since time: Double) {
        guard link != nil else { return }
        if sampleTime > 0 {
            sampleMax = max(sampleMax, CACurrentMediaTime() - sampleTime)
            sampleTime = 0
        }
        let elapsed = CACurrentMediaTime() - time
        if drawTimes.count < 8192 { drawTimes.append(elapsed) }
        renderMax = max(renderMax, elapsed)
    }

    func finish(tool: ToolKind, count: Int, zoom: CGFloat, whiteboard: Bool) {
        guard link != nil else { return }
        link?.invalidate()
        link = nil
        let now = CACurrentMediaTime()
        let gap = max(longest, now - previous)
        let p95 = drawTimes.isEmpty ? 0 : drawTimes.sorted()[Int(Double(drawTimes.count-1)*0.95)]
        let mode = whiteboard ? "board" : "pdf"
        record("\(mode) \(tool.rawValue) points=\(count) scale=\(Int(zoom*100))% duration_ms=\(Int((now-started)*1000)) draw_p95_us=\(Int(p95*1e6)) worst_gap_streak=\(worstStreak) budget_us=\(Int(budget*1e6)) sample_to_draw_max_us=\(Int(sampleMax*1e6)) callbacks=\(frames) gaps_over25ms=\(slow) max_gap_ms=\(Int(gap*1000)) max_draw_ms=\(Int(renderMax*1000))")
    }

    func record(_ message: String) {
        if rows.count >= 400 { rows.removeFirst(80) }
        rows.append("\(Int(ProcessInfo.processInfo.systemUptime * 1000)) \(message)")
    }

    func report() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let device = UIDevice.current
        let screen = UIScreen.main
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let header = """
        InkPage \(version) (\(build))  \(Date())
        \(device.model) \(device.systemName) \(device.systemVersion)  \(screen.nativeBounds.size) maxHz=\(screen.maximumFramesPerSecond)
        lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)
        本次会话，时间为系统运行毫秒。帧间隔为主线程显示回调采样，不代表触笔端到端延迟。
        """
        return ([header] + rows).joined(separator: "\n")
    }
}

struct DiagnosticHit: Encodable {
    let kind: String
    let id: UUID
    let point: CGPoint
}

final class NoteTrace {
    struct Event: Encodable {
        let sequence: Int
        let uptimeMS: Double
        let action: String
        let result: String
        let pageIndex: Int
        let path: [CGPoint]
        let hits: [DiagnosticHit]
        let bounds: [CGRect]
        let stroke: InkStroke?
    }

    private(set) var events: [Event] = []
    private var sequence = 0
    @discardableResult
    func add(_ action: String, _ result: String, _ page: Int, path: [CGPoint] = [],
             hits: [DiagnosticHit] = [], bounds: [CGRect] = [], stroke: InkStroke? = nil) -> Int {
        sequence += 1
        if events.count >= 2000 { events.removeFirst(200) }
        events.append(Event(sequence: sequence, uptimeMS: ProcessInfo.processInfo.systemUptime * 1000,
                            action: action, result: result, pageIndex: page, path: path,
                            hits: hits, bounds: bounds, stroke: stroke))
        return sequence
    }
}

extension EditorViewModel {
    @MainActor func diagnosticArchive() async throws -> URL {
        let performance = InkDiagnostics.shared.report()
        let snapshot = ink, metadata = item, preferences = settings
        let pdf = diagnosticPDF
        let history = trace.events
        return try await Task.detached(priority: .userInitiated) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "Inf", negativeInfinity: "-Inf", nan: "NaN")
            let legend = """
            \(performance)
            笔记名 \(metadata.title)
            文件名 \(pdf?.lastPathComponent ?? "白板")
            events.json 按 sequence 升序，uptimeMS 为系统启动后毫秒，页码从 0 开始。
            坐标为页面或白板世界坐标，向右向下为正。hits 为每个命中对象的首个命中点，bounds 与 hits 一一对应。
            note.json 包含各层笔迹、文字、胶带和图片。笔迹 time 单位为秒，角度单位为弧度。
            """
            var entries: [AudioArchiveExporter.ZipEntry] = [
                .init(fileName: "diagnostics.txt", data: Data(legend.utf8)),
                .init(fileName: "events.json", data: try encoder.encode(history)),
                .init(fileName: "note.json", data: try encoder.encode(snapshot)),
                .init(fileName: "document.json", data: try encoder.encode(metadata)),
                .init(fileName: "tools.json", data: try encoder.encode(preferences))
            ]
            if let pdf {
                entries.append(.init(fileName: "source.pdf", data: try Data(contentsOf: pdf, options: .mappedIfSafe)))
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("InkPage-Diagnostics-\(UUID().uuidString).zip")
            try AudioArchiveExporter.writeZip(entries: entries, to: url)
            return url
        }.value
    }
}
