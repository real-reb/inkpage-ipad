import AVFoundation
import Foundation

/// Notability-style audio notes: record while writing, play back later.
/// Each recording file name carries its start time so playback can highlight
/// strokes written up to the current playback moment (audio sync).
final class AudioService: NSObject, ObservableObject {
    struct Recording: Identifiable, Equatable {
        var id: String { url.path }
        var url: URL
        var startedAt: Date
        var duration: TimeInterval
    }

    @Published var recordings: [Recording] = []
    @Published var isRecording = false
    @Published var playingURL: URL?
    @Published var playbackTime: TimeInterval = 0
    @Published var errorMessage: String?

    private let folder: URL
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var currentRecordingStart: Date?

    init(folder: URL) {
        self.folder = folder
        super.init()
        reload()
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)) ?? []
        recordings = files
            .filter { $0.pathExtension == "m4a" }
            .compactMap { url in
                let stamp = url.deletingPathExtension().lastPathComponent
                guard let interval = TimeInterval(stamp) else { return nil }
                let duration = (try? AVAudioPlayer(contentsOf: url))?.duration ?? 0
                return Recording(url: url,
                                 startedAt: Date(timeIntervalSince1970: interval),
                                 duration: duration)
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

    private func startRecording() {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                guard granted else {
                    self.errorMessage = "没有麦克风权限，请在系统设置里允许 Markability 使用麦克风。"
                    return
                }
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playAndRecord, mode: .default,
                                            options: [.defaultToSpeaker])
                    try session.setActive(true)
                    let start = Date()
                    let url = self.folder.appendingPathComponent(
                        "\(Int(start.timeIntervalSince1970)).m4a")
                    let settings: [String: Any] = [
                        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                        AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
                    ]
                    self.recorder = try AVAudioRecorder(url: url, settings: settings)
                    self.recorder?.record()
                    self.currentRecordingStart = start
                    self.isRecording = true
                } catch {
                    self.errorMessage = "录音启动失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func stopRecording() {
        recorder?.stop()
        recorder = nil
        isRecording = false
        currentRecordingStart = nil
        reload()
    }

    func togglePlayback(_ recording: Recording) {
        if playingURL == recording.url {
            stopPlayback()
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            player = try AVAudioPlayer(contentsOf: recording.url)
            player?.delegate = self
            player?.play()
            playingURL = recording.url
            playbackTime = 0
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self, let player = self.player else { return }
                self.playbackTime = player.currentTime
            }
        } catch {
            errorMessage = "播放失败：\(error.localizedDescription)"
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playingURL = nil
        playbackTime = 0
        timer?.invalidate()
        timer = nil
    }

    /// Date up to which strokes should glow during sync playback.
    func highlightDate() -> Date? {
        guard let playingURL,
              let recording = recordings.first(where: { $0.url == playingURL }) else {
            return nil
        }
        return recording.startedAt.addingTimeInterval(playbackTime)
    }

    func delete(_ recording: Recording) {
        if playingURL == recording.url { stopPlayback() }
        try? FileManager.default.removeItem(at: recording.url)
        reload()
    }
}

extension AudioService: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.stopPlayback()
        }
    }
}
