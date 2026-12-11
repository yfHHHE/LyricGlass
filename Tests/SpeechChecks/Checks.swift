import Foundation

final class FixtureMic: Recording {
  var delayClose = false
  var cueSuppressed = false
  func suppressCueAudio(_ suppress: Bool) { cueSuppressed = suppress }
  var closed: (@MainActor () -> Void)?
  @MainActor func finishCapture(_ completed: @escaping @MainActor () -> Void) {
    stop()
    if delayClose { closed = completed } else { completed() }
  }
  var starts = 0
  var stops = 0
  func start(url: URL) throws {
    starts += 1
    try (PCMFile.header(4) + Data([0, 1, 2, 3])).write(to: url)
  }
  func stop() { stops += 1 }
  var hasInputSamples: Bool { bytes > 0 }
  var bytes: UInt64 = 4
  func snapshot() throws -> (UInt64, Float) { (bytes, 0) }
}

@MainActor final class FixtureLive: LiveRecognizing {
  var continuation: CheckedContinuation<String, Error>?
  var preview: ((Transcript) -> Void)?
  var stopped: (() throws -> (UInt64, Bool))?
  func run(
    url: URL, snapshot: @escaping () throws -> (bytes: UInt64, stopped: Bool),
    preview: @escaping (Transcript) -> Void
  ) async throws -> String {
    self.preview = preview
    self.stopped = snapshot
    return try await withCheckedThrowingContinuation { continuation = $0 }
  }
  func cancel() {}  // Deliberately allow a late callback from an old session.
  func end(_ text: String) {
    continuation?.resume(returning: text)
    continuation = nil
  }
  func disconnect() {
    continuation?.resume(throwing: SpeechError("模拟断线"))
    continuation = nil
  }
}
struct FixtureDraft: Drafting {
  let fails: Bool
  func make(raw: String, mode: EntryMode, styles: [String]) async throws -> String {
    if fails { throw SpeechError("模拟成稿超时") }
    return "成稿 " + raw
  }
}
private final class OpenAIResponseFixture: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    precondition(request.url?.absoluteString == "https://api.openai.com/v1/responses")
    precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-openai")
    precondition(request.value(forHTTPHeaderField: "x-goog-api-key") == nil)
    let payload = Data(
      #"{"status":"completed","output":[{"type":"reasoning","content":[]},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"周五开会。"}]}]}"#
        .utf8)
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: payload)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@main struct Checks {
  @MainActor static func until(_ condition: () -> Bool) async throws {
    for _ in 0..<1000 {
      if condition() { return }
      try await Task.sleep(nanoseconds: 2_000_000)
    }
    throw SpeechError("等待测试状态超时")
  }
  @MainActor static func main() async throws {
    let cue = SpeechReadyTone.makeWave()
    let frames = (cue.count - 44) / 4
    let rate = Int(cue[24]) | (Int(cue[25]) << 8) | (Int(cue[26]) << 16)
    precondition(cue[22] == 2 && cue[32] == 4 && cue[34] == 16 && frames > rate / 5)
    var peak = 0
    var onset: Int?
    for i in 0..<frames {
      let offset = 44 + i * 4
      precondition(cue[offset] == cue[offset + 2] && cue[offset + 1] == cue[offset + 3])
      let sample = Int16(bitPattern: UInt16(cue[offset]) | (UInt16(cue[offset + 1]) << 8))
      if sample != 0 && onset == nil { onset = i }
      peak = max(peak, abs(Int(sample)))
    }
    precondition((1000...2600).contains(peak) && (onset ?? 0) >= rate * 90 / 1000)
    precondition(SpeechCueLevel.quiet.gain < SpeechCueLevel.soft.gain && SpeechCueLevel.off.gain == 0)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OpenAIResponseFixture.self]
    let http = URLSession(configuration: config)
    for (id, _) in SpeechProvider.openAIModels {
      precondition(SpeechProvider.forModel(id) == .openai)
      let text = try await OpenAIDraft(key: "fixture-openai", model: id, session: http).make(
        raw: "周五开会", mode: .input, styles: [])
      precondition(text == "周五开会。")
    }
    precondition(
      SpeechProvider.forModel(SpeechModels.openAIFile) == .openai
        && SpeechModels.isFile(SpeechModels.openAIFile))
    let request = OpenAITranscription.request(
      for: Data([0, 1]), key: "fixture-asr", terms: ["Cloudflare", "无效<词"])
    let multipart = String(decoding: request.httpBody!, as: UTF8.self)
    precondition(
      request.url?.path == "/v1/audio/transcriptions"
        && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-asr")
    for expected in ["gpt-transcribe", "languages[]", "keywords[]", "Cloudflare", "audio/wav"] {
      precondition(multipart.contains(expected))
    }
    precondition(!multipart.contains("无效<词"))
    precondition(SpeechProvider.forModel(SpeechModels.draft) == .google)
    do {
      _ = try OpenAIDraft.output(from: Data(#"{"status":"incomplete","output":[]}"#.utf8))
      preconditionFailure("incomplete response accepted")
    } catch is SpeechError {}
    precondition(SpeechProvider.forModel(SpeechModels.doubao) == .doubao)
    let configFrame = try DoubaoWire.configuration(terms: ["OpenAI"])
    precondition(configFrame.prefix(4) == Data([0x11, 0x10, 0x10, 0]))
    let configJSON = try JSONSerialization.jsonObject(with: configFrame.dropFirst(8)) as! [String: Any]
    let configRequest = configJSON["request"] as! [String: Any]
    precondition((configRequest["corpus"] as? [String: String])?["context"]?.contains("OpenAI") == true)
    func resultPacket(_ flag: UInt8, _ text: String) throws -> Data {
      let json = try JSONSerialization.data(withJSONObject: ["result": ["text": text,
        "utterances": [["text": "第一点", "definite": true]]]])
      var wire = Data([0x11, 0x90 | flag, 0x10, 0])
      if flag & 1 != 0 { wire.append(contentsOf: [0, 0, 0, 1]) }
      var len = UInt32(json.count).bigEndian
      withUnsafeBytes(of: &len) { wire.append(contentsOf: $0) }
      return wire + json
    }
    let partialPacket = try resultPacket(1, "第一点周四")
    let partialResult = try DoubaoWire.response(partialPacket)
    precondition(partialResult.text?.confirmed == "第一点" && partialResult.text?.interim == "周四" && !partialResult.last)
    let finalResult = try DoubaoWire.response(resultPacket(3, "第一点周五"))
    precondition(finalResult.last && finalResult.text?.confirmed == "第一点周五" && finalResult.text?.interim == "")
    do { _ = try DoubaoWire.response(partialPacket.dropLast()); preconditionFailure("truncated frame accepted") }
    catch is SpeechError {}
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = try Library(folder: folder)
    let voiceURL = folder.appendingPathComponent("ready-voice.wav")
    precondition(!SpeechReadyTone(personalVoiceURL: voiceURL).hasPersonalVoice)
    try cue.write(to: voiceURL)
    precondition(SpeechReadyTone(personalVoiceURL: voiceURL).hasPersonalVoice)

    let bundled = URL(fileURLWithPath: "Resources/ready-voice.wav")
    precondition(SpeechReadyTone(personalVoiceURL: folder, fallbackVoiceURL: bundled).hasPersonalVoice)
    precondition(SpeechAction.input.defaultChord.label == "⌘↓")

    var providers = [FixtureLive]()
    var typed = [String]()
    var focus = true
    var failDraft = false
    let mic = FixtureMic()
    var services = SpeechServices()
    var cues = 0
    var restores = 0
    services.resumeMedia = { restores += 1 }
    var pauseCount = 0
    var waitForPause = false
    var pauseFails = false
    services.pauseMedia = {
      pauseCount += 1
      while waitForPause { try await Task.sleep(for: .milliseconds(5)) }
      if pauseFails { throw SpeechError("请先暂停播放器") }
    }
    var requestedTerms = [String]()
    var holdCue = false
    var failCue = false
    services.recordingCue = {
      precondition(mic.cueSuppressed)
      cues += 1
      while holdCue { try await Task.sleep(for: .milliseconds(2)) }
      return !failCue
    }
    services.localVocabulary = { "OpenAI，Google AI Studio、openai" }
    services.permission = { true }
    services.readSecret = { $0 == "google" ? "fixture" : nil }
    services.recorder = { mic }
    services.recognize = { _, _, terms in
      requestedTerms = terms
      let socket = FixtureLive()
      providers.append(socket)
      return socket
    }
    var gesture = RecordingGesture.toggle
    var draftRequests = 0
    services.gesture = { gesture }
    services.draft = { _, _ in
      draftRequests += 1
      return FixtureDraft(fails: failDraft)
    }
    var copies = [String]()
    var automatic = true
    services.autoInsert = { automatic }
    services.copyText = {
      copies.append($0)
      return true
    }
    services.destination = {
      { text in
        guard focus else { return false }
        typed.append(text)
        return true
      }
    }
    let session = Dictation(library, services: services)
    func start(_ mode: EntryMode) async throws -> FixtureLive {
      let count = providers.count
      session.press(mode)
      try await until { providers.count == count + 1 && providers.last?.continuation != nil }
      return providers.last!
    }
    session.press(.input)
    session.release()
    await Task.yield()
    precondition(!session.busy && mic.starts == 0)
    var transcript = Transcript()
    transcript.apply(["interimInputTranscription": ["text": "周四"]])
    transcript.apply(["interimInputTranscription": ["text": "周五"]])
    precondition(transcript.confirmed == "" && transcript.interim == "周五")
    transcript.apply(["inputTranscription": ["text": "周五"]])
    precondition(transcript.confirmed == "周五" && transcript.interim == "")
    let first = try await start(.input)
    session.press(.note)
    session.release()
    session.release()
    let drained = try first.stopped?()
    precondition(drained?.1 == true && mic.stops == 1)
    first.end("周五")
    try await until { !session.busy }
    precondition(typed == ["成稿 周五"] && session.entries.first?.state == .inserted)

    let stale = try await start(.input)
    session.cancel()
    let note = try await start(.note)
    stale.preview?(Transcript(confirmed: "过期", interim: ""))
    stale.end("过期")
    session.release()
    note.end("日记")
    try await until { !session.busy }
    precondition(
      session.entries.count == 2 && typed.count == 1 && session.entries.first?.state == .note)
    let changed = try await start(.input)
    focus = false
    session.release()
    changed.end("窗口已切换")
    try await until { !session.busy }
    precondition(
      session.entries.first?.state == .copied && typed.count == 1 && copies == ["成稿 窗口已切换"])
    automatic = false
    focus = true
    let clipboard = try await start(.input)
    session.release()
    clipboard.end("手动粘贴")
    try await until { !session.busy }
    precondition(copies.last == "成稿 手动粘贴" && typed.count == 1)

    let cut = try await start(.input)
    cut.preview?(Transcript(confirmed: "API ", interim: "credit"))
    cut.disconnect()
    try await until { !session.busy }
    let partial = session.entries.first!
    precondition(
      partial.raw == "API " && partial.interim == "credit" && partial.state == .review
        && partial.hasAudio)
    let retry = Task { await session.retryAudio(partial) }
    try await until { providers.last !== cut && providers.last?.continuation != nil }
    providers.last!.end("API credit")
    await retry.value
    let restored = session.entries.first!
    precondition(
      restored.id == partial.id && restored.raw == "API credit" && restored.state == .needsDraft)
    await session.recover(restored, text: restored.raw, redraft: false)
    precondition(session.entries.first?.draft == "API credit" && typed.count == 1)
    failDraft = true
    let failed = try await start(.note)
    session.release()
    failed.end("保留原文")
    try await until { !session.busy }
    precondition(
      session.entries.first?.raw == "保留原文" && session.entries.first?.state == .needsDraft)
    failDraft = false
    await session.recover(session.entries.first!, text: "保留原文", redraft: true)
    precondition(session.entries.first?.state == .note)
    // First release leaves a toggle session recording. Repeats, other shortcuts and a late
    // key-up must not end it or start another session.
    let priorCount = providers.count
    session.shortcut(.input, pressed: true)
    session.shortcut(.input, pressed: true)
    session.shortcut(.input, pressed: false)
    try await until { providers.count == priorCount + 1 && providers.last?.continuation != nil }
    let toggle = providers.last!
    session.shortcut(.note, pressed: true)
    session.shortcut(.note, pressed: false)
    let stillRunning = try toggle.stopped?()
    precondition(stillRunning?.1 == false)
    toggle.preview?(Transcript(confirmed: "周四见", interim: ""))
    let requestsBefore = draftRequests
    let copiesBefore = copies.count
    let restoresBeforeRelease = restores
    mic.delayClose = true
    session.shortcut(.input, pressed: true)
    session.shortcut(.input, pressed: false)
    let draining = try toggle.stopped?()
    precondition(draining?.1 == false && draftRequests == requestsBefore + 1)
    precondition(restores == restoresBeforeRelease)
    mic.closed?()
    precondition(restores == restoresBeforeRelease + 1)
    mic.closed = nil
    mic.delayClose = false
    let drainedToggle = try toggle.stopped?()
    precondition(drainedToggle?.1 == true)
    await Task.yield()
    precondition(copies.count == copiesBefore)
    toggle.end("周五见")
    try await until { !session.busy }
    precondition(copies.last == "成稿 周五见" && draftRequests == requestsBefore + 2)

    gesture = .hold
    session.shortcut(.note, pressed: true)
    try await until { providers.count == priorCount + 2 && providers.last?.continuation != nil }
    let hold = providers.last!
    hold.preview?(Transcript(confirmed: "明天", interim: "开会"))
    let holdBefore = draftRequests
    session.shortcut(.note, pressed: false)
    precondition(draftRequests == holdBefore)
    let stoppedHold = try hold.stopped?()
    precondition(stoppedHold?.1 == true)
    hold.preview?(Transcript(confirmed: "明天开会", interim: ""))
    precondition(draftRequests == holdBefore + 1)
    hold.end("明天开会")
    try await until { !session.busy }
    precondition(session.entries.first?.draft == "成稿 明天开会" && draftRequests == holdBefore + 1)
    gesture = .toggle
    session.shortcut(.note, pressed: true)
    session.shortcut(.note, pressed: false)
    session.shortcut(.note, pressed: true)
    session.shortcut(.note, pressed: false)
    await Task.yield()
    precondition(!session.busy && providers.count == priorCount + 2)
    mic.bytes = 0
    let beforeCues = cues
    let beforeWarmStarts = mic.starts, beforeWarmProviders = providers.count
    session.press(.input)
    try await until { mic.starts > beforeWarmStarts }
    precondition(mic.cueSuppressed && cues == beforeCues && providers.count == beforeWarmProviders)
    session.cancel()
    session.press(.note)
    try await until { mic.starts == beforeWarmStarts + 2 }
    holdCue = true
    mic.bytes = 4  // First silent device packet proves the microphone is running.
    try await until { cues == beforeCues + 1 }
    precondition(mic.cueSuppressed && !session.canFinish && providers.count == beforeWarmProviders)
    holdCue = false
    try await until { providers.count == beforeWarmProviders + 1 && providers.last?.continuation != nil }
    precondition(!mic.cueSuppressed && session.canFinish)
    let quiet = providers.last!
    let firstPacket = try quiet.stopped?()
    precondition(firstPacket?.0 == 4 && firstPacket?.1 == false)
    session.release()
    quiet.end("测试提示音")
    try await until { !session.busy }
    precondition(session.entries.contains { $0.raw == "测试提示音" && $0.micReadyMs != nil })
    precondition(requestedTerms == ["OpenAI", "Google AI Studio"])
    failCue = true
    session.press(.note)
    try await until { !session.busy }
    precondition(!session.canFinish && providers.count == beforeWarmProviders + 1 && mic.cueSuppressed)
    failCue = false
    holdCue = true
    session.press(.input)
    try await until { cues == beforeCues + 3 }
    session.shortcut(.input, pressed: true)
    session.shortcut(.input, pressed: false)
    precondition(session.busy && mic.cueSuppressed)
    holdCue = false
    try await until { !session.busy }
    precondition(!session.busy && providers.count == beforeWarmProviders + 1)
    precondition(SpeechVocabulary.merged(" A、 B", terms: ["a", "C"]) == ["A", "B", "C"])
    let restoresBeforeCancel = restores
    let startsBeforePause = mic.starts, cuesBeforePause = cues, oldPauses = pauseCount
    waitForPause = true
    session.press(.input)
    try await until { pauseCount == oldPauses + 1 }
    precondition(mic.starts == startsBeforePause && cues == cuesBeforePause)
    session.release()
    waitForPause = false
    try await Task.sleep(for: .milliseconds(25))
    precondition(!session.busy && mic.starts == startsBeforePause && cues == cuesBeforePause)
    precondition(restores == restoresBeforeCancel + 1)
    pauseFails = true
    session.press(.note)
    try await until { !session.busy }
    precondition(session.message == "请先暂停播放器" && mic.starts == startsBeforePause && cues == cuesBeforePause)
    precondition(restores == restoresBeforeCancel + 2)
    pauseFails = false
    let afterPause = try await start(.input)
    try await until { cues == cuesBeforePause + 1 }
    precondition(mic.starts == startsBeforePause + 1 && pauseCount == oldPauses + 3)
    session.release()
    afterPause.end("已暂停音乐")
    try await until { !session.busy }
    let changedTail = session.entries.first { $0.raw == "周五见" }
    precondition(changedTail?.earlyDraftOutcome == "尾句更新后重新整理")
    precondition(session.entries.contains { $0.raw == "明天开会" && $0.earlyDraftOutcome == "命中" })
    var goodbyeCount = 0
    var holdGoodbye = true
    services.completionCue = {
      goodbyeCount += 1
      while holdGoodbye { try? await Task.sleep(for: .milliseconds(2)) }
      return true
    }
    let withGoodbye = Dictation(library, services: services)
    let initialRestores = restores, providerCount = providers.count
    withGoodbye.press(.note)
    try await until { providers.count == providerCount + 1 && providers.last?.continuation != nil }
    withGoodbye.release()
    providers.last!.end("完成后播放")
    try await until { goodbyeCount == 1 }
    let saved = try library.history(limit: 1)
    precondition(saved.first?.draft == "成稿 完成后播放" && restores == initialRestores)
    withGoodbye.cancel()
    precondition(withGoodbye.busy && !withGoodbye.canCancel)
    holdGoodbye = false
    try await until { !withGoodbye.busy }
    precondition(restores == initialRestores + 1 && goodbyeCount == 1)
    let pageFolder = folder.appendingPathComponent("paging")
    let pages = try Library(folder: pageFolder)
    var fixtures = [Entry]()
    for i in 0..<83 {
      var row = Entry(mode: .note, liveModel: "fixture", draftModel: "fixture")
      row.created = "2026-01-01T00:00:00Z" // Ties retain insertion order across page boundaries.
      row.state = .note
      row.hasAudio = true
      row.syncSite = "https://example.invalid"
      row.textSent = true
      row.audioSent = i != 5
      try pages.save(row)
      fixtures.append(row)
    }
    let paged = Dictation(pages, services: services)
    precondition(paged.entries.count == 40 && paged.entries.first?.id == fixtures[82].id)
    paged.loadHistory(page: 1)
    precondition(paged.hasOlderEntries && paged.entries.first?.id == fixtures[42].id)
    paged.loadHistory(page: 2)
    precondition(!paged.hasOlderEntries && paged.entries.map(\.id) == fixtures.prefix(3).reversed().map(\.id))
    let sameSite = try pages.pendingIDs(site: "https://example.invalid")
    let changedSite = try pages.pendingIDs(site: "https://other.invalid")
    precondition(sameSite == [fixtures[5].id] && changedSite == fixtures.map(\.id))
    var crash = Entry(mode: .input, liveModel: "test", draftModel: "test")
    crash.state = .inserting
    try library.save(crash)
    let active = Entry(mode: .note, liveModel: "test", draftModel: "test")
    try library.save(active)
    try (PCMFile.header(0) + Data([0, 0, 0, 0])).write(to: library.audio(active.id))
    let reopened = try Library(folder: folder).history(limit: 100)
    precondition(reopened.first { $0.id == crash.id }?.state == .copy)
    precondition(reopened.first { $0.id == active.id }?.hasAudio == true)
    let wav = try Data(contentsOf: library.audio(active.id))
    precondition(wav.prefix(44) == PCMFile.header(4))
    print(
      "Speech native checks passed: key release, interim replacement, late callback, two modes, focus fallback, offline recovery, draft retry and crash recovery."
    )
  }
}
