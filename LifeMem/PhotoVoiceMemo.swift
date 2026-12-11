import AVFAudio
import Speech
import SwiftData
import SwiftUI

@MainActor @Observable
final class MemoPlayback: NSObject, AVAudioPlayerDelegate {
    private static weak var active: MemoPlayback?
    private var player: AVAudioPlayer?

    static func stopActive() { active?.stop() }
    private(set) var playing: String?
    var error: String?

    func toggle(_ data: Data?, id: String) {
        let wasPlaying = playing == id
        stop()
        guard !wasPlaying else { return }
        Self.stopActive()
        do {
            guard let data else { throw CocoaError(.fileReadCorruptFile) }
            let player = try AVAudioPlayer(data: data)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            self.player = player
            player.delegate = self
            guard player.play() else { throw CocoaError(.fileReadUnknown) }
            playing = id
            Self.active = self
        } catch {
            stop()
            self.error = "原声暂时无法播放，请检查声音输出后重试。"
        }
    }

    func stop() {
        guard let player else { return }
        player.stop()
        self.player = nil
        playing = nil
        if Self.active === self { Self.active = nil }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.player === player else { return }
            self.stop()
            if !flag { self.error = "播放中断，可以重新播放。" }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }
}

struct MemoPlaybackLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let playback: MemoPlayback
    var active = true

    func body(content: Content) -> some View {
        content
            .onDisappear { if active { playback.stop() } }
            .onChange(of: scenePhase) { if active && scenePhase != .active { playback.stop() } }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
                if active { playback.stop() }
            }
            .alert("语音播放", isPresented: Binding(
                get: { active && playback.error != nil },
                set: { if active && !$0 { playback.error = nil } }
            )) {
                Button("好") {}
            } message: { Text(playback.error ?? "") }
    }
}

struct MemoPlayButton: View {
    let playback: MemoPlayback
    let id: String
    let duration: Double
    var journal = false
    let audio: () -> Data?

    var body: some View {
        Button {
            playback.toggle(audio(), id: id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: playback.playing == id ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title2)
                Text(playback.playing == id ? "停止播放" : "播放原声")
                if journal {
                    Spacer(minLength: 0)
                    Image(systemName: "waveform").accessibilityHidden(true)
                }
                Text("\(max(1, Int(duration.rounded()))) 秒")
                    .font(.caption.monospacedDigit()).foregroundStyle(Color(uiColor: .secondaryLabel))
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, journal ? 12 : 0).frame(minHeight: 44)
            .background {
                if journal { Capsule().fill(Color(uiColor: JournalPalette.readingAccent).opacity(0.09)) }
            }
        }
        .tint(journal ? Color(uiColor: JournalPalette.readingAccent) : nil)
        .accessibilityIdentifier("memo-play")
    }
}

@MainActor @Observable
private final class VoiceMemoDraft: NSObject, AVAudioRecorderDelegate {
    var audio: Data?
    var duration: Double?
    var transcript: String
    var message: String?
    private(set) var recording = false
    private(set) var requestingMic = false
    private(set) var transcribing = false
    private var generation = UUID()
    private var recorder: AVAudioRecorder?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var timeout: Task<Void, Never>?
    private var transcriptionFile: URL?

    // Clear abandoned drafts from a previous process before creating a new recording.
    private static let directory: URL = {
        let root = URL.temporaryDirectory.appending(path: "LifeMemVoiceDrafts", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: root)
        return root
    }()

    init(audio: Data?, duration: Double?, transcript: String?) {
        self.audio = audio
        self.duration = duration
        self.transcript = transcript ?? ""
    }

    func recordingSample() -> (seconds: Int, level: Double) {
        guard let recorder else { return (0, 0) }
        recorder.updateMeters()
        let power = Double(recorder.averagePower(forChannel: 0))
        return (min(60, Int(recorder.currentTime)), min(1, max(0, (power + 50) / 50)))
    }

