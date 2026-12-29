import AVFoundation
import Combine
import Foundation
import Speech

/// Notability-style audio notes evolved:
/// - Synchronized Note Replay + Tap-to-Listen (tap any written stroke to jump straight to that second)
/// - Key-point timeline bookmarks (during both recording & playback)
/// - Playback speeds (0.75x – 2.0x) with pitch preservation
/// - Real-time Voice Enhancement / Noise Reduction (hardware voiceChat capture + 3-band AVAudioEngine EQ)
/// - Free on-device offline Speech-to-Text (`Speech` framework) generating timestamped interactive transcripts.
final class AudioService: NSObject, ObservableObject {
    struct Recording: Identifiable, Equatable {
        var id: String { url.path }
        var url: URL
        var startedAt: Date
        var duration: TimeInterval
    }

    static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    /// Isolated high-frequency clock so ticking playbackTime / recordingElapsed
    /// NEVER forces EditorWorkspaceView.body or canvas views to rebuild 12x/sec!
    final class PlaybackClock: ObservableObject {
        @Published var playbackTime: TimeInterval = 0
        @Published var recordingElapsed: TimeInterval = 0
    }
    let clock = PlaybackClock()

    @Published var recordings: [Recording] = []
    @Published var isRecording = false
    @Published var playingURL: URL?
    @Published var isPaused = false
    @Published var hasFinishedPlayback = false
    @Published var playbackDuration: TimeInterval = 0
    @Published var playbackRate: Float = 1.0
    @Published var errorMessage: String?

    var playbackTime: TimeInterval {
        get { clock.playbackTime }
        set { clock.playbackTime = newValue }
    }
    var recordingElapsed: TimeInterval {
        get { clock.recordingElapsed }
        set { clock.recordingElapsed = newValue }
    }

    enum TuningPreset: String, CaseIterable, Identifiable {
        case standard = "默认"
        case vocalClarity = "人声清晰"
        case distantLecture = "教室远场"
        case cleanNoise = "深度降噪"
        var id: String { rawValue }
    }

    /// Voice enhancement / noise reduction toggle (applies live to playback EQ and to recording session).
    @Published var voiceEnhancementEnabled: Bool {
        didSet {
            UserDefaults.standard.set(voiceEnhancementEnabled, forKey: "audioVoiceEnhancement")
            updateEQState()
        }
    }

    /// Distant-voice volume boost (0.0 ... 1.0 -> 0 ... +14 dB real-time gain boost).
    @Published var volumeBoost: Double {
        didSet {
            UserDefaults.standard.set(volumeBoost, forKey: "audioVolumeBoost")
            updateEQState()
        }
    }

    /// 3-band Notability-style Audio Tuning EQ (-12 ... +12 dB).
    @Published var tuningBass: Double {
        didSet {
            UserDefaults.standard.set(tuningBass, forKey: "audioTuningBass")
            updateEQState()
        }
    }
    @Published var tuningMid: Double {
        didSet {
            UserDefaults.standard.set(tuningMid, forKey: "audioTuningMid")
            updateEQState()
        }
    }
    @Published var tuningTreble: Double {
        didSet {
            UserDefaults.standard.set(tuningTreble, forKey: "audioTuningTreble")
            updateEQState()
        }
    }

