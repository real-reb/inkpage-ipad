import Darwin
import Foundation
import MetricKit
import UIKit

/// Nonisolated thread-safe storage and file URLs for `InkDiagnostics` so signal handlers,
/// MetricKit callbacks, `NSSetUncaughtExceptionHandler`, and detached export tasks can safely
/// access paths and locks without crossing `@MainActor` isolation.
private enum InkDiagStorage {
    static let actionRingCapacity = 800
    static let ioLock = NSLock()
    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let diagnosticsDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("InkPageDiagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var sessionMarkerURL: URL { diagnosticsDirectory.appendingPathComponent("session_state.json") }
    static var crashesURL: URL { diagnosticsDirectory.appendingPathComponent("crashes.json") }
    static var hitchesURL: URL { diagnosticsDirectory.appendingPathComponent("hitches.json") }
    static var metricsURL: URL { diagnosticsDirectory.appendingPathComponent("performance_metrics.json") }
    static var signalFileURL: URL { diagnosticsDirectory.appendingPathComponent("last_signal.txt") }
    static var metricKitURL: URL { diagnosticsDirectory.appendingPathComponent("metrickit_diagnostics.json") }

    /// Pre-allocated C path buffer used strictly inside async-signal-safe POSIX signal handler.
    static var signalPathCString: UnsafeMutablePointer<CChar>? = nil
    static var latestActionSnapshot: String = "app_launch"
    static var peakMemoryFootprintMB: Double = 0.0

    static func nowISO() -> String {
        isoFormatter.string(from: Date())
    }

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    static var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }
}


