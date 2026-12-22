import SwiftUI

/// Upgraded Notability-style Audio Notes + Bookmarks + Voice Noise Reduction + Offline Speech Transcript panel.
struct AudioNotesView: View {
    @ObservedObject var audio: AudioService

    @State private var selectedTab: PanelTab = .recordings
    @State private var selectedRecordingID: String?
    @State private var transcriptSearch = ""
    @State private var editingBookmark: (recording: AudioService.Recording, bookmark: AudioBookmark)?
    @State private var bookmarkNameDraft = ""

    private enum PanelTab: String, CaseIterable {
        case recordings = "录音与书签"
        case transcript = "离线字幕轴"
    }

    private var activeFocusRecording: AudioService.Recording? {
        if let playing = audio.currentPlayingRecording { return playing }
        if let id = selectedRecordingID, let match = audio.recordings.first(where: { $0.id == id }) {
            return match
        }
        return audio.recordings.first
    }

    var body: some View {
        VStack(spacing: 12) {
            // Header + Recording Action
            HStack(spacing: 10) {
                Text("录音与转写")
                    .font(.headline)
                Spacer()
                if audio.isRecording {
                    HStack(spacing: 5) {
                        Circle().fill(.red).frame(width: 8, height: 8)
                        Text(formatTime(audio.recordingElapsed))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.red)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    audio.toggleRecording()
                } label: {
                    Label(audio.isRecording ? "停止录音" : "开始录音",
                          systemImage: audio.isRecording ? "stop.circle.fill" : "record.circle")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(audio.isRecording ? Color.red : Color.markButton, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                if audio.isRecording || audio.playingURL != nil {
                    Button {
                        _ = audio.addBookmark()
                    } label: {
                        Label("打点重点", systemImage: "bookmark.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                }
            }

            // Feature toggles: Voice Noise Reduction + Tap-to-Listen
            HStack(spacing: 10) {
                Toggle(isOn: $audio.voiceEnhancementEnabled) {
                    Label("人声降噪", systemImage: "waveform.badge.minus")
                        .font(.caption.weight(.medium))
                }
                .toggleStyle(.button)
                .tint(Color.markAccent)

                Toggle(isOn: $audio.tapToListenEnabled) {
                    Label("点字跳播", systemImage: "hand.tap")
                        .font(.caption.weight(.medium))
                }
                .toggleStyle(.button)
                .tint(Color.markAccent)
            }

            if let error = audio.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            // Active playback scrubber with bookmark pins + 0.75x-2.0x speed
            if let playing = audio.currentPlayingRecording {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Button { audio.skip(by: -10) } label: {
                            Image(systemName: "gobackward.10").font(.body)
                        }.buttonStyle(.plain)
                        Button { audio.togglePausePlayback() } label: {
                            Image(systemName: audio.isPaused ? "play.circle.fill" : "pause.circle.fill")
                                .font(.title2)
                                .foregroundStyle(Color.markAccent)
                        }.buttonStyle(.plain)
                        Button { audio.skip(by: 10) } label: {
                            Image(systemName: "goforward.10").font(.body)
                        }.buttonStyle(.plain)

                        Text("\(formatTime(audio.playbackTime)) / \(formatTime(audio.playbackDuration))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer()

                        Menu {
                            ForEach(AudioService.supportedRates, id: \.self) { rate in
                                Button {
                                    audio.setPlaybackRate(rate)
                                } label: {
                                    let label = rate == 1.0 ? "1.0x（正常）" : String(format: "%.2gx", rate)
                                    if abs(audio.playbackRate - rate) < 0.04 {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        } label: {
                            Text(audio.formattedPlaybackRate)
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                    }

                    // Scrubber with golden bookmark markers
                    ZStack(alignment: .leading) {
                        Slider(
                            value: Binding(
                                get: { audio.playbackTime },
                                set: { audio.seek(to: $0) }
                            ),
                            in: 0...max(0.1, audio.playbackDuration)
                        )
                        .tint(Color.markAccent)

                        GeometryReader { geo in
                            let dur = max(0.1, audio.playbackDuration)
                            ForEach(audio.bookmarks(for: playing)) { mark in
                                let ratio = min(max(0, mark.time / dur), 1)
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 7, height: 7)
                                    .offset(x: max(0, geo.size.width * ratio - 3.5), y: 1)
                                    .allowsHitTesting(false)
                            }
                        }
                        .frame(height: 10)
                        .offset(y: -11)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }

            // Tab Switcher: Recordings & Bookmarks vs Offline Speech Transcript
            Picker("", selection: $selectedTab) {
                ForEach(PanelTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)

            if selectedTab == .recordings {
                recordingsAndBookmarksSection
            } else {
                offlineTranscriptSection
            }
        }
        .padding(14)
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

    // MARK: - Tab 1: Recordings & Bookmarks

    private var recordingsAndBookmarksSection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if audio.isRecording && !audio.liveRecordingBookmarks.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本次录音重点打点")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        ForEach(audio.liveRecordingBookmarks) { mark in
                            HStack {
                                Image(systemName: "bookmark.fill").foregroundStyle(.orange).font(.caption)
                                Text(mark.label).font(.caption)
                                Spacer()
                                Text(formatTime(mark.time)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                if audio.recordings.isEmpty {
                    Text("录音时正常书写；回放时开启「点字跳播」，轻点页面上任意一笔即可精准跳播到写下那一笔的时刻。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                } else {
                    ForEach(audio.recordings) { recording in
                        let isPlayingThis = audio.playingURL == recording.url && !audio.isPaused
                        let marks = audio.bookmarks(for: recording)
                        let segCount = audio.transcript(for: recording).count

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Button {
                                    selectedRecordingID = recording.id
                                    audio.togglePlayback(recording)
                                } label: {
                                    Image(systemName: isPlayingThis ? "pause.circle.fill" : "play.circle.fill")
                                        .font(.title2)
                                        .foregroundStyle(Color.markAccent)
                                }
                                .buttonStyle(.plain)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(recording.startedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.subheadline.weight(.medium))
                                    HStack(spacing: 8) {
                                        Text("时长 \(formatTime(recording.duration))")
                                        if !marks.isEmpty {
                                            Text("· \(marks.count) 重点").foregroundStyle(.orange)
                                        }
                                        if segCount > 0 {
                                            Text("· 已转写").foregroundStyle(Color.markAccent)
                                        }
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Button {
                                    selectedRecordingID = recording.id
                                    selectedTab = .transcript
                                    if segCount == 0 {
                                        audio.transcribe(recording)
                                    }
                                } label: {
                                    Image(systemName: "captions.bubble")
                                        .font(.body)
                                        .foregroundStyle(segCount > 0 ? Color.markAccent : .secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("离线语音转文字")

                                Button(role: .destructive) {
                                    audio.delete(recording)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.subheadline)
                                }
                                .buttonStyle(.plain)
                            }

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
                                                    Text(formatTime(mark.time)).monospacedDigit().opacity(0.75)
                                                }
                                                .font(.caption2.weight(.medium))
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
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
                                }
                            }
                        }
                        .padding(10)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Offline Speech-to-Text Interactive Subtitle Timeline

    private var offlineTranscriptSection: some View {
        VStack(spacing: 8) {
            if let recording = activeFocusRecording {
                HStack(spacing: 8) {
                    Picker("识别语言", selection: $audio.transcriptLocale) {
                        Text("中文").tag("zh-CN")
                        Text("English").tag("en-US")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 136)

                    Spacer()

                    Button {
                        audio.transcribe(recording)
                    } label: {
                        if audio.isTranscribing && audio.transcribingRecordingID == recording.id {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("转写中…")
                            }
                        } else {
                            Label(audio.transcript(for: recording).isEmpty ? "离线转文字" : "重新转写",
                                  systemImage: "waveform.and.mic")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .tint(Color.markAccent)
                    .disabled(audio.isTranscribing)
                }

                if let status = audio.transcriptStatusMessage {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                let segments = audio.transcript(for: recording)
                if !segments.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                        TextField("搜索字幕关键词…", text: $transcriptSearch)
                            .font(.caption)
                            .textFieldStyle(.plain)
                        if !transcriptSearch.isEmpty {
                            Button { transcriptSearch = "" } label: {
                                Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))

                    let filtered = transcriptSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? segments
                        : segments.filter { $0.text.localizedCaseInsensitiveContains(transcriptSearch) }
                    let activeID = audio.activeTranscriptSegmentID(for: recording)

                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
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
                                        HStack(alignment: .top, spacing: 8) {
                                            Text(formatTime(seg.startTime))
                                                .font(.caption2.monospacedDigit().weight(.semibold))
                                                .foregroundStyle(isActive ? .white : Color.markAccent)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(
                                                    isActive ? Color.markAccent : Color.markAccent.opacity(0.14),
                                                    in: Capsule()
                                                )
                                            Text(seg.text)
                                                .font(.caption)
                                                .foregroundStyle(.primary)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(8)
                                        .background(
                                            isActive ? Color.markAccent.opacity(0.12) : Color(uiColor: .secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 9)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .id(seg.id)
                                }
                            }
                        }
                        .onChange(of: activeID) { newID in
                            if let newID, transcriptSearch.isEmpty {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(newID, anchor: .center)
                                }
                            }
                        }
                    }
                } else {
                    Text("点击右上角「离线转文字」，调用 iOS 原生 Speech 框架在本地免费生成带时间戳的字幕轴，点任意一句话即可跳转音频与同步笔迹。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                }
            } else {
                Text("暂无录音，先录制一段课堂或会议录音吧。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
