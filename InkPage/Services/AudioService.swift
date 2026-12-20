import Combine
import AVFoundation
import Foundation

/// Notability-style audio notes: record while writing, play back with Note Replay.
/// Supports pause/resume, timeline scrubbing, ±10s skip, and Notability playback speeds (0.7x–2.0x).
final class AudioService: NSObject, ObservableObject {
    struct Recording: Identifiable, Equatable {
        var id: String { url.path }
        var url: URL
        var startedAt: Date
        var duration: TimeInterval
    }

    static let supportedRates: [Float] = [0.7, 1.0, 1.25, 1.5, 2.0]

    @Published var recordings: [Recording] = []
    @Published var isRecording = false
    @Published var playingURL: URL?
    @Published var isPaused = false
    @Published var playbackTime: TimeInterval = 0
    @Published var playbackDuration: TimeInterval = 0
    @Published var playbackRate: Float = 1.0
    @Published var recordingElapsed: TimeInterval = 0
    @Published var errorMessage: String?

    var currentPlayingRecording: Recording? {
        guard let playingURL else { return nil }
        return recordings.first { $0.url == playingURL }
    }

    var formattedPlaybackRate: String {
        if abs(playbackRate - 1.0) < 0.01 { return "1x" }
        if abs(playbackRate - 2.0) < 0.01 { return "2x" }
        if abs(playbackRate - 1.5) < 0.01 { return "1.5x" }
        if abs(playbackRate - 0.7) < 0.01 { return "0.7x" }
        return String(format: "%.2gx", playbackRate)
    }

    private let folder: URL
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var recordingTimer: Timer?
    private var currentRecordingStart: Date?

    init(folder: URL) {
        self.folder = folder
        super.init()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
    }

    deinit {
        timer?.invalidate()
        recordingTimer?.invalidate()
    }

    func reload() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)) ?? []
        recordings = files
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .compactMap { url in
                let stamp = url.deletingPathExtension().lastPathComponent
                guard let interval = TimeInterval(stamp) else { return nil }
                let asset = AVURLAsset(url: url)
                let seconds = CMTimeGetSeconds(asset.duration)
                let duration = seconds.isFinite && seconds > 0
                    ? seconds
                    : ((try? AVAudioPlayer(contentsOf: url))?.duration ?? 0)
                return Recording(url: url,
                                 startedAt: Date(timeIntervalSince1970: interval),
                                 duration: max(0, duration))
            }
            .sorted { $0.startedAt > $1.startedAt }
    }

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
                self.errorMessage = "应用缺少麦克风权限描述（NSMicrophoneUsageDescription），请重新构建安装。"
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
                self.errorMessage = "没有麦克风权限，请在 iPad「设置 → 隐私与安全性 → 麦克风」中允许 Markable。"
                return
            }
            do {
                try FileManager.default.createDirectory(
                    at: self.folder, withIntermediateDirectories: true)
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(
                        .playAndRecord,
                        mode: .default,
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
                    self.errorMessage = "无法启动麦克风录音，请检查音频设备是否被占用。"
                    return
                }
                self.recorder = newRecorder
                self.currentRecordingStart = start
                self.recordingElapsed = 0
                self.errorMessage = nil
                self.isRecording = true
                self.recordingTimer?.invalidate()
                self.recordingTimer = Timer.scheduledTimer(
                    withTimeInterval: 0.25, repeats: true
                ) { [weak self] _ in
                    guard let self, let start = self.currentRecordingStart else { return }
                    self.recordingElapsed = Date().timeIntervalSince(start)
                }
            } catch {
                self.errorMessage = "录音启动失败：\(error.localizedDescription)"
            }
        }
    }

    func stopRecording() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        recordingElapsed = 0
        currentRecordingStart = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        reload()
    }

    func togglePlayback(_ recording: Recording) {
        if isRecording {
            stopRecording()
        }
        if playingURL == recording.url {
            togglePausePlayback()
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            let newPlayer = try AVAudioPlayer(contentsOf: recording.url)
            newPlayer.delegate = self
            newPlayer.enableRate = true
            newPlayer.rate = playbackRate
            newPlayer.prepareToPlay()
            newPlayer.play()
            player = newPlayer
            playingURL = recording.url
            isPaused = false
            playbackTime = 0
            playbackDuration = max(newPlayer.duration, recording.duration, 0.1)
            errorMessage = nil
            startPlaybackTimer()
        } catch {
            errorMessage = "播放失败：\(error.localizedDescription)"
        }
    }

    func togglePausePlayback() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            publishReplay()
            isPaused = true
        } else {
            player.rate = playbackRate
            player.play()
            isPaused = false
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = min(max(0, time), max(0, player.duration))
        player.currentTime = clamped
        playbackTime = clamped
        publishReplay()
    }

    func skip(by delta: TimeInterval) {
        seek(to: playbackTime + delta)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        if let player {
            player.enableRate = true
            player.rate = rate
        }
    }

    func cyclePlaybackRate() {
        let rates = Self.supportedRates
        if let idx = rates.firstIndex(where: { abs($0 - playbackRate) < 0.05 }) {
            setPlaybackRate(rates[(idx + 1) % rates.count])
        } else {
            setPlaybackRate(1.0)
        }
    }

    let replay = CurrentValueSubject<InkReplay?, Never>(nil)

    private func publishReplay() {
        guard let recording = currentPlayingRecording, let player else { return }
        replay.send(InkReplay(start: recording.startedAt, duration: player.duration, elapsed: player.currentTime))
    }

    private func startPlaybackTimer() {
        publishReplay()
        timer?.invalidate()
        let clock = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self, let player = self.player, player.isPlaying else { return }
            self.publishReplay()
            if abs(self.playbackTime - player.currentTime) >= 0.12 {
                self.playbackTime = player.currentTime
            }
        }
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
    }

    func stopPlayback() {
        replay.send(nil)
        player?.stop()
        player = nil
        playingURL = nil
        isPaused = false
        playbackTime = 0
        playbackDuration = 0
        timer?.invalidate()
        timer = nil
    }

    func delete(_ recording: Recording) {
        if playingURL == recording.url { stopPlayback() }
        try? FileManager.default.removeItem(at: recording.url)
        reload()
    }
}

extension AudioService: AVAudioPlayerDelegate, AVAudioRecorderDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.stopPlayback()
        }
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            if let error {
                self?.errorMessage = "录音编码错误：\(error.localizedDescription)"
            }
            self?.stopRecording()
        }
    }
}
