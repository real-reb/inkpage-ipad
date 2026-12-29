import SwiftUI

/// Notability-style clean Audio Popover (Screenshot 1):
/// Recordings list + Playback Settings (Audio Tuning / Playback Speed) + Volume Boost slider ("放大自远处录制的音频").
/// Noise reduction, bookmarks, and transcript live cleanly in the playback bar & collapsible right sidebar.
struct AudioNotesView: View {
    @ObservedObject var audio: AudioService
    @Environment(\.dismiss) private var dismiss
    var onOpenTranscript: (() -> Void)? = nil

    @State private var armedID: String?
    @State private var pendingDeletion: AudioService.Recording?
    @State private var suppressWarning = false
    @AppStorage("skipRecordingDeletionWarning") private var skipWarning = false
    @State private var isEditingList = false

    private var rateDisplayName: String {
        abs(audio.playbackRate - 1.0) < 0.02 ? L10n("正常") : audio.formattedPlaybackRate
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Record / Stop Pill
                    Button {
                        audio.toggleRecording()
                    } label: {
                        AudioRecordButtonLabel(isRecording: audio.isRecording, clock: audio.clock)
                    }
                    .buttonStyle(.plain)

                    if let error = audio.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    // Recordings list (clean Notability cards)
                    if !audio.recordings.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(Array(audio.recordings.enumerated()), id: \.element.id) { idx, recording in
                                let isPlayingThis = audio.playingURL == recording.url && !audio.isPaused && !audio.hasFinishedPlayback
                                let number = audio.recordings.count - idx
                                HStack(spacing: 12) {
                                    if isEditingList {
                                        Button(role: .destructive) {
                                            withAnimation { armedID = armedID == recording.id ? nil : recording.id }
                                        } label: {
                                            Image(systemName: "minus.circle.fill")
                                                .font(.title3)
                                                .foregroundStyle(.red)
                                        }
                                        .buttonStyle(.plain)
                                    } else {
                                        Image(systemName: isPlayingThis ? "pause.circle" : "play.circle")
                                            .font(.title2)
                                            .foregroundStyle(isPlayingThis ? Color.markAccent : .primary)
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("录音 \(number)")
                                            .font(.subheadline.weight(.semibold))
                                        Text("\(max(1, Int(round(recording.duration))))秒  \(recording.startedAt.formatted(date: .numeric, time: .shortened))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.trailing, armedID == recording.id ? 84 : 0)
                                .offset(x: armedID == recording.id ? -34 : 0)
                                .overlay(alignment: .trailing) {
                                    if armedID == recording.id {
                                        Button("确认删除？") {
                                            if skipWarning {
                                                armedID = nil
                                                audio.delete(recording)
                                            } else {
                                                suppressWarning = false
                                                pendingDeletion = recording
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.red)
                                        .transition(.move(edge: .trailing))
                                    }
                                }
                                .clipped()
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .background(Color(uiColor: .secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if armedID == recording.id { withAnimation { armedID = nil } }
                                    else if !isEditingList {
                                        audio.togglePlayback(recording)
                                        if !audio.isPaused { dismiss() }
                                    }
                                }
                            }
                        }
                    } else {
                        Text("暂无录音。点击上方「开始新录音」，录音时书写的笔迹将自动与音频同步。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    // 回放设置 (Playback Settings — matching Screenshot 1)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("回放设置")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.leading, 4)

                        VStack(spacing: 0) {
                            NavigationLink {
                                AudioTuningView(audio: audio)
                            } label: {
                                HStack {
                                    Text("调谐")
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if audio.voiceEnhancementEnabled {
                                        Text("已调谐")
                                            .font(.caption)
                                            .foregroundStyle(Color.markAccent)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 13)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Divider().padding(.leading, 14)

                            Menu {
                                ForEach(AudioService.supportedRates, id: \.self) { rate in
                                    Button {
                                        audio.setPlaybackRate(rate)
                                    } label: {
                                        let label = abs(rate - 1.0) < 0.02 ? L10n("正常 (1.0x)") : String(format: "%.2gx", rate)
                                        if abs(audio.playbackRate - rate) < 0.04 {
                                            Label(label, systemImage: "checkmark")
                                        } else {
                                            Text(label)
                                        }
                                    }
                                }
                            } label: {
                                HStack {
                                    Text("回放速度")
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(rateDisplayName)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 13)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if let onOpenTranscript {
                                Divider().padding(.leading, 14)
                                Button {
                                    dismiss()
                                    onOpenTranscript()
                                } label: {
                                    HStack {
                                        Text("查看转录字幕侧栏")
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "sidebar.right")
                                            .font(.subheadline)
                                            .foregroundStyle(Color.markAccent)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 13)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .background(Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    // 音量增强 (Distant Voice Volume Boost — matching Screenshot 1)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("音量增强")
                                .font(.subheadline.weight(.semibold))
                                .padding(.leading, 4)
                            Spacer()
                            if audio.volumeBoost > 0.02 {
                                Text("+\(Int(round(audio.volumeBoost * 14))) dB")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(Color.markAccent)
                            }
                        }

                        HStack(spacing: 12) {
                            Image(systemName: "speaker.wave.1")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Slider(value: $audio.volumeBoost, in: 0...1)
                                .tint(Color.markAccent)
                            Image(systemName: "speaker.wave.3")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        Text("放大自远处录制的音频")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 4)
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("录音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if !audio.recordings.isEmpty {
                        Button(LocalizedStringKey(isEditingList ? "完成" : "编辑")) {
                            armedID = nil
                            isEditingList.toggle()
                        }
                    }
                }
            }
        }
        .sheet(item: $pendingDeletion, onDismiss: { armedID = nil }) { recording in
            VStack(spacing: 22) {
                Text("录音删除后不可恢复，是否继续？").font(.headline)
                Toggle("以后不再弹出", isOn: $suppressWarning)
                HStack {
                    Button("取消") { pendingDeletion = nil }
                    Spacer()
                    Button("继续", role: .destructive) {
                        skipWarning = suppressWarning
                        pendingDeletion = nil
                        audio.delete(recording)
                    }.buttonStyle(.borderedProminent).tint(.red)
                }
            }.padding(28).presentationDetents([.height(240)])
        }
        .tint(Color.markAccent)
        .appLocaleScope()
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct AudioRecordButtonLabel: View {
    let isRecording: Bool
    @ObservedObject var clock: AudioService.PlaybackClock

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isRecording ? "stop.circle.fill" : "record.circle")
                .font(.body.weight(.semibold))
            if isRecording {
                Text("停止录音（\(String(format: "%02d:%02d", max(0, Int(clock.recordingElapsed)) / 60, max(0, Int(clock.recordingElapsed)) % 60))）")
                    .font(.subheadline.weight(.semibold))
            } else {
                Text("开始新录音")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 11)
        .background(isRecording ? Color.red : Color.markButton,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .foregroundStyle(.white)
    }
}

// MARK: - Audio Tuning Subview (调谐: Presets + Noise Reduction + 3-Band EQ)

struct AudioTuningView: View {
    @ObservedObject var audio: AudioService

    var body: some View {
        Form {
            Section("快捷场景预设") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(AudioService.TuningPreset.allCases) { preset in
                        Button {
                            audio.applyTuningPreset(preset)
                        } label: {
                            Text(LocalizedStringKey(preset.rawValue))
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(Color.markAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(Color.markAccent)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                Toggle("人声降噪（滤除环境底噪与嘶声）", isOn: $audio.voiceEnhancementEnabled)
            } footer: {
                Text("开启后实时启用 115Hz 高通滤波、人声清晰度增强与高频降噪，同时在下次录音时启用语音降噪采集。")
            }

            Section("三段均衡器调谐") {
                eqSlider(title: "低频（减噪/浑厚）", value: $audio.tuningBass)
                eqSlider(title: "中频（人声主体）", value: $audio.tuningMid)
                eqSlider(title: "高频（吐字清晰度）", value: $audio.tuningTreble)
            }

            Section {
                Button("重置调谐参数") {
                    audio.applyTuningPreset(.standard)
                    audio.volumeBoost = 0
                }
                .foregroundStyle(.red)
            }
        }
        .navigationTitle("调谐")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func eqSlider(title: LocalizedStringKey, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(String(format: "%+.1f dB", value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: -12...12, step: 0.5)
                .tint(Color.markAccent)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Collapsible Right-Side Transcript & Bookmarks Sidebar (Screenshot 2)

struct TranscriptSidebarView: View {
    @ObservedObject var audio: AudioService
    var topInset: CGFloat = 0
    let onClose: () -> Void

    @State private var selectedRecordingID: String?
    @State private var searchText = ""
    @State private var editingBookmark: (recording: AudioService.Recording, bookmark: AudioBookmark)?
    @State private var bookmarkNameDraft = ""

    private var activeRecording: AudioService.Recording? {
        if let playing = audio.currentPlayingRecording { return playing }
        if let id = selectedRecordingID, let match = audio.recordings.first(where: { $0.id == id }) {
            return match
        }
        return audio.recordings.first
    }

    private func recordingIndexTitle(_ rec: AudioService.Recording) -> String {
        if let idx = audio.recordings.firstIndex(where: { $0.id == rec.id }) {
            return L10nFormat("录音 %d", audio.recordings.count - idx)
        }
        return L10n("录音")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar matching Screenshot 2: `<` (recording switcher), `转录 v`, `X`
            HStack(spacing: 10) {
                Menu {
                    if audio.recordings.isEmpty {
                        Text("暂无录音")
                    } else {
                        ForEach(audio.recordings) { rec in
                            Button {
                                selectedRecordingID = rec.id
                            } label: {
                                let title = "\(recordingIndexTitle(rec)) · \(formatTime(rec.duration))"
                                if activeRecording?.id == rec.id {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Text(title)
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                }

                Spacer()

                Text("转录 · 自动识别").font(.headline)
                Spacer()

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭转录侧栏")
            }
            .padding(.horizontal, 14)
            .padding(.top, max(14, topInset + 8))
            .padding(.bottom, 10)

            // Search bar matching Screenshot 2
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("搜索", text: $searchText)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
            .padding(.horizontal, 14)
            .padding(.bottom, 12)

            if audio.isRecording {
                ScrollView {
                    Text(audio.liveTranscript).frame(maxWidth: .infinity, alignment: .leading).padding()
                }.onAppear { selectedRecordingID = nil }
            } else if let recording = activeRecording {
                // Recording Header + Offline Transcribe Action
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(recordingIndexTitle(recording))
                            .font(.subheadline.weight(.semibold))
                        Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        audio.transcribe(recording)
                    } label: {
                        if audio.isTranscribing && audio.transcribingRecordingID == recording.id {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.small)
                                Text("转写中")
                            }
                        } else {
                            Label("重新转写",
                                  systemImage: "waveform.and.mic")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .tint(Color.markAccent)
                    .disabled(audio.isTranscribing)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .task(id: recording.id) {
                    if audio.transcript(for: recording).isEmpty { audio.transcribe(recording) }
                }

                if let status = audio.transcriptStatusMessage {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                }

                if let err = audio.errorMessage {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                }

                // Bookmarks strip (if any)
                let marks = audio.bookmarks(for: recording)
                if !marks.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(marks) { mark in
                                Button {
                                    audio.jump(to: mark, in: recording)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "bookmark.fill").font(.system(size: 10))
                                        Text(mark.label).lineLimit(1)
                                        Text(formatTime(mark.time)).monospacedDigit().opacity(0.78)
                                    }
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                                    .foregroundStyle(.orange)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("重命名") {
                                        editingBookmark = (recording, mark)
                                        bookmarkNameDraft = mark.label
                                    }
                                    Button("删除书签", role: .destructive) {
                                        audio.deleteBookmark(mark.id, for: recording)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .padding(.bottom, 8)
                }

                Divider()

                // Interactive Timestamped Subtitle Timeline
                let segments = audio.transcript(for: recording)
                let filtered = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? segments
                    : segments.filter { $0.text.localizedCaseInsensitiveContains(searchText) }
                let activeID = audio.activeTranscriptSegmentID(for: recording)

                if segments.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "captions.bubble")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text(LocalizedStringKey(audio.isTranscribing ? "正在转录…" : "暂无字幕"))
                            .font(.subheadline.weight(.medium))
                        Text("使用 iOS 设备端 Speech 框架免费生成时间戳字幕，点任意句子即可跳转音频与同步笔迹。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    Spacer()
                } else if filtered.isEmpty {
                    Spacer()
                    Text("未找到包含「\(searchText)」的字幕")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(filtered) { seg in
                                    let isActive = seg.id == activeID
                                    Button {
                                        if audio.playingURL != recording.url {
                                            audio.startPlayback(recording, at: seg.startTime)
                                        } else {
                                            audio.seek(to: seg.startTime)
                                            if audio.isPaused { audio.togglePausePlayback() }
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(formatTime(seg.startTime))
                                                .font(.caption2.monospacedDigit().weight(.semibold))
                                                .foregroundStyle(isActive ? Color.markAccent : .secondary)
                                            Text(seg.text)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(10)
                                        .background(
                                            isActive ? Color.markAccent.opacity(0.13) : Color(uiColor: .secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(isActive ? Color.markAccent.opacity(0.45) : Color.clear, lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .id(seg.id)
                                }
                            }
                            .padding(14)
                        }
                        .onChange(of: activeID) { newID in
                            if let newID, searchText.isEmpty {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(newID, anchor: .center)
                                }
                            }
                        }
                    }
                }
            } else {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "mic.slash")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("当前笔记暂无录音")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .background(Color(uiColor: .systemBackground))
        .alert("重命名重点书签", isPresented: Binding(get: { editingBookmark != nil }, set: { if !$0 { editingBookmark = nil } })) {
            TextField("书签标题", text: $bookmarkNameDraft)
            Button("保存") {
                if let pair = editingBookmark {
                    audio.renameBookmark(pair.bookmark.id, to: bookmarkNameDraft, for: pair.recording)
                }
                editingBookmark = nil
            }
            Button("取消", role: .cancel) { editingBookmark = nil }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// Isolated floating audio bar so high-frequency `clock.playbackTime` / `clock.recordingElapsed` updates
/// only re-render this compact pill instead of rebuilding `EditorWorkspaceView` and canvas views!
struct FloatingAudioBarView: View {
    @ObservedObject var audio: AudioService
    @ObservedObject var clock: AudioService.PlaybackClock
    @Binding var showingTranscriptSidebar: Bool
    @Binding var showingPlaybackSettingsPopover: Bool
    let onOpenTranscript: () -> Void
    let onToggleTranscript: () -> Void
    @State private var scrubTime: Double?

    var body: some View {
        HStack(spacing: 6) {
            if audio.isRecording {
                Circle()
                    .fill(Color.red)
                    .frame(width: 9, height: 9)
                Text(formatTime(clock.recordingElapsed))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.red)
                Text("正在录音")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    _ = audio.addBookmark()
                } label: {
                    if audio.liveRecordingBookmarks.isEmpty {
                        Label("打点", systemImage: "bookmark.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    } else {
                        Label("打点 (\(audio.liveRecordingBookmarks.count))", systemImage: "bookmark.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                .buttonStyle(.plain)
                Button {
                    audio.stopRecording()
                } label: {
                    Label("停止", systemImage: "stop.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.red, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            } else if let playing = audio.currentPlayingRecording {
                Button { audio.togglePausePlayback() } label: {
                    Image(systemName: (audio.isPaused || audio.hasFinishedPlayback) ? "play.fill" : "pause.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 36, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)

                Button { audio.skip(by: -10) } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: 14))
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text(formatTime(clock.playbackTime))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .trailing)

                ZStack(alignment: .leading) {
                    Slider(
                        value: Binding(
                            get: { scrubTime ?? clock.playbackTime },
                            set: { scrubTime = $0 }
                        ),
                        in: 0...max(0.1, audio.playbackDuration),
                        onEditingChanged: { editing in
                            if !editing, let time = scrubTime {
                                scrubTime = nil
                                audio.seek(to: time)
                            }
                        }
                    )
                    .tint(Color.markAccent)

                    GeometryReader { geo in
                        let dur = max(0.1, audio.playbackDuration)
                        ForEach(audio.bookmarks(for: playing)) { mark in
                            let ratio = min(max(0, mark.time / dur), 1)
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 6, height: 6)
                                .offset(x: max(0, geo.size.width * ratio - 3), y: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(height: 8)
                    .offset(y: -10)
                    .allowsHitTesting(false)
                }
                .frame(minWidth: 68, idealWidth: 142, maxWidth: 180)

                Text(formatTime(audio.playbackDuration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36, alignment: .leading)

                Button { audio.skip(by: 10) } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 14))
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button { audio.cyclePlaybackRate() } label: {
                    Text(audio.formattedPlaybackRate)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换播放倍速")

                Button { _ = audio.addBookmark() } label: {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加重点书签")

                Button { audio.voiceEnhancementEnabled.toggle() } label: {
                    Image(systemName: "waveform.badge.minus")
                        .font(.system(size: 13))
                        .foregroundStyle(audio.voiceEnhancementEnabled ? Color.markAccent : .secondary)
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(LocalizedStringKey(audio.voiceEnhancementEnabled ? "已开启人声降噪" : "开启人声降噪")))

                Button {
                    onToggleTranscript()
                } label: {
                    Image(systemName: "captions.bubble")
                        .font(.system(size: 13))
                        .foregroundStyle(showingTranscriptSidebar || !audio.transcript(for: playing).isEmpty ? Color.markAccent : .primary)
                        .frame(width: 34, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开或关闭转录字幕侧栏")

                Button { showingPlaybackSettingsPopover = true } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("调谐、音量增强与回放设置")
                .popover(isPresented: $showingPlaybackSettingsPopover) {
                    AudioNotesView(audio: audio) {
                        onOpenTranscript()
                    }
                    .frame(width: 360, height: 480)
                }

                Button {
                    audio.stopPlayback()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭回放")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .contentShape(Capsule())
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
