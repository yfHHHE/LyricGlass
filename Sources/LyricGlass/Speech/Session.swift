import AVFoundation
import AppKit

extension Notification.Name {
  static let speechWillPausePlayback = Notification.Name("ai.yufan.speech.pausePlayback")
}

enum RecordingGesture: String {
  case toggle, hold
  static let preference = "speechRecordingGesture"
  static var current: Self {
    UserDefaults.standard.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .toggle
  }
  var startHint: String { self == .toggle ? "按一下说话" : "按住说话" }
  var finishHint: String { self == .toggle ? "再按结束" : "松开结束" }
}

enum SpeechVocabulary {
  static let preference = "speechLocalVocabulary"
  static func merged(_ input: String, terms: [String]) -> [String] {
    let local = input.components(separatedBy: CharacterSet(charactersIn: ",，、").union(.newlines))
    var seen = Set<String>()
    return (local + terms).compactMap {
      let term = $0.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
      return term
    }
  }
}

@MainActor struct SpeechServices {
  var pauseMedia: @MainActor () async throws -> Void = {}
  var resumeMedia: @MainActor () -> Void = {}
  var readyCue: () -> Bool = { true }
  var personalVoice = false
  var recordingCue: () async throws -> Bool = { true }
  var completionCue: (() async -> Bool)?
  var stopCue: () -> Void = {}
  var localVocabulary: () -> String = {
    UserDefaults.standard.string(forKey: SpeechVocabulary.preference) ?? ""
  }
  var gesture: () -> RecordingGesture = { .current }
  var permission: () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }
  var recorder: () -> Recording = { Microphone() }
  var recognize: (String, String, [String]) -> LiveRecognizing = {
    if $1 == SpeechModels.doubao { return DoubaoLive(key: $0, terms: $2) }
    if SpeechModels.isFile($1) { return FileTranscription(key: $0, model: $1, terms: $2) }
    return GeminiLive(key: $0, model: $1, terms: $2)
  }
  var draft: (String, String) -> Drafting = { key, model in
    if SpeechProvider.forModel(model) == .openai { return OpenAIDraft(key: key, model: model) }
    return GeminiDraft(key: key, model: model)
  }
  var autoInsert: () -> Bool = { UserDefaults.standard.bool(forKey: "automaticTextInsertion") }
  var copyText: (String) -> Bool = { text in
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.setString(text, forType: .string)
  }
  var destination: () -> ((String) -> Bool)? = {
    InsertionTarget.capture().map { target in target.deliver }
  }
  var show: (String, String, Float, Bool) -> Void = { _, _, _, _ in }
  var cloud: CloudAccount?
  var readSecret: (String) -> String? = Secrets.read
}
@MainActor final class Dictation: ObservableObject {
  let library: Library
  let sync: ArchiveSync
  let services: SpeechServices
  private let pageSize = 40
  @Published private(set) var historyPage = 0
  @Published private(set) var hasOlderEntries = false
  @Published var entries: [Entry] = []
  @Published var message = ""
  @Published var busy = false
  @Published private var keys: [SpeechProvider: String] = [:]
  var key: String? { keys[.google] }
  func hasKey(_ provider: SpeechProvider) -> Bool { services.cloud?.token != nil || keys[provider] != nil }
  private func modelKey(_ model: String) throws -> String {
    if let cloud = services.cloud {
      guard let token = cloud.token else { throw SpeechError("请在语音工作台用 Google 登录 yufan.ai") }; return token
    }
    let provider = SpeechProvider.forModel(model)
    guard let value = keys[provider] else {
      throw SpeechError("请先在设置中保存 " + provider.title + " API Key")
    }
    return value
  }
  var liveModel: String {
    UserDefaults.standard.string(forKey: "liveModel") ?? (services.cloud == nil ? SpeechModels.live : SpeechModels.doubao)
  }
  var draftModel: String {
    UserDefaults.standard.string(forKey: "draftModel") ?? (services.cloud == nil ? SpeechModels.draft : "gemini-4-hydrogen")
  }
  private var active: Entry?
  private var mic: Recording?
  private var live: LiveRecognizing?
  private var task: Task<Void, Never>?
  private var cutoff: Task<Void, Never>?
  private var released = false
  private var audioClosed = false
  private var mediaInterrupted = false
  private var lastLevel: Float = 0
  private var gesture = RecordingGesture.toggle
  private var down = Set<EntryMode>()
  private var earlyDraft: (raw: String, startMs: Int?, task: Task<String, Error>)?
  private var recordingLabel: String { "正在听 · " + gesture.finishHint }