    private func temporaryFile() throws -> URL {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.complete])
        return Self.directory.appending(path: UUID().uuidString + ".m4a")
    }

    func start() async {
        guard !Task.isCancelled, !requestingMic, !recording else { return }
        MemoPlayback.stopActive()
        cancelRecognition()
        let token = generation
        message = nil
        requestingMic = true
        let allowed = await AVAudioApplication.requestRecordPermission()
        guard token == generation else { return }
        requestingMic = false
        guard !Task.isCancelled else { return }
        guard allowed else { message = "请在系统设置中允许 Life Mem 使用麦克风，然后重试。"; return }
        var draftFile: URL?
        do {
            let file = try temporaryFile()
            draftFile = file
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let recorder = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000
            ])
            self.recorder = recorder
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: 60) else { throw CocoaError(.fileWriteUnknown) }
            recording = true
        } catch {
            self.recorder = nil
            if let draftFile { try? FileManager.default.removeItem(at: draftFile) }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            message = "录音未能开始，请检查麦克风和可用空间后重试。"
        }
    }

    func finish(transcribe: Bool, interrupted: Bool = false) {
        guard let recorder else { return }
        self.recorder = nil
        recorder.stop()
        let file = recorder.url
        defer { try? FileManager.default.removeItem(at: file) }
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if interrupted {
            message = audio == nil ? "录音已中断，请重新录制。" : "录音已中断，已保留此前的原声和文字。"
            return
        }
        do {
            let data = try Data(contentsOf: file)
            let seconds = try AVAudioPlayer(data: data).duration
            guard seconds > 0 else { throw CocoaError(.fileReadCorruptFile) }
            audio = data
            duration = seconds
            transcript = ""
            if transcribe { beginTranscription() }
        } catch { message = "未能读取这次录音，可以重新录制。" }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            self.finish(transcribe: flag, interrupted: !flag)
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        audioRecorderDidFinishRecording(recorder, successfully: false)
    }

    func beginTranscription() {
        guard let audio else { return }
        cancelRecognition()
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            message = "普通话离线识别当前不可用。可以保存原声，也可以补写文字。"
            return
        }
        let token = generation
        transcribing = true
        message = nil
        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard self.generation == token else { return }
                guard status == .authorized else {
                    self.transcribing = false
                    self.message = "语音识别未获授权，可以保存原声或补写文字。"
                    return
                }
                do {
                    let file = try self.temporaryFile()
                    self.transcriptionFile = file
                    try audio.write(to: file, options: [.atomic, .completeFileProtection])
                    let request = SFSpeechURLRecognitionRequest(url: file)
                    request.requiresOnDeviceRecognition = true
                    request.shouldReportPartialResults = false
                    request.addsPunctuation = true
                    self.recognizer = recognizer
                    self.recognition = recognizer.recognitionTask(with: request) { result, error in
                        let words = result?.bestTranscription.formattedString
                        let final = result?.isFinal == true
                        Task { @MainActor in
                            guard self.generation == token, final || error != nil else { return }
                            self.cancelRecognition()
                            if let words, !words.isEmpty { self.transcript = words }
                            else { self.message = "没有收到转写文字，可以重试、补写或只保存原声。" }
                        }
                    }
                    self.timeout = Task {
                        try? await Task.sleep(for: .seconds(75))
                        guard !Task.isCancelled, self.generation == token else { return }
                        self.cancelRecognition()
                        self.message = "转写超时，可以重试或直接保存原声。"
                    }
                } catch {
                    self.cancelRecognition()
                    self.message = "无法读取录音进行转写，可以补写文字。"
                }
            }
        }
    }

    func cancelRecognition() {
        generation = UUID()
        timeout?.cancel()
        timeout = nil
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        if let transcriptionFile {
            try? FileManager.default.removeItem(at: transcriptionFile)
            self.transcriptionFile = nil
        }
        transcribing = false
    }

    func interrupt() {
        cancelRecognition()
        requestingMic = false
        finish(transcribe: false, interrupted: true)
    }

    func close() {
        interrupt()
    }
}

private struct EntryVoiceTarget: Identifiable {
    let key: RouteMemoryKey
    let audio: Data?
    let duration: Double?
    let transcript: String?
    var id: String { key.value }
}