    /// Tap-to-Listen: managed in Settings → 笔记编辑器 (default true).
    var tapToListenEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "audioTapToListen") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "audioTapToListen")
            objectWillChange.send()
        }
    }

    /// Sidecar metadata keyed by `recording.id` (`url.path`): bookmarks & offline transcripts.
    @Published var metadataByID: [String: AudioRecordingMeta] = [:]
    /// Bookmarks dropped while an active recording is still in progress.
    @Published var liveRecordingBookmarks: [AudioBookmark] = []

    /// On-device Speech Recognition state.
    @Published var isTranscribing = false
    @Published var transcribingRecordingID: String?
    @Published private(set) var liveTranscript = ""
    private var capture: AVAudioEngine?
    private var liveTasks: [SFSpeechRecognitionTask] = []
    private var liveResults: [String: SFTranscription] = [:]
    private var pendingSpeech: [Recording] = []
    private var automaticLocales: [String] {
        var languages = ["zh-CN", "en-US"]
        if let preferred = Locale.preferredLanguages.first,
           !languages.contains(where: { $0.prefix(2) == preferred.prefix(2) }) {
            languages.append(preferred)
        }
        return languages
    }

    private static func score(_ result: SFTranscription) -> Double {
        let parts = result.segments
        let confidence = parts.reduce(0.0) { $0 + Double($1.confidence) }
        return confidence / Double(max(1, parts.count)) + min(0.05, Double(parts.count) * 0.003)
    }

    private func startLiveSpeech(_ url: URL) {
        liveTranscript = L10n("正在自动识别语言…")
        liveResults.removeAll()
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self, self.currentRecordingURL == url else { return }
                guard status == .authorized else {
                    self.liveTranscript = L10n("未获语音识别授权，录音仍在继续。")
                    return
                }
                self.attachSpeechInput(url)
            }
        }
    }

    private func attachSpeechInput(_ url: URL) {
        let inputEngine = AVAudioEngine()
        let input = inputEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            liveTranscript = L10n("实时转录不可用，将在录音结束后重试。")
            return
        }
        let requests = automaticLocales.compactMap { language -> SFSpeechAudioBufferRecognitionRequest? in
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)),
                  recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return nil }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, self.currentRecordingURL == url else { return }
                    if let result {
                        self.liveResults[language] = result.bestTranscription
                        self.liveTranscript = self.liveResults.values.max { Self.score($0) < Self.score($1) }?.formattedString ?? ""
                    } else if error != nil && self.liveResults.isEmpty {
                        self.liveTranscript = L10n("正在录音，结束后将自动补转。")
                    }
                }
            }
            liveTasks.append(task)
            return request
        }
        guard !requests.isEmpty else {
            liveTranscript = L10n("请下载设备端语音识别语言包，录音仍在继续。")
            return
        }
        capture = inputEngine
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            for request in requests { request.append(buffer) }
        }
        do { try inputEngine.start() }
        catch {
            stopLiveSpeech()
            liveTranscript = L10n("实时转录不可用，将在录音结束后重试。")
        }
    }

    private func stopLiveSpeech() {
        capture?.stop()
        capture?.inputNode.removeTap(onBus: 0)
        capture = nil
        liveTasks.forEach { $0.cancel() }
        liveTasks.removeAll()
    }

    @Published var transcriptStatusMessage: String?

    var currentPlayingRecording: Recording? {
        guard let playingURL else { return nil }
        return recordings.first { $0.url == playingURL }
    }

    var formattedPlaybackRate: String {
        if abs(playbackRate - 1.0) < 0.01 { return "1x" }
        if abs(playbackRate - 2.0) < 0.01 { return "2x" }
        if abs(playbackRate - 1.5) < 0.01 { return "1.5x" }
        if abs(playbackRate - 1.25) < 0.01 { return "1.25x" }
        if abs(playbackRate - 0.75) < 0.01 { return "0.75x" }
        return String(format: "%.2gx", playbackRate)
    }

    private let folder: URL
    private var recorder: AVAudioRecorder?
    private var currentRecordingURL: URL?
    private var currentRecordingStart: Date?
    private var timer: Timer?
    private var recordingTimer: Timer?

    // AVAudioEngine playback graph for real-time EQ noise reduction + pitch-preserving speed control
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let eqNode = AVAudioUnitEQ(numberOfBands: 5)
    private var engineConfigured = false
    private var activeAudioFile: AVAudioFile?
    private var seekBaseTime: TimeInterval = 0
    private var scheduleGeneration: Int = 0
    private var speechTask: SFSpeechRecognitionTask?

    init(folder: URL) {
        self.folder = folder
        self.voiceEnhancementEnabled = UserDefaults.standard.object(forKey: "audioVoiceEnhancement") as? Bool ?? true
        self.volumeBoost = UserDefaults.standard.double(forKey: "audioVolumeBoost")
        self.tuningBass = UserDefaults.standard.double(forKey: "audioTuningBass")
        self.tuningMid = UserDefaults.standard.double(forKey: "audioTuningMid")
        self.tuningTreble = UserDefaults.standard.double(forKey: "audioTuningTreble")
        super.init()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        configureEQBands()
        reload()
    }

    deinit {
        stopLiveSpeech()
        timer?.invalidate()
        recordingTimer?.invalidate()
        speechTask?.cancel()
        engine.stop()
    }

    func applyTuningPreset(_ preset: TuningPreset) {
        switch preset {
        case .standard:
            voiceEnhancementEnabled = false
            tuningBass = 0; tuningMid = 0; tuningTreble = 0
        case .vocalClarity:
            voiceEnhancementEnabled = true
            tuningBass = -3; tuningMid = 4.5; tuningTreble = 3.5
        case .distantLecture:
            voiceEnhancementEnabled = true
            tuningBass = -6; tuningMid = 6.5; tuningTreble = 4.5
            volumeBoost = max(volumeBoost, 0.72)
        case .cleanNoise:
            voiceEnhancementEnabled = true
            tuningBass = -8; tuningMid = 3.0; tuningTreble = -2.0
        }
    }

    private func configureEQBands() {
        // Band 0: High-pass filter @ 115 Hz — strips AC hum, desk bumps, and low rumble
        let hp = eqNode.bands[0]
        hp.filterType = .highPass
        hp.frequency = 115

        // Band 1: Low-shelf Bass tuning @ 220 Hz
        let bass = eqNode.bands[1]
        bass.filterType = .lowShelf
        bass.frequency = 220

        // Band 2: Parametric Vocal Midrange @ 1400 Hz
        let mid = eqNode.bands[2]
        mid.filterType = .parametric
        mid.frequency = 1400
        mid.bandwidth = 1.4

        // Band 3: Parametric Speech Clarity / Treble @ 3200 Hz
        let treble = eqNode.bands[3]
        treble.filterType = .parametric
        treble.frequency = 3200
        treble.bandwidth = 1.2

        // Band 4: Low-pass filter @ 7400 Hz — trims high-frequency ambient hiss
        let lp = eqNode.bands[4]
        lp.filterType = .lowPass
        lp.frequency = 7400

        updateEQState()
    }

    private func updateEQState() {
        let nr = voiceEnhancementEnabled
        eqNode.bands[0].bypass = !nr
        eqNode.bands[4].bypass = !nr

        eqNode.bands[1].gain = Float(tuningBass)
        eqNode.bands[1].bypass = abs(tuningBass) < 0.1

        let midGain = Float(tuningMid) + (nr ? 2.5 : 0)
        eqNode.bands[2].gain = midGain
        eqNode.bands[2].bypass = abs(midGain) < 0.1

        let trebleGain = Float(tuningTreble) + (nr ? 3.0 : 0)
        eqNode.bands[3].gain = trebleGain
        eqNode.bands[3].bypass = abs(trebleGain) < 0.1

        let boostDB = Float(max(0, min(1, volumeBoost)) * 14.0)
        eqNode.globalGain = boostDB
        let needsEQ = nr || boostDB > 0.1 || abs(tuningBass) >= 0.1 || abs(tuningMid) >= 0.1 || abs(tuningTreble) >= 0.1
        eqNode.bypass = !needsEQ
    }

    private func ensureEngineGraph(format: AVAudioFormat) {
        if engineConfigured {
            engine.stop()
            engine.disconnectNodeOutput(playerNode)
            engine.disconnectNodeOutput(timePitch)
            engine.disconnectNodeOutput(eqNode)
        } else {
            engine.attach(playerNode)
            engine.attach(timePitch)
            engine.attach(eqNode)
            engineConfigured = true
        }
        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: eqNode, format: format)
        engine.connect(eqNode, to: engine.mainMixerNode, format: format)
        timePitch.rate = playbackRate
        updateEQState()
    }

    // MARK: - Reload & Metadata Sidecar (.meta.json)

    func metadataURL(for recordingURL: URL) -> URL {
        recordingURL.deletingPathExtension().appendingPathExtension("meta.json")
    }

    func meta(for recording: Recording) -> AudioRecordingMeta {
        metadataByID[recording.id] ?? AudioRecordingMeta()
    }

    func bookmarks(for recording: Recording) -> [AudioBookmark] {
        meta(for: recording).bookmarks.sorted { $0.time < $1.time }
    }

    func transcript(for recording: Recording) -> [TranscriptSegment] {
        meta(for: recording).transcript
    }

    func activeTranscriptSegmentID(for recording: Recording) -> UUID? {
        guard playingURL == recording.url else { return nil }
        let segs = transcript(for: recording)
        let t = playbackTime
        if let exact = segs.first(where: { t >= $0.startTime && t <= $0.endTime + 0.15 }) {
            return exact.id
        }
        return segs.last(where: { $0.startTime <= t })?.id
    }

    private func loadMeta(for recordingURL: URL) -> AudioRecordingMeta {
        let mURL = metadataURL(for: recordingURL)
        guard let data = try? Data(contentsOf: mURL),
              let decoded = try? JSONDecoder().decode(AudioRecordingMeta.self, from: data) else {
            return AudioRecordingMeta()
        }
        return decoded
    }

    private func saveMeta(_ meta: AudioRecordingMeta, for recordingURL: URL) {
        metadataByID[recordingURL.path] = meta
        let mURL = metadataURL(for: recordingURL)
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: mURL, options: .atomic)
        }
    }

    private static let audioIOQueue = DispatchQueue(label: "com.lou.inkpage.audioIO", qos: .userInitiated)
    private var reloadGeneration: UInt64 = 0

    func reload() {
        reloadGeneration &+= 1
        let gen = reloadGeneration
        let targetFolder = folder
        let activeRecURL = currentRecordingURL
        Self.audioIOQueue.async { [weak self] in
            try? FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: targetFolder, includingPropertiesForKeys: nil)) ?? []
            var loadedMeta: [String: AudioRecordingMeta] = [:]
            let loadedRecordings: [Recording] = files
                .filter { $0.pathExtension.lowercased() == "m4a" && $0 != activeRecURL }
                .compactMap { url in
                    let stamp = url.deletingPathExtension().lastPathComponent
                    guard let interval = TimeInterval(stamp) else { return nil }
                    let asset = AVURLAsset(url: url)
                    let seconds = CMTimeGetSeconds(asset.duration)
                    let duration = seconds.isFinite && seconds > 0
                        ? seconds
                        : ((try? AVAudioPlayer(contentsOf: url))?.duration ?? 0)
                    let mURL = url.deletingPathExtension().appendingPathExtension("meta.json")
                    if let data = try? Data(contentsOf: mURL),
                       let decoded = try? JSONDecoder().decode(AudioRecordingMeta.self, from: data) {
                        loadedMeta[url.path] = decoded
                    } else {
                        loadedMeta[url.path] = AudioRecordingMeta()
                    }
                    return Recording(url: url,
                                     startedAt: Date(timeIntervalSince1970: interval),
                                     duration: max(0, duration))
                }
                .sorted { $0.startedAt > $1.startedAt }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reloadGeneration == gen else { return }
                self.recordings = loadedRecordings
                self.metadataByID = loadedMeta
            }
        }
    }

    // MARK: - Bookmarks (During Recording & Playback)

    @discardableResult
    func addBookmark(label: String? = nil) -> AudioBookmark? {
        if isRecording {
            let t = recordingElapsed
            let count = liveRecordingBookmarks.count + 1
            let title = (label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? label!.trimmingCharacters(in: .whitespacesAndNewlines)
                : L10nFormat("重点 %d", count)
            let mark = AudioBookmark(time: t, label: title)
            liveRecordingBookmarks.append(mark)
            return mark
        }
        guard let rec = currentPlayingRecording else { return nil }
        var currentMeta = meta(for: rec)
        let t = playbackTime
        let count = currentMeta.bookmarks.count + 1
        let title = (label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? label!.trimmingCharacters(in: .whitespacesAndNewlines)
            : L10nFormat("重点 %d", count)
        let mark = AudioBookmark(time: t, label: title)
        currentMeta.bookmarks.append(mark)
        currentMeta.bookmarks.sort { $0.time < $1.time }
        saveMeta(currentMeta, for: rec.url)
        return mark
    }

    func deleteBookmark(_ bookmarkID: UUID, for recording: Recording) {
        var currentMeta = meta(for: recording)
        currentMeta.bookmarks.removeAll { $0.id == bookmarkID }
        saveMeta(currentMeta, for: recording.url)
    }

    func renameBookmark(_ bookmarkID: UUID, to newLabel: String, for recording: Recording) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var currentMeta = meta(for: recording)
        if let idx = currentMeta.bookmarks.firstIndex(where: { $0.id == bookmarkID }) {
            currentMeta.bookmarks[idx].label = trimmed
            saveMeta(currentMeta, for: recording.url)
        }
    }

    func jump(to bookmark: AudioBookmark, in recording: Recording) {
        if playingURL != recording.url {
            startPlayback(recording, at: bookmark.time)
        } else {
            seek(to: bookmark.time)
            if isPaused { togglePausePlayback() }
        }
    }

    // MARK: - Recording

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            DispatchQueue.main.async {
                self.errorMessage = L10n("应用缺少麦克风权限描述（NSMicrophoneUsageDescription），请重新构建安装。")
                completion(false)
            }
            return
        }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        }
    }

    private func startRecording() {
        if playingURL != nil {
            stopPlayback()
        }
        requestMicPermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.errorMessage = L10n("没有麦克风权限，请在 iPad「设置 → 隐私与安全性 → 麦克风」中允许 Markable。")
                return
            }
            do {
                try FileManager.default.createDirectory(
                    at: self.folder, withIntermediateDirectories: true)
                let session = AVAudioSession.sharedInstance()
                let preferredMode: AVAudioSession.Mode = self.voiceEnhancementEnabled ? .voiceChat : .default
                do {
                    try session.setCategory(
                        .playAndRecord,
                        mode: preferredMode,
                        options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
                    )
                } catch {
                    try session.setCategory(.playAndRecord, mode: .default)
                }
                try session.setActive(true, options: [])

                let start = Date()
                let stamp = String(format: "%.3f", start.timeIntervalSince1970)
                let url = self.folder.appendingPathComponent("\(stamp).m4a")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: 44100.0,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
                ]
                let newRecorder = try AVAudioRecorder(url: url, settings: settings)
                newRecorder.delegate = self
                guard newRecorder.prepareToRecord(), newRecorder.record() else {
                    self.errorMessage = L10n("无法启动麦克风录音，请检查音频设备是否被占用。")
                    return
                }
                self.recorder = newRecorder
                self.currentRecordingURL = url
                self.currentRecordingStart = start
                self.liveRecordingBookmarks = []
                self.recordingElapsed = 0
                self.errorMessage = nil
                self.isRecording = true
                self.startLiveSpeech(url)
                self.recordingTimer?.invalidate()
                self.recordingTimer = Timer.scheduledTimer(
                    withTimeInterval: 0.25, repeats: true
                ) { [weak self] _ in
                    guard let self, let start = self.currentRecordingStart else { return }
                    self.recordingElapsed = Date().timeIntervalSince(start)
                }
            } catch {
                self.errorMessage = L10nFormat("录音启动失败：%@", error.localizedDescription)
            }
        }
    }

    func stopRecording() {
        let finished = currentRecordingURL
        stopLiveSpeech()
        recordingTimer?.invalidate()
        recordingTimer = nil
        recorder?.stop()
        recorder = nil
        if let recURL = currentRecordingURL, liveResults.isEmpty, !liveRecordingBookmarks.isEmpty {
            var meta = AudioRecordingMeta()
            meta.bookmarks = liveRecordingBookmarks.sorted { $0.time < $1.time }
            saveMeta(meta, for: recURL)
        }
        if let finished, let best = liveResults.max(by: { Self.score($0.value) < Self.score($1.value) }) {
            var meta = metadataByID[finished.path] ?? AudioRecordingMeta()
            meta.bookmarks = liveRecordingBookmarks.sorted { $0.time < $1.time }
            meta.transcript = Self.groupSegments(best.value)
            meta.transcriptLocale = best.key
            saveMeta(meta, for: finished)
        }
        liveResults.removeAll()
        currentRecordingURL = nil
        liveRecordingBookmarks = []
        isRecording = false
        recordingElapsed = 0
        currentRecordingStart = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        reload()
        if let finished, let recording = recordings.first(where: { $0.url == finished }) {
            transcribe(recording)
        }
    }

    // MARK: - Playback (AVAudioEngine + Real-time EQ Noise Reduction + Pitch-Preserving Speed)

    func togglePlayback(_ recording: Recording) {
        if isRecording {
            stopRecording()
        }
        if playingURL == recording.url {
            togglePausePlayback()
            return
        }
        startPlayback(recording, at: 0)
    }

    func startPlayback(_ recording: Recording, at startTime: TimeInterval = 0) {
        if isRecording { stopRecording() }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)

            let audioFile = try AVAudioFile(forReading: recording.url)
            let sampleRate = max(1, audioFile.processingFormat.sampleRate)
            let totalDuration = max(Double(audioFile.length) / sampleRate, recording.duration, 0.1)

            ensureEngineGraph(format: audioFile.processingFormat)
            if !engine.isRunning {
                try engine.start()
            }

            activeAudioFile = audioFile
            playingURL = recording.url
            playbackDuration = totalDuration
            isPaused = false
            hasFinishedPlayback = false
            errorMessage = nil

            scheduleFrom(time: min(max(0, startTime), max(0, totalDuration - 0.05)), autoPlay: true)
            startPlaybackTimer()
        } catch {
            errorMessage = L10nFormat("播放失败：%@", error.localizedDescription)
        }
    }

    private func scheduleFrom(time: TimeInterval, autoPlay: Bool) {
        guard let audioFile = activeAudioFile else { return }
        let sampleRate = max(1, audioFile.processingFormat.sampleRate)
        let totalFrames = audioFile.length
        let startFrame = min(max(0, AVAudioFramePosition(time * sampleRate)), max(0, totalFrames - 1))
        let remaining = AVAudioFrameCount(max(1, totalFrames - startFrame))

        scheduleGeneration += 1
        let gen = scheduleGeneration
        hasFinishedPlayback = false
        playerNode.stop()
        seekBaseTime = Double(startFrame) / sampleRate
        playbackTime = seekBaseTime

        playerNode.scheduleSegment(
            audioFile,
            startingFrame: startFrame,
            frameCount: remaining,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.scheduleGeneration == gen, !self.isPaused else { return }
                self.handlePlaybackFinished()
            }
        }
        if autoPlay {
            if !engine.isRunning { try? engine.start() }
            timePitch.rate = playbackRate
            playerNode.play()
            isPaused = false
        }
        publishReplay()
    }

    private func handlePlaybackFinished() {
        guard playingURL != nil else { return }
        scheduleGeneration += 1
        playerNode.stop()
        isPaused = true
        hasFinishedPlayback = true
        playbackTime = playbackDuration
        seekBaseTime = playbackDuration
        publishReplay()
    }

    private var currentEngineTime: TimeInterval {
        guard let audioFile = activeAudioFile else { return playbackTime }
        guard let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else {
            return seekBaseTime
        }
        let elapsed = Double(playerTime.sampleTime) / playerTime.sampleRate
        return min(max(0, seekBaseTime + elapsed), playbackDuration)
    }

    func togglePausePlayback() {
        guard playingURL != nil else { return }
        if !isPaused {
            let current = currentEngineTime
            playbackTime = current
            seekBaseTime = current
            playerNode.pause()
            isPaused = true
            publishReplay()
        } else {
            if hasFinishedPlayback || playbackTime >= max(0.05, playbackDuration - 0.05) {
                hasFinishedPlayback = false
                scheduleFrom(time: 0, autoPlay: true)
                return
            }
            if !engine.isRunning { try? engine.start() }
            timePitch.rate = playbackRate
            playerNode.play()
            isPaused = false
        }
    }

    func seek(to time: TimeInterval) {
        guard playingURL != nil, activeAudioFile != nil else { return }
        let clamped = min(max(0, time), max(0, playbackDuration - 0.02))
        let shouldPlay = !isPaused
        scheduleFrom(time: clamped, autoPlay: shouldPlay)
    }

    func skip(by delta: TimeInterval) {
        seek(to: playbackTime + delta)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        timePitch.rate = rate
    }

    func cyclePlaybackRate() {
        let rates = Self.supportedRates
        if let idx = rates.firstIndex(where: { abs($0 - playbackRate) < 0.04 }) {
            setPlaybackRate(rates[(idx + 1) % rates.count])
        } else {
            setPlaybackRate(1.0)
        }
    }

    /// Tap-to-Listen: given a stroke's timestamp, seeks the matching recording directly to that exact second
    /// (automatically starting playback of the matching recording if none is currently playing!).
    @discardableResult
    func seekToStrokeTimestamp(_ date: Date) -> Bool {
        if let current = currentPlayingRecording {
            let offset = date.timeIntervalSince(current.startedAt)
            if offset >= -0.5 && offset <= max(current.duration, playbackDuration) + 1.5 {
                let target = min(max(0, offset), max(0, playbackDuration - 0.05))
                if isPaused {
                    scheduleFrom(time: target, autoPlay: true)
                } else {
                    seek(to: target)
                }
                return true
            }
        }
        // Search all recordings for one that was recording when this stroke was written
        for rec in recordings {
            let offset = date.timeIntervalSince(rec.startedAt)
            if offset >= -0.5 && offset <= rec.duration + 1.5 {
                startPlayback(rec, at: max(0, offset))
                return true
            }
        }
        return false
    }

    // MARK: - Ink Replay Subject

    let replay = CurrentValueSubject<InkReplay?, Never>(nil)

    private func publishReplay() {
        guard let recording = currentPlayingRecording else { return }
        let t = isPaused ? playbackTime : currentEngineTime
        replay.send(InkReplay(start: recording.startedAt, duration: playbackDuration, elapsed: t))
    }

    private func startPlaybackTimer() {
        publishReplay()
        timer?.invalidate()
        let clock = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            guard let self, self.playingURL != nil, !self.isPaused else { return }
            let t = self.currentEngineTime
            self.publishReplay()
            if abs(self.playbackTime - t) >= 0.08 {
                self.playbackTime = t
            }
            if t >= self.playbackDuration - 0.02 {
                self.handlePlaybackFinished()
            }
        }
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
    }

    func stopPlayback() {
        scheduleGeneration += 1
        replay.send(nil)
        playerNode.stop()
        engine.stop()
        activeAudioFile = nil
        playingURL = nil
        isPaused = false
        hasFinishedPlayback = false
        playbackTime = 0
        playbackDuration = 0
        seekBaseTime = 0
        timer?.invalidate()
        timer = nil
    }

    func delete(_ recording: Recording) {
        if playingURL == recording.url { stopPlayback() }
        try? FileManager.default.removeItem(at: recording.url)
        try? FileManager.default.removeItem(at: metadataURL(for: recording.url))
        metadataByID.removeValue(forKey: recording.id)
        reload()
    }

    // MARK: - On-Device Offline Speech-to-Text (`Speech` framework)

    func transcribe(_ recording: Recording) {
        guard transcribingRecordingID != recording.id, !pendingSpeech.contains(recording) else { return }
        pendingSpeech.append(recording)
        nextSpeechJob()
    }

    private func nextSpeechJob() {
        guard !isTranscribing, !pendingSpeech.isEmpty else { return }
        let recording = pendingSpeech.removeFirst()
        isTranscribing = true
        transcribingRecordingID = recording.id
        transcriptStatusMessage = L10n("正在自动识别语言…")
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                if status == .authorized {
                    self.recognize(recording, languages: self.automaticLocales, best: nil)
                } else {
                    self.finishSpeech(L10n("请在系统设置中允许语音识别。"))
                }
            }
        }
    }

    private func finishSpeech(_ message: String?) {
        speechTask = nil
        isTranscribing = false
        transcribingRecordingID = nil
        transcriptStatusMessage = message
        nextSpeechJob()
    }

    private func recognize(_ recording: Recording, languages: [String], best: (String, SFTranscription)?) {
        guard recordings.contains(where: { $0.id == recording.id }) else { finishSpeech(nil); return }
        guard let language = languages.first else {
            guard let best else { finishSpeech(L10n("未识别到语音，请检查设备端语言包。")); return }
            var current = meta(for: recording)
            current.transcript = Self.groupSegments(best.1)
            current.transcriptLocale = best.0
            current.transcribedAt = Date()
            saveMeta(current, for: recording.url)
            finishSpeech(L10nFormat("转录完成 · %@", best.0))
            return
        }
        let rest = Array(languages.dropFirst())
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            recognize(recording, languages: rest, best: best)
            return
        }
        let request = SFSpeechURLRecognitionRequest(url: recording.url)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = true
        var completed = false
        speechTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard error != nil || result?.isFinal == true else { return }
            DispatchQueue.main.async {
                guard let self, !completed else { return }
                completed = true
                var winner = best
                if let candidate = result?.bestTranscription, !candidate.formattedString.isEmpty,
                   Self.score(candidate) > (best.map { Self.score($0.1) } ?? -1) {
                    winner = (language, candidate)
                }
                self.recognize(recording, languages: rest, best: winner)
            }
        }
    }

    /// Groups word-level `SFTranscriptionSegment`s into natural sentence/clause subtitle rows.
    private static func groupSegments(_ transcription: SFTranscription) -> [TranscriptSegment] {
        let raw = transcription.segments
        guard !raw.isEmpty else {
            let trimmed = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [TranscriptSegment(startTime: 0, duration: 2, text: trimmed)]
        }

        let isCJK = transcription.formattedString.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value)
        }
        let punctuation: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";"]
        var output: [TranscriptSegment] = []
        var bucket: [SFTranscriptionSegment] = []

        func flush() {
            guard let first = bucket.first, let last = bucket.last else { return }
            let joined: String
            if isCJK {
                joined = bucket.map(\.substring).joined()
            } else {
                joined = bucket.map(\.substring).joined(separator: " ")
            }
            let text = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let dur = max(0.3, (last.timestamp + last.duration) - first.timestamp)
                output.append(TranscriptSegment(startTime: first.timestamp, duration: dur, text: text))
            }
            bucket.removeAll(keepingCapacity: true)
        }

        for seg in raw {
            if let prev = bucket.last {
                let gap = seg.timestamp - (prev.timestamp + prev.duration)
                let span = (seg.timestamp + seg.duration) - bucket[0].timestamp
                let endsPunct = prev.substring.last.map { punctuation.contains($0) } ?? false
                if gap > 0.75 || span >= 9.0 || (endsPunct && span >= 2.2) {
                    flush()
                }
            }
            bucket.append(seg)
        }
        flush()
        return output
    }
}

extension AudioService: AVAudioRecorderDelegate {
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            if let error {
                self?.errorMessage = L10nFormat("录音编码错误：%@", error.localizedDescription)
            }
            self?.stopRecording()
        }
    }
}