/// Persistent & session diagnostics: frame timings, main-thread hitches, crashes/unclean exits,
/// MetricKit payloads, memory footprint/peak, load timings, environment snapshots, and
/// 800-event ring-buffered user-operation breadcrumbs. No note content, ink, or source PDFs.
@MainActor
final class InkDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = InkDiagnostics()

    // MARK: - Persistent Diagnostic Models

    struct EnvironmentSnapshot: Codable {
        let screen: String         // "library" | "editor_note" | "editor_whiteboard" | "settings"
        let fileType: String       // "none" | "pdf" | "notebook" | "whiteboard"
        let operationState: String // "idle" | "browsing" | "editing" | "split_view" | "switcher" | "settings"
        let memoryMB: Double
        let peakMemoryMB: Double
    }

    struct ActionBreadcrumb: Codable {
        let timestamp: String
        let uptimeMS: Int
        let action: String
        let detail: String
        let environment: EnvironmentSnapshot
    }

    struct HitchRecord: Codable {
        let timestamp: String
        let uptimeMS: Int
        let kind: String // "frame_gap" | "navigation_gap" | "main_thread_stall"
        let durationMS: Int
        let lastAction: String
        let detail: String
        let environment: EnvironmentSnapshot
    }

    struct PerformanceMetric: Codable {
        let timestamp: String
        let uptimeMS: Int
        let metric: String // "note_init_load" | "whiteboard_init_load" | "memory_sample" | "stroke_session"
        let durationMS: Int
        let memoryMB: Double
        let peakMemoryMB: Double
        let detail: String
        let environment: EnvironmentSnapshot
    }

    struct CrashRecord: Codable {
        let id: String
        let timestamp: String
        let appVersion: String
        let appBuild: String
        let osVersion: String
        let kind: String // "ns_exception" | "signal" | "unclean_exit"
        let reason: String
        let stack: [String]
        let environment: EnvironmentSnapshot?
        let recentActions: [ActionBreadcrumb]
        let recentHitches: [HitchRecord]
    }

    private struct Manifest: Codable {
        let formatVersion: Int
        let generatedAt: String
        let appName: String
        let appVersion: String
        let appBuild: String
        let osVersion: String
        let deviceModel: String
        let screenResolution: String
        let maxHz: Int
        let lowPowerMode: Bool
        let thermalState: Int
        let currentMemoryMB: Double
        let peakMemoryMB: Double
        let crashCount: Int
        let hitchCount: Int
        let performanceMetricCount: Int
        let actionCount: Int
        let actionRingCapacity: Int
        let privacyNotice: String
        let files: [String]
    }

    private struct SessionMarker: Codable {
        let sessionID: String
        let startedAt: String
        let appVersion: String
        let appBuild: String
        let osVersion: String
        var cleanExit: Bool
        var lastUpdatedAt: String
        var environment: EnvironmentSnapshot?
        var recentActions: [ActionBreadcrumb]
        var recentHitches: [HitchRecord]
    }

    // MARK: - Session State (Nonisolated paths & locks live in InkDiagStorage)

    // MARK: - Session State

    private var rows: [String] = []
    private var actions: [ActionBreadcrumb] = []
    private var sessionHitches: [HitchRecord] = []
    private var currentScreen: String = "library"
    private var currentFileType: String = "none"
    private var currentOperationState: String = "idle"
    private var monitorsInstalled = false
    private var sessionID = UUID().uuidString
    private var sessionStartedAt = ""
    private var lastHitchRecordTime = 0.0
    private var watchdogTimer: DispatchSourceTimer?
    private let watchdogQueue = DispatchQueue(label: "InkPage.hitchWatchdog", qos: .utility)
    private var isAppForeground = true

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

    // MARK: - Memory Footprint (task_vm_info phys_footprint) & Environment

    nonisolated static func currentMemoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        let mb = Double(info.phys_footprint) / (1024.0 * 1024.0)
        let rounded = (mb * 10.0).rounded() / 10.0
        InkDiagStorage.ioLock.lock()
        if rounded > InkDiagStorage.peakMemoryFootprintMB {
            InkDiagStorage.peakMemoryFootprintMB = rounded
        }
        InkDiagStorage.ioLock.unlock()
        return rounded
    }

    nonisolated static func peakMemoryMB() -> Double {
        _ = currentMemoryFootprintMB()
        InkDiagStorage.ioLock.lock()
        defer { InkDiagStorage.ioLock.unlock() }
        return InkDiagStorage.peakMemoryFootprintMB
    }

    func updateEnvironment(screen: String? = nil, fileType: String? = nil, operationState: String? = nil) {
        if let screen { currentScreen = screen }
        if let fileType { currentFileType = fileType }
        if let operationState { currentOperationState = operationState }
    }

    func currentEnvironment() -> EnvironmentSnapshot {
        let mem = Self.currentMemoryFootprintMB()
        let peak = Self.peakMemoryMB()
        return EnvironmentSnapshot(
            screen: currentScreen,
            fileType: currentFileType,
            operationState: currentOperationState,
            memoryMB: mem,
            peakMemoryMB: peak
        )
    }

    // MARK: - Crash, Watchdog & MetricKit Setup

    func installCrashAndHitchMonitors() {
        guard !monitorsInstalled else { return }
        monitorsInstalled = true
        sessionStartedAt = InkDiagStorage.nowISO()

        // 1. Ingest any unclean exit / POSIX signal crash from the previous session first.
        ingestPreviousSessionCrashIfNeeded()

        // 2. Prepare async-signal-safe path and install exception + signal handlers.
        let pathStr = InkDiagStorage.signalFileURL.path
        InkDiagStorage.signalPathCString = strdup(pathStr)

        NSSetUncaughtExceptionHandler { exception in
            InkDiagnostics.persistUncaughtException(
                name: exception.name.rawValue,
                reason: exception.reason ?? "Unknown NSException",
                stack: exception.callStackSymbols
            )
        }

        let signals: [Int32] = [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP]
        for sig in signals {
            signal(sig) { signo in
                if let cPath = InkDiagStorage.signalPathCString {
                    let fd = Darwin.creat(cPath, mode_t(S_IRUSR | S_IWUSR))
                    if fd >= 0 {
                        var buf: [CChar] = [83, 73, 71, 61, 48, 48, 10] // "SIG=00\n"
                        let absSig = signo < 0 ? 0 : Int(signo)
                        buf[4] = CChar(48 + (absSig / 10) % 10)
                        buf[5] = CChar(48 + (absSig % 10))
                        _ = Darwin.write(fd, &buf, buf.count)
                        Darwin.close(fd)
                    }
                }
                Darwin.signal(signo, SIG_DFL)
                Darwin.raise(signo)
            }
        }

        // 3. Subscribe to Apple MetricKit for official crash & hang diagnostics.
        MXMetricManager.shared.add(self)

        // 4. Write active session marker & start lightweight main-thread hitch watchdog.
        recordAction("app_launch", detail: "v\(InkDiagStorage.appVersion) (\(InkDiagStorage.appBuild))", flushImmediately: true)
        startMainThreadWatchdog()
    }

    func handleScenePhaseChanged(isActive: Bool, isBackground: Bool) {
        isAppForeground = isActive
        if isBackground {
            recordAction("scene_background", detail: "", flushImmediately: false)
            persistSessionMarker(cleanExit: true)
        } else if isActive {
            recordAction("scene_active", detail: "", flushImmediately: false)
            persistSessionMarker(cleanExit: false)
        }
    }

    func recordAction(_ action: String, detail: String = "", flushImmediately: Bool = false) {
        let env = currentEnvironment()
        let crumb = ActionBreadcrumb(
            timestamp: InkDiagStorage.nowISO(),
            uptimeMS: Int(ProcessInfo.processInfo.systemUptime * 1000),
            action: action,
            detail: detail,
            environment: env
        )
        if actions.count >= InkDiagStorage.actionRingCapacity {
            actions.removeFirst(100)
        }
        actions.append(crumb)
        let summary = detail.isEmpty ? action : "\(action) (\(detail))"
        InkDiagStorage.ioLock.lock()
        InkDiagStorage.latestActionSnapshot = summary
        InkDiagStorage.ioLock.unlock()
        record("action \(summary) mem=\(env.memoryMB)MB")
        if flushImmediately || actions.count % 5 == 0 {
            persistSessionMarker(cleanExit: !isAppForeground)
        }
    }

    func recordPerformanceMetric(_ metric: String, durationMS: Int, detail: String = "") {
        let env = currentEnvironment()
        let entry = PerformanceMetric(
            timestamp: InkDiagStorage.nowISO(),
            uptimeMS: Int(ProcessInfo.processInfo.systemUptime * 1000),
            metric: metric,
            durationMS: durationMS,
            memoryMB: env.memoryMB,
            peakMemoryMB: env.peakMemoryMB,
            detail: detail,
            environment: env
        )
        record("perf \(metric) duration_ms=\(durationMS) mem=\(env.memoryMB)MB peak=\(env.peakMemoryMB)MB \(detail)")
        Self.appendPersistentMetric(entry)
    }

    private func recordHitch(kind: String, durationMS: Int, detail: String) {
        let now = CACurrentMediaTime()
        if kind != "main_thread_stall", now - lastHitchRecordTime < 0.25 { return }
        lastHitchRecordTime = now
        let lastAct: String = {
            InkDiagStorage.ioLock.lock()
            defer { InkDiagStorage.ioLock.unlock() }
            return InkDiagStorage.latestActionSnapshot
        }()
        let entry = HitchRecord(
            timestamp: InkDiagStorage.nowISO(),
            uptimeMS: Int(ProcessInfo.processInfo.systemUptime * 1000),
            kind: kind,
            durationMS: durationMS,
            lastAction: lastAct,
            detail: detail,
            environment: currentEnvironment()
        )
        if sessionHitches.count >= 250 { sessionHitches.removeFirst(50) }
        sessionHitches.append(entry)
        Self.appendPersistentHitch(entry)
    }

    private func startMainThreadWatchdog() {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.0, leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            _ = Self.currentMemoryFootprintMB()
            let sem = DispatchSemaphore(value: 0)
            let pingStart = CACurrentMediaTime()
            DispatchQueue.main.async {
                sem.signal()
            }
            if sem.wait(timeout: .now() + 0.25) == .timedOut {
                let finished = sem.wait(timeout: .now() + 4.0) == .success
                let elapsedMS = Int((CACurrentMediaTime() - pingStart) * 1000)
                let detail = finished ? "main_thread_recovered" : "main_thread_blocked_over_4s"
                Task { @MainActor [weak self] in
                    guard let self, self.isAppForeground else { return }
                    self.record("hitch main_thread_stall duration_ms=\(elapsedMS) \(detail)")
                    self.recordHitch(kind: "main_thread_stall", durationMS: elapsedMS, detail: detail)
                    self.persistSessionMarker(cleanExit: false)
                }
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    // MARK: - MetricKit Subscriber

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        InkDiagStorage.ioLock.lock()
        defer { InkDiagStorage.ioLock.unlock() }
        var existing: [String] = []
        if let data = try? Data(contentsOf: InkDiagStorage.metricKitURL),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            existing = decoded
        }
        for payload in payloads {
            if let str = String(data: payload.jsonRepresentation(), encoding: .utf8) {
                existing.append(str)
            }
        }
        if existing.count > 20 {
            existing.removeFirst(existing.count - 20)
        }
        if let data = try? JSONEncoder().encode(existing) {
            try? data.write(to: InkDiagStorage.metricKitURL, options: .atomic)
        }
    }

    // MARK: - Crash Ingestion & Persistence

    private func ingestPreviousSessionCrashIfNeeded() {
        InkDiagStorage.ioLock.lock()
        defer { InkDiagStorage.ioLock.unlock() }

        var signalInfo: String? = nil
        if let sigData = try? Data(contentsOf: InkDiagStorage.signalFileURL),
           let sigText = String(data: sigData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sigText.isEmpty {
            signalInfo = sigText
            try? FileManager.default.removeItem(at: InkDiagStorage.signalFileURL)
        }

        if let markerData = try? Data(contentsOf: InkDiagStorage.sessionMarkerURL),
           let prev = try? JSONDecoder().decode(SessionMarker.self, from: markerData) {
            if !prev.cleanExit || signalInfo != nil {
                var crashes = Self.loadCrashesLocked()
                let alreadyLogged = crashes.contains { $0.id == prev.sessionID }
                if !alreadyLogged {
                    let kind = signalInfo != nil ? "signal" : "unclean_exit"
                    let reason: String = {
                        if let signalInfo {
                            return "上次会话异常中断（\(signalInfo)）"
                        }
                        return "上次会话在前台未正常退出（可能发生闪退、内存超限或系统终止）"
                    }()
                    let record = CrashRecord(
                        id: prev.sessionID,
                        timestamp: prev.lastUpdatedAt,
                        appVersion: prev.appVersion,
                        appBuild: prev.appBuild,
                        osVersion: prev.osVersion,
                        kind: kind,
                        reason: reason,
                        stack: [],
                        environment: prev.environment,
                        recentActions: Array(prev.recentActions.suffix(50)),
                        recentHitches: Array(prev.recentHitches.suffix(25))
                    )
                    crashes.append(record)
                    if crashes.count > 40 { crashes.removeFirst(crashes.count - 40) }
                    Self.saveCrashesLocked(crashes)
                }
            }
        }
    }

    nonisolated private static func persistUncaughtException(name: String, reason: String, stack: [String]) {
        InkDiagStorage.ioLock.lock()
        defer { InkDiagStorage.ioLock.unlock() }
        var recentActions: [ActionBreadcrumb] = []
        var recentHitches: [HitchRecord] = []
        var env: EnvironmentSnapshot? = nil
        var sid = UUID().uuidString
        var ver = InkDiagStorage.appVersion
        var build = InkDiagStorage.appBuild
        var osVer = ProcessInfo.processInfo.operatingSystemVersionString
        if let data = try? Data(contentsOf: InkDiagStorage.sessionMarkerURL),
           let marker = try? JSONDecoder().decode(SessionMarker.self, from: data) {
            recentActions = Array(marker.recentActions.suffix(50))
            recentHitches = Array(marker.recentHitches.suffix(25))
            env = marker.environment
            sid = marker.sessionID
            ver = marker.appVersion
            build = marker.appBuild
            osVer = marker.osVersion
        }
        var crashes = loadCrashesLocked()
        crashes.removeAll { $0.id == sid }
        crashes.append(CrashRecord(
            id: sid,
            timestamp: InkDiagStorage.nowISO(),
            appVersion: ver,
            appBuild: build,
            osVersion: osVer,
            kind: "ns_exception",
            reason: "\(name): \(reason)",
            stack: stack,
            environment: env,
            recentActions: recentActions,
            recentHitches: recentHitches
        ))
        if crashes.count > 40 { crashes.removeFirst(crashes.count - 40) }
        saveCrashesLocked(crashes)
    }

    private func persistSessionMarker(cleanExit: Bool) {
        let marker = SessionMarker(
            sessionID: sessionID,
            startedAt: sessionStartedAt.isEmpty ? InkDiagStorage.nowISO() : sessionStartedAt,
            appVersion: InkDiagStorage.appVersion,
            appBuild: InkDiagStorage.appBuild,
            osVersion: UIDevice.current.systemVersion,
            cleanExit: cleanExit,
            lastUpdatedAt: InkDiagStorage.nowISO(),
            environment: currentEnvironment(),
            recentActions: Array(actions.suffix(60)),
            recentHitches: Array(sessionHitches.suffix(25))
        )
        InkDiagStorage.ioLock.lock()
        defer { InkDiagStorage.ioLock.unlock() }
        if let data = try? JSONEncoder().encode(marker) {
            try? data.write(to: InkDiagStorage.sessionMarkerURL, options: .atomic)
        }
    }

    nonisolated private static func loadCrashesLocked() -> [CrashRecord] {
        guard let data = try? Data(contentsOf: InkDiagStorage.crashesURL),
              let decoded = try? JSONDecoder().decode([CrashRecord].self, from: data) else { return [] }
        return decoded
    }

    nonisolated private static func saveCrashesLocked(_ crashes: [CrashRecord]) {
        if let data = try? JSONEncoder().encode(crashes) {
            try? data.write(to: InkDiagStorage.crashesURL, options: .atomic)
        }
    }

    nonisolated private static func loadHitchesLocked() -> [HitchRecord] {
        guard let data = try? Data(contentsOf: InkDiagStorage.hitchesURL),
              let decoded = try? JSONDecoder().decode([HitchRecord].self, from: data) else { return [] }
        return decoded
    }

    nonisolated private static func appendPersistentHitch(_ hitch: HitchRecord) {
        InkDiagStorage.ioLock.lock()
        defer { InkDiagStorage.ioLock.unlock() }
        var all = loadHitchesLocked()
        all.append(hitch)
        if all.count > 250 { all.removeFirst(all.count - 250) }
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: InkDiagStorage.hitchesURL, options: .atomic)
        }
    }

    nonisolated private static func loadMetricsLocked() -> [PerformanceMetric] {
        guard let data = try? Data(contentsOf: InkDiagStorage.metricsURL),
              let decoded = try? JSONDecoder().decode([PerformanceMetric].self, from: data) else { return [] }
        return decoded
    }

    nonisolated private static func appendPersistentMetric(_ metric: PerformanceMetric) {
        InkDiagStorage.ioLock.lock()
        defer { InkDiagStorage.ioLock.unlock() }
        var all = loadMetricsLocked()
        all.append(metric)
        if all.count > 300 { all.removeFirst(all.count - 300) }
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: InkDiagStorage.metricsURL, options: .atomic)
        }
    }


    // MARK: - Public Summary & Structured ZIP Export for Settings -> 关于应用

    func summaryCounts() -> (crashes: Int, hitches: Int, metrics: Int, actions: Int, peakMemoryMB: Double) {
        InkDiagStorage.ioLock.lock()
        let c = Self.loadCrashesLocked().count
        let h = Self.loadHitchesLocked().count
        let m = Self.loadMetricsLocked().count
        InkDiagStorage.ioLock.unlock()
        return (c, h, m, actions.count, Self.peakMemoryMB())
    }

    func clearPersistentRecords() {
        InkDiagStorage.ioLock.lock()
        try? FileManager.default.removeItem(at: InkDiagStorage.crashesURL)
        try? FileManager.default.removeItem(at: InkDiagStorage.hitchesURL)
        try? FileManager.default.removeItem(at: InkDiagStorage.metricsURL)
        try? FileManager.default.removeItem(at: InkDiagStorage.metricKitURL)
        InkDiagStorage.ioLock.unlock()
        sessionHitches.removeAll(keepingCapacity: true)
        rows.removeAll(keepingCapacity: true)
        persistSessionMarker(cleanExit: !isAppForeground)
    }

    func exportAppDiagnosticsArchive() async throws -> URL {
        persistSessionMarker(cleanExit: !isAppForeground)
        let sessionPerf = report()
        let currentActions = actions
        let deviceModel = UIDevice.current.model
        let osVersion = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        let screenSize = UIScreen.main.nativeBounds.size
        let screenRes = "\(Int(screenSize.width))x\(Int(screenSize.height))"
        let maxHz = UIScreen.main.maximumFramesPerSecond
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        let curMem = Self.currentMemoryFootprintMB()
        let peakMem = Self.peakMemoryMB()
        let ver = InkDiagStorage.appVersion
        let build = InkDiagStorage.appBuild

        return try await Task.detached(priority: .userInitiated) {
            InkDiagStorage.ioLock.lock()
            let crashes = Self.loadCrashesLocked()
            let hitches = Self.loadHitchesLocked()
            let metrics = Self.loadMetricsLocked()
            let metricKitData = try? Data(contentsOf: InkDiagStorage.metricKitURL)
            InkDiagStorage.ioLock.unlock()

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

            var summaryLines: [String] = [
                "Markable / InkPage 诊断报告",
                "生成时间: \(InkDiagStorage.nowISO())",
                "应用版本: \(ver) (Build \(build))",
                "设备环境: \(deviceModel) · \(osVersion) · \(screenRes) @ \(maxHz)Hz",
                "内存占用: 当前 \(curMem) MB · 本次会话峰值 \(peakMem) MB",
                "崩溃/异常退出记录: \(crashes.count) 条",
                "卡顿/掉帧记录: \(hitches.count) 条",
                "性能指标采样: \(metrics.count) 条",
                "操作轨迹（环形缓冲上限 \(InkDiagStorage.actionRingCapacity)）: \(currentActions.count) 条",
                ""
            ]

            if let latest = crashes.last {
                summaryLines.append("=== 最近一次崩溃 / 异常退出 ===")
                summaryLines.append("时间: \(latest.timestamp) | 类型: \(latest.kind) | 版本: \(latest.appVersion) (\(latest.appBuild))")
                summaryLines.append("原因: \(latest.reason)")
                if let env = latest.environment {
                    summaryLines.append("崩溃时环境: screen=\(env.screen) fileType=\(env.fileType) state=\(env.operationState) mem=\(env.memoryMB)MB peak=\(env.peakMemoryMB)MB")
                }
                if !latest.recentActions.isEmpty {
                    summaryLines.append("崩溃前最后操作:")
                    for act in latest.recentActions.suffix(20) {
                        summaryLines.append("  [\(act.timestamp)] \(act.action) \(act.detail) (screen=\(act.environment.screen), mem=\(act.environment.memoryMB)MB)")
                    }
                }
                if !latest.stack.isEmpty {
                    summaryLines.append("堆栈前 20 帧:")
                    for frame in latest.stack.prefix(20) {
                        summaryLines.append("  \(frame)")
                    }
                }
                summaryLines.append("")
            }

            if !hitches.isEmpty {
                summaryLines.append("=== 最近卡顿 / 掉帧记录（最多展示 25 条）===")
                for h in hitches.suffix(25) {
                    summaryLines.append("  [\(h.timestamp)] \(h.kind) \(h.durationMS)ms | 操作: \(h.lastAction) | screen=\(h.environment.screen) mem=\(h.environment.memoryMB)MB | \(h.detail)")
                }
                summaryLines.append("")
            }

            if !metrics.isEmpty {
                summaryLines.append("=== 最近性能记录（最多展示 20 条）===")
                for m in metrics.suffix(20) {
                    summaryLines.append("  [\(m.timestamp)] \(m.metric) \(m.durationMS)ms | mem=\(m.memoryMB)MB peak=\(m.peakMemoryMB)MB | \(m.detail)")
                }
                summaryLines.append("")
            }

            if !currentActions.isEmpty {
                summaryLines.append("=== 当前会话最近操作（最多展示 30 条）===")
                for act in currentActions.suffix(30) {
                    summaryLines.append("  [\(act.timestamp)] \(act.action) \(act.detail) [\(act.environment.screen)/\(act.environment.fileType)]")
                }
            }

            var entries: [AudioArchiveExporter.ZipEntry] = [
                .init(fileName: "summary.txt", data: Data(summaryLines.joined(separator: "\n").utf8)),
                .init(fileName: "crash/crashes.json", data: try encoder.encode(crashes)),
                .init(fileName: "performance/hitches.json", data: try encoder.encode(hitches)),
                .init(fileName: "performance/metrics.json", data: try encoder.encode(metrics)),
                .init(fileName: "performance/frame_timings.txt", data: Data(sessionPerf.utf8)),
                .init(fileName: "events/actions.json", data: try encoder.encode(currentActions))
            ]
            if let metricKitData, !metricKitData.isEmpty {
                entries.append(.init(fileName: "crash/metrickit_diagnostics.json", data: metricKitData))
            }

            let fileList = ["manifest.json"] + entries.map(\.fileName)
            let manifest = Manifest(
                formatVersion: 2,
                generatedAt: InkDiagStorage.nowISO(),
                appName: "Markable (InkPage)",
                appVersion: ver,
                appBuild: build,
                osVersion: osVersion,
                deviceModel: deviceModel,
                screenResolution: screenRes,
                maxHz: maxHz,
                lowPowerMode: lowPower,
                thermalState: thermal,
                currentMemoryMB: curMem,
                peakMemoryMB: peakMem,
                crashCount: crashes.count,
                hitchCount: hitches.count,
                performanceMetricCount: metrics.count,
                actionCount: currentActions.count,
                actionRingCapacity: InkDiagStorage.actionRingCapacity,
                privacyNotice: "No note body text, handwriting strokes, or source PDF files are included.",
                files: fileList
            )
            entries.insert(.init(fileName: "manifest.json", data: try encoder.encode(manifest)), at: 0)

            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Markable-Diagnostics-\(stamp.string(from: Date())).zip")
            try AudioArchiveExporter.writeZip(entries: entries, to: url)
            return url
        }.value
    }

    // MARK: - Frame & Navigation Timing (Existing Session Profiler)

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
            if gap > 1.5 * budget {
                let detail = "zoom=\(Int(navigation.zoom*100))% board=\(navigation.board) peak_draw_us=\(Int(renderMax*1e6))"
                record("navigation gap_us=\(Int(gap*1e6)) \(detail)")
                if gap >= 0.035 {
                    recordHitch(kind: "navigation_gap", durationMS: Int(gap * 1000), detail: detail)
                }
            }
            if now - navigation.last > 0.12 { finishNavigation() }
        } else if gap >= 0.035 {
            recordHitch(kind: "frame_gap", durationMS: Int(gap * 1000), detail: "peak_draw_us=\(Int(renderMax*1e6))")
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
        if rows.count >= 1200 { rows.removeFirst(200) }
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
        lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) peakMemMB=\(Self.peakMemoryMB())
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