struct PhotoVoiceEditor: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft: VoiceMemoDraft
    @State private var playback = MemoPlayback()
    @State private var failure = false
    @State private var confirmRemove = false
    @State private var micStart: Task<Void, Never>?
    let photo: GalleryPhoto?
    let key: RouteMemoryKey
    private let hadRecording: Bool

    init(photo: GalleryPhoto, key: RouteMemoryKey) {
        self.photo = photo
        self.key = key
        hadRecording = photo.saved?.voiceDuration != nil
        _draft = State(initialValue: VoiceMemoDraft(audio: photo.saved?.voiceAudio, duration: photo.saved?.voiceDuration,
                                                   transcript: photo.saved?.voiceTranscript))
    }

    fileprivate init(entry: EntryVoiceTarget) {
        photo = nil
        key = entry.key
        hadRecording = entry.duration != nil
        _draft = State(initialValue: VoiceMemoDraft(audio: entry.audio, duration: entry.duration, transcript: entry.transcript))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let photo { photo.image(full: true).frame(height: 180) }
                    if let duration = draft.duration, !draft.recording {
                        MemoPlayButton(playback: playback, id: photo?.id ?? key.value, duration: duration) { draft.audio }
                    }
                    Button {
                        playback.stop()
                        if draft.recording { draft.finish(transcribe: true) }
                        else { micStart = Task { await draft.start() } }
                    } label: {
                        Label(draft.recording ? "结束录音" : (draft.audio == nil ? "开始录音" : "重新录音"),
                              systemImage: draft.recording ? "stop.fill" : "mic.fill")
                            .frame(minHeight: 44)
                    }
                    .disabled(draft.requestingMic)
                    if draft.recording {
                        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                            let sample = draft.recordingSample()
                            VStack(alignment: .leading, spacing: 8) {
                                CaptureStatus(text: "正在录音")
                                Text(String(format: "%d:%02d / 1:00", sample.seconds / 60, sample.seconds % 60))
                                    .font(.title3.monospacedDigit()).accessibilityLabel("已录制 \(sample.seconds) 秒，最多一分钟")
                                ProgressView(value: sample.level)
                                    .tint(.red)
                                    .accessibilityHidden(true)
                            }
                        }
                    } else if draft.audio == nil {
                        Text("最多录一分钟，结束后在本机转写普通话。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        if draft.transcribing {
                            HStack { ProgressView(); Text("正在转写普通话…"); Spacer(); Button("停止转写") { draft.cancelRecognition() } }
                        } else {
                            TextField("转写或补写文字", text: $draft.transcript, axis: .vertical)
                                .lineLimit(2...12).textFieldStyle(.roundedBorder)
                                .accessibilityIdentifier("photo-voice-transcript")
                            if draft.transcript.isEmpty {
                                Button("转写普通话") { draft.beginTranscription() }.frame(minHeight: 44)
                            }
                        }
                    }
                    if let message = draft.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    if hadRecording, !draft.recording, !draft.requestingMic {
                        Button("移除留言", role: .destructive) { confirmRemove = true }.frame(minHeight: 44)
                    }
                }.padding(20)
            }
            .navigationTitle(photo == nil ? "记录原声" : "照片语音留言").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save(remove: false) }.disabled(draft.audio == nil || draft.recording || draft.requestingMic || draft.transcribing)
                }
            }
            .confirmationDialog("移除原声和转写？", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("移除原声", role: .destructive) { save(remove: true) }
            }
            .alert("留言未能保存", isPresented: $failure) { Button("好") {} } message: {
                Text("请确认这段记录仍然存在，并检查可用空间后重试。")
            }
        }
        .modifier(MemoPlaybackLifecycle(playback: playback))
        .onChange(of: scenePhase) {
            if scenePhase == .background || (scenePhase == .inactive && draft.recording) { micStart?.cancel(); draft.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               AVAudioSession.InterruptionType(rawValue: raw) == .began { draft.interrupt() }
        }
        .onDisappear { micStart?.cancel(); draft.close() }
    }

    private func save(remove: Bool) {
        do {
            try key.update(in: context.container) { memory, writer in
                let words = draft.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                let audio = remove ? nil : draft.audio
                let duration = remove ? nil : draft.duration
                let transcript = remove || words.isEmpty ? nil : words
                guard let photo else {
                    memory.setVoice(audio: audio, duration: duration, transcript: transcript)
                    return
                }
                let attachment: MemoryPhoto
                if let id = photo.saved?.id {
                    guard let saved = try writer.fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.id == id })).first,
                          !saved.hidden, saved.memory?.key == key.value else { throw VisitCorrection.Failure.sourceUnavailable }
                    attachment = saved
                } else if let asset = photo.asset {
                    attachment = try memory.attachment(for: asset.localIdentifier, in: writer)
                    guard !attachment.hidden else { throw VisitCorrection.Failure.sourceUnavailable }
                } else { throw VisitCorrection.Failure.sourceUnavailable }
                attachment.retainLocation(photo.coordinate)
                if attachment.taken == nil { attachment.taken = photo.taken }
                attachment.setVoice(audio: audio, duration: duration, transcript: transcript)
            }
            playback.stop()
            dismiss()
        } catch { failure = true }
    }
}