  private var target: ((String) -> Bool)?
  private var lastTranscript = Transcript()
  var canFinish: Bool { active != nil && !released && stage == "录音" }
  var canCancel: Bool { active != nil && stage != "已交付" }
  private var stopAfterCue = false
  private var stage = ""

  private var preferences = [Preference]()
  private var releaseTime: TimeInterval?
  private func show(_ state: String, _ text: String = "", level: Float = 0, brief: Bool = false) {
    services.show(state, text, level, brief)
  }
  init(_ library: Library, services: SpeechServices) {
    self.library = library
    self.services = services
    self.sync = ArchiveSync(library: library, readSecret: services.readSecret)
    keys[.google] = services.readSecret("google")
    keys[.openai] = services.readSecret("openai")
    keys[.doubao] = services.readSecret("doubao")
    refresh()
  }
  func refresh() {
    loadHistory(page: historyPage)
  }
  func loadHistory(page: Int) {
    do {
      var page = max(0, page)
      var rows = try library.history(limit: pageSize + 1, offset: page * pageSize)
      if rows.isEmpty && page > 0 {
        page = 0
        rows = try library.history(limit: pageSize + 1)
      }
      entries = Array(rows.prefix(pageSize))
      hasOlderEntries = rows.count > pageSize
      historyPage = page
    } catch { message = error.localizedDescription }
  }
  func storeKey(_ new: String, for provider: SpeechProvider = .google) throws {
    let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw SpeechError("请输入 " + provider.title + " API Key") }
    try Secrets.save(trimmed, provider.rawValue)
    keys[provider] = trimmed
    message = provider.title + " 密钥已保存到本机钥匙串"
  }
  func checkMicrophone() async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    do {
      guard await services.permission() else { throw SpeechError("请允许 Speech 使用麦克风") }
      let recorder = Microphone()
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString + ".wav")
      defer {
        recorder.stop()
        try? FileManager.default.removeItem(at: url)
      }
      try recorder.start(url: url)
      message = "正在检查 " + recorder.deviceName
      var peak: Float = 0
      for _ in 0..<30 {
        try await Task.sleep(nanoseconds: 100_000_000)
        peak = max(peak, try recorder.snapshot().1)
      }
      recorder.stop()
      let bytes = try recorder.snapshot().0
      guard bytes > 0 else { throw SpeechError(recorder.deviceName + " · 没有收到音频采样") }
      message = String(
        format: "%@ · 收到 %.2f 秒音频，峰值 %.1f%%", recorder.deviceName, Double(bytes) / 32000,
        Double(peak) * 100)
    } catch { message = error.localizedDescription }
  }
  func checkCaptions() async {
    guard !busy else { return }
    busy = true
    releaseTime = nil
    lastTranscript = Transcript()
    preferences = []
    defer {
      busy = false
      earlyDraft?.task.cancel()
      earlyDraft = nil
      releaseTime = nil
    }
    let sampleEntry = Entry(mode: .input, liveModel: liveModel, draftModel: draftModel)
    do {
      guard let url = Bundle.main.url(forResource: "caption-check", withExtension: "wav") else {
        throw SpeechError("找不到字幕测试音频")
      }
      guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 44 else {
        throw SpeechError("字幕测试音频为空")
      }
      let bytes = UInt64(size - 44)
      let provider = services.recognize(
        try modelKey(sampleEntry.liveModel), sampleEntry.liveModel, [])
      _ = try modelKey(sampleEntry.draftModel)
      var began: TimeInterval?
      var streaming = false
      var previewBeforeEnd = false
      message = SpeechModels.isFile(sampleEntry.liveModel) ? "正在播放整段转写样例" : "正在连接实时转写"
      show(message)
      let text = try await provider.run(
        url: url,
        snapshot: {
          let now = ProcessInfo.processInfo.systemUptime
          if began == nil { began = now }
          let available = min(bytes, UInt64((now - began!) * 16000) * 2)
          streaming = available < bytes
          if !streaming, self.releaseTime == nil {
            self.releaseTime = now
            self.prepareDraftIfReady(for: sampleEntry)
          }
          return (available, !streaming)
        },
        preview: { part in
          self.lastTranscript = part
          if self.releaseTime != nil { self.prepareDraftIfReady(for: sampleEntry) }
          let caption = part.confirmed + part.interim
          if !caption.isEmpty {
            previewBeforeEnd = previewBeforeEnd || streaming
            self.message = "实时字幕：" + caption
            self.show("示例音频 · 实时字幕", caption)
          }
        })
      let finalMs = elapsed() ?? 0
      message = "示例口述正在整理"
      show(message, text)
      let result = try await finalizedDraft(for: sampleEntry, text: text)
      message =
        (previewBeforeEnd ? "播放中收到字幕" : "结束后收到全文")
        + String(
          format: " · 结束后 %d ms 开始整理，%d ms 确认全文，%d ms 完成成稿", result.started ?? finalMs, finalMs,
          elapsed() ?? 0) + "\n原文：" + text + "\n成稿：" + result.text

      show("示例成稿完成", result.text, brief: true)
    } catch { message = error.localizedDescription; show(message, brief: true) }
  }
  func shortcut(_ mode: EntryMode, pressed: Bool) {
    if pressed {
      guard down.insert(mode).inserted else { return }
      if !busy { press(mode) } else if gesture == .toggle, active?.mode == mode { release() }
    } else {
      guard down.remove(mode) != nil else { return }
      if gesture == .hold, active?.mode == mode { release() }
    }
  }
  func press(_ mode: EntryMode) {
    guard !busy else { return }
    let pressedAt = ProcessInfo.processInfo.systemUptime
    let e = Entry(mode: mode, liveModel: liveModel, draftModel: draftModel)
    let key: String
    do {
      key = try modelKey(e.liveModel)
      _ = try modelKey(e.draftModel)
    } catch {
      message = error.localizedDescription
      show(message, brief: true)
      return
    }
    target = mode == .input && services.autoInsert() ? services.destination() : nil
    preferences = (services.cloud == nil ? sync.preferences : [])
    releaseTime = nil
    show("正在准备语音输入")
    active = e
    released = false
    stopAfterCue = false
    audioClosed = false
    gesture = services.gesture()
    lastLevel = 0
    lastTranscript = Transcript()
    busy = true
    stage = "准备"
    task = Task { [weak self] in await self?.capture(e, key: key, pressedAt: pressedAt) }
  }
  private func capture(_ initial: Entry, key: String, pressedAt: TimeInterval) async {
    var e = initial
    do {
      let authorized = await services.permission()
      guard active?.id == e.id, !released, !Task.isCancelled else { return }
      guard authorized else { throw SpeechError("请在系统设置中允许麦克风访问") }
      show("正在暂停媒体")
      NotificationCenter.default.post(name: .speechWillPausePlayback, object: self)
      mediaInterrupted = true
      try await services.pauseMedia()
      guard active?.id == e.id, !released, !Task.isCancelled else { return }
      show("正在准备麦克风")
      try library.save(e)
      let recorder = services.recorder()
      mic = recorder
      recorder.suppressCueAudio(true)
      try recorder.start(url: library.audio(e.id))
      show("正在等待麦克风采样")
      while !recorder.hasInputSamples {
        _ = try recorder.snapshot()
        try await Task.sleep(for: .milliseconds(10))
      }
      e.micReadyMs = Int((ProcessInfo.processInfo.systemUptime - pressedAt) * 1000)
      stage = "起始音"
      if services.personalVoice { show("正在播放起始音") }
      let complete = try await services.recordingCue()
      try Task.checkCancellation()
      guard active?.id == e.id, !released else { return }
      guard complete else { throw SpeechError("起始音未能完整播放，请检查声音输出后重试") }
      if stopAfterCue { cancel(); return }
      // The WAV starts accepting speech before recognition connects or the island updates.
      recorder.suppressCueAudio(false)
      stage = "录音"
      let listeningState = SpeechModels.isFile(e.liveModel) ? "正在录音 · " + gesture.finishHint : recordingLabel
      show(listeningState)
      var inputFailure: Error?
      let meter = Task { @MainActor [weak self] in
        while !Task.isCancelled, let self, self.active?.id == initial.id, !self.released {
          do {
            let (_, level) = try recorder.snapshot()
            let text = self.lastTranscript.confirmed + self.lastTranscript.interim
            self.lastLevel = level
            self.show(listeningState, text, level: level)
            try await Task.sleep(nanoseconds: 120_000_000)
          } catch {
            if !Task.isCancelled {
              inputFailure = error
              self.live?.cancel()
            }
            return
          }
        }
      }
      defer { meter.cancel() }
      let provider = services.recognize(
        key, e.liveModel, recognitionTerms(preferences))
      live = provider
      let text: String
      do {
        text = try await provider.run(
          url: library.audio(e.id),
          snapshot: { [weak self] in
            guard let self, self.active?.id == e.id else { throw CancellationError() }
            let (size, _) = try recorder.snapshot()
            return (size, self.audioClosed)
          },
          preview: { [weak self] partial in
            guard let self, self.active?.id == e.id else { return }
            if partial.confirmed != self.lastTranscript.confirmed {
              var checkpoint = initial
              checkpoint.micReadyMs = e.micReadyMs
              checkpoint.raw = partial.confirmed
              checkpoint.interim = partial.interim
              do { try self.library.save(checkpoint) } catch {
                self.message = error.localizedDescription
              }
            }
            self.lastTranscript = partial
            if self.released { self.prepareDraftIfReady(for: initial) }
            self.show(
              self.released ? self.finishingLabel : self.recordingLabel,
              partial.confirmed + partial.interim, level: self.lastLevel)

          })
      } catch {
        if let inputFailure { throw inputFailure }
        if released, let sample = try? recorder.snapshot(), sample.0 == 0 {
          throw SpeechError("这次没有收到麦克风采样。请在设置中检查所选麦克风")
        }
        throw error
      }
      meter.cancel()
      guard active?.id == e.id, !Task.isCancelled else { return }
      cutoff?.cancel()
      e.finalizeMs = elapsed()
      e.hasAudio = true
      e.raw = text
      e.state = .needsDraft
      guard !text.isEmpty else { throw SpeechError("没有识别到清晰的语音") }
      try library.save(e)
      active = e
      stage = "成稿"
      show("正在整理", text)
      let result = try await finalizedDraft(for: e, text: text)
      e.earlyDraftOutcome = result.outcome
      e.draftStartMs = result.started
      let draft = result.text
      guard active?.id == e.id, !Task.isCancelled else { return }
      e.draft = draft
      e.draftMs = elapsed()
      try deliver(&e, target: target, copyOnFallback: true)
      stage = "已交付"
      let status = e.mode == .note
          ? "随手记已保存"
          : e.state == .inserted ? "已写回原位置" : e.state == .copied ? "已复制 · 按 ⌘V 粘贴" : "成稿已保存，可在历史中复制"
      var cueFinished = true
      if let completionCue = services.completionCue {
        show(status)
        cueFinished = await completionCue()
      }
      finish(cueFinished ? status : status + " · 结束音播放失败")
      Task { await sync.sync() }
    } catch {
      guard active?.id == e.id, !Task.isCancelled else { return }
      mic?.stop()
      e.detail = error.localizedDescription
      if FileManager.default.fileExists(atPath: library.audio(e.id).path) {
        e.hasAudio = (try? PCMFile.repair(library.audio(e.id))) == true
        if e.raw.isEmpty {
          e.raw = lastTranscript.confirmed
          e.interim = lastTranscript.interim
          e.state = .review
        }
        do { try library.save(e) } catch { e.detail += "；" + error.localizedDescription }
      } else if e.state == .recording {
        try? library.discard(e)
      }
      finish(e.detail)
    }
  }
  private func recognitionTerms(_ preferences: [Preference]) -> [String] {
    SpeechVocabulary.merged(services.localVocabulary(), terms: preferences.filter { $0.kind == "term" }.map(\.value))
  }
  private func elapsed() -> Int? {
    releaseTime.map { Int((ProcessInfo.processInfo.systemUptime - $0) * 1000) }
  }
  private var finishingLabel: String { earlyDraft == nil ? "正在确认尾句" : "正在整理" }

  // Start at most one early request, using only confirmed words. The eventual transcript
  // must match before its result can enter history, the clipboard or another app.
  private func prepareDraftIfReady(for entry: Entry) {
    guard earlyDraft == nil, !SpeechModels.isFile(entry.liveModel), lastTranscript.interim.isEmpty,
      let key = try? modelKey(entry.draftModel)
    else { return }
    let raw = lastTranscript.confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return }
    let provider = services.draft(key, entry.draftModel)
    let styles = preferences.map(\.value)
    earlyDraft = (
      raw, elapsed(),
      Task {
        try Task.checkCancellation()
        return try await provider.make(raw: raw, mode: entry.mode, styles: styles)
      }
    )
  }

  private func finalizedDraft(for entry: Entry, text: String) async throws -> (
    text: String, started: Int?, outcome: String
  ) {
    if let earlyDraft, earlyDraft.raw == text {
      return (try await earlyDraft.task.value, earlyDraft.startMs, "命中")
    }
    let outcome = earlyDraft == nil ? "全文确认后开始" : "尾句更新后重新整理"
    earlyDraft?.task.cancel()
    earlyDraft = nil
    let started = elapsed()
    let result = try await services.draft(modelKey(entry.draftModel), entry.draftModel).make(
      raw: text, mode: entry.mode, styles: preferences.map(\.value))
    return (result, started, outcome)
  }
  func release() {
    guard let e = active, !released else { return }
    if stage == "起始音" {
      stopAfterCue = true
      return
    }
    released = true
    if stage == "准备" {
      cancel()
      return
    }
    guard stage == "录音" else { return }
    releaseTime = ProcessInfo.processInfo.systemUptime
    prepareDraftIfReady(for: e)
    mic?.finishCapture { [weak self] in
      guard let self, self.active?.id == e.id else { return }
      self.audioClosed = true
      if self.services.completionCue == nil { self.restorePlayback() }
    }
    show(
      SpeechModels.isFile(e.liveModel) ? "正在转写录音" : finishingLabel,
      lastTranscript.confirmed + lastTranscript.interim)
    if SpeechModels.isFile(e.liveModel) { return }
    cutoff = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 12_000_000_000)
      guard !Task.isCancelled, let self, self.active?.id == e.id, self.stage == "录音" else { return }
      self.live?.cancel()
    }
  }
  func cancel() {
    guard canCancel, let e = active else { return }
    task?.cancel()
    live?.cancel()
    mic?.stop()
    do {
      try library.discard(e)
      finish("已取消")
    } catch { finish(error.localizedDescription) }
  }
  private func restorePlayback() {
    guard mediaInterrupted else { return }
    mediaInterrupted = false
    services.resumeMedia()
  }

  private func finish(_ status: String) {
    services.stopCue()
    restorePlayback()
    earlyDraft?.task.cancel()
    earlyDraft = nil
    cutoff?.cancel()
    cutoff = nil
    live = nil
    mic = nil
    target = nil
    active = nil
    task = nil
    busy = false
    stage = ""
    message = status
    refresh()
    show(status, brief: true)
  }
  func deliver(_ e: inout Entry, target: ((String) -> Bool)?, copyOnFallback: Bool = false) throws {
    e.state = e.mode == .note ? .note : .inserting
    try library.save(e)
    if e.mode == .input {
      if target?(e.draft) == true {
        e.state = .inserted
      } else {
        e.state = copyOnFallback && services.copyText(e.draft) ? .copied : .copy
      }
      e.deliveryMs = elapsed()
      try library.save(e)
    }
  }
  func retryAudio(_ entry: Entry) async {
    guard !busy, !entry.state.ready, entry.hasAudio else {
      message = "需要待恢复的本地录音"
      return
    }
    busy = true
    defer {
      busy = false
      refresh()
    }
    do {
      let url = library.audio(entry.id)
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size > 44 else { throw SpeechError("没有可恢复的音频") }
      let provider = services.recognize(
        try modelKey(entry.liveModel), entry.liveModel,
        recognitionTerms((services.cloud == nil ? sync.preferences : [])))
      let raw = try await provider.run(
        url: url, snapshot: { (UInt64(size - 44), true) }, preview: { _ in })
      var updated = entry
      updated.raw = raw
      updated.interim = ""
      updated.state = .needsDraft
      updated.detail = ""
      try library.save(updated)
      message = "转写已恢复，可以重新整理"
    } catch { message = error.localizedDescription }
  }
  func recover(_ entry: Entry, text: String, redraft: Bool) async {
    guard !busy, !entry.state.ready else { return }
    var e = entry
    e.raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !e.raw.isEmpty else {
      message = "请先核对原文"
      return
    }
    busy = true
    defer {
      busy = false
      refresh()
    }
    do {
      e.interim = ""
      e.state = .needsDraft
      try library.save(e)
      if redraft {
        e.draft = try await services.draft(modelKey(e.draftModel), e.draftModel).make(
          raw: e.raw, mode: e.mode, styles: (services.cloud == nil ? sync.preferences : []).map(\.value))
      } else {
        e.draft = e.raw
      }
      e.detail = ""
      try deliver(&e, target: nil)
      message = "已保存，可复制"
      Task { await sync.sync() }
    } catch { message = error.localizedDescription }
  }
}