private struct TimelineVoiceKey: EnvironmentKey {
    static let defaultValue: MemoPlayback? = nil
}

private struct EditEntryVoiceKey: EnvironmentKey {
    static let defaultValue: (RouteMemoryKey) -> Void = { _ in }
}

extension EnvironmentValues {
    var timelinePlayback: MemoPlayback? {
        get { self[TimelineVoiceKey.self] }
        set { self[TimelineVoiceKey.self] = newValue }
    }

    fileprivate var editEntryVoice: (RouteMemoryKey) -> Void {
        get { self[EditEntryVoiceKey.self] }
        set { self[EditEntryVoiceKey.self] = newValue }
    }
}

struct EntryVoicePresentation: ViewModifier {
    @Environment(\.modelContext) private var context
    @State private var target: EntryVoiceTarget?
    @State var playback = MemoPlayback()
    var playbackActive = true
    @State private var loadFailed = false

    func body(content: Content) -> some View {
        content
            .environment(\.timelinePlayback, playback)
            .environment(\.editEntryVoice, open)
            .modifier(MemoPlaybackLifecycle(playback: playback, active: playbackActive))
            .sheet(item: $target) { PhotoVoiceEditor(entry: $0) }
            .alert("暂时无法读取原声", isPresented: $loadFailed) {
                Button("好", role: .cancel) {}
            } message: { Text("请稍后重新打开原声编辑器。") }
    }

    private func open(_ key: RouteMemoryKey) {
        playback.stop()
        do {
            // Load the saved recording even if the timeline's preview is still loading or failed.
            let reader = ModelContext(context.container)
            let memory = try key.existingMemory(in: reader)
            let audio = memory?.voiceAudio
            let duration = memory?.voiceDuration
            guard duration == nil || audio != nil else { throw CocoaError(.fileReadCorruptFile) }
            target = EntryVoiceTarget(key: key, audio: audio, duration: duration, transcript: memory?.voiceTranscript)
        } catch { loadFailed = true }
    }
}

struct EntryVoiceMemo: View {
    let key: RouteMemoryKey
    @Environment(\.dayMemories) private var memories
    @Environment(\.timelinePlayback) private var playback

    var body: some View {
        if let playback, let memory = memories.notes[key.value], let duration = memory.voiceDuration {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) { controls(playback: playback, memory: memory, duration: duration) }
                    VStack(alignment: .leading, spacing: 4) { controls(playback: playback, memory: memory, duration: duration) }
                }
                if let text = memory.voiceTranscript, !text.isEmpty {
                    Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(4)
                }
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private func controls(playback: MemoPlayback, memory: RouteMemory, duration: Double) -> some View {
        MemoPlayButton(playback: playback, id: key.value, duration: duration) { memory.voiceAudio }
        EditEntryVoiceButton(key: key, editing: true)
            .labelStyle(.iconOnly)
    }
}

struct EditEntryVoiceButton: View {
    let key: RouteMemoryKey
    var editing = false
    @Environment(\.dayMemories) private var memories
    @Environment(\.editEntryVoice) private var editVoice

    var body: some View {
        if editing || memories.notes[key.value]?.voiceDuration == nil {
            Button { editVoice(key) } label: {
                Label("原声", systemImage: editing ? "waveform" : "mic")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(editing ? "编辑原声" : "录制原声")
        }
    }
}
