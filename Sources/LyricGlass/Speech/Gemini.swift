import Foundation

struct Transcript {
  var confirmed = ""
  var interim = ""
  mutating func apply(_ content: [String: Any]) {
    if let part = content["inputTranscription"] as? [String: Any],
      let text = part["text"] as? String
    {
      confirmed += text
      interim = ""
    }
    if let part = content["interimInputTranscription"] as? [String: Any],
      let text = part["text"] as? String
    {
      interim = text
    }
  }
}

@MainActor protocol LiveRecognizing: AnyObject {
  func run(
    url: URL, snapshot: @escaping () throws -> (bytes: UInt64, stopped: Bool),
    preview: @escaping (Transcript) -> Void
  ) async throws -> String
  func cancel()
}
protocol Drafting {
  func make(raw: String, mode: EntryMode, styles: [String]) async throws -> String
}

@MainActor final class GeminiLive: LiveRecognizing {
  let key: String, model: String, terms: [String]
  private var endingTurn = false
  var cloud = false
  var socket: URLSessionWebSocketTask?
  init(key: String, model: String, terms: [String]) {
    self.key = key
    self.model = model
    self.terms = terms
  }
  func cancel() {
    socket?.cancel(with: .goingAway, reason: nil)
    socket = nil
  }
  private func send(_ body: [String: Any], _ ws: URLSessionWebSocketTask) async throws {
    try await ws.send(
      .string(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)))
  }
  func run(
    url: URL, snapshot: @escaping () throws -> (bytes: UInt64, stopped: Bool),
    preview: @escaping (Transcript) -> Void
  ) async throws -> String {
    var req: URLRequest
    if cloud {
      req = URLRequest(url: URL(string:"wss://yufan.ai/api/speech/v1/live/google")!)
      req.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
    } else {
      req = URLRequest(
        url: URL(
          string:
            "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        )!)
      req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
    }
    let ws = URLSession.shared.webSocketTask(with: req)
    socket = ws
    ws.resume()
    var ready = false
    var complete = false
    var turnEnded = false
    var finalAfterEnd = false
    var transcript = Transcript()
    var lastUpdate = Date.distantPast
    var receiveError: Error?
    let receiver = Task {
      do {
        while !Task.isCancelled {
          let message = try await ws.receive()
          let data: Data
          switch message {
          case .string(let s): data = Data(s.utf8)
          case .data(let d): data = d
          @unknown default: continue
          }
          guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
          }
          if body["error"] != nil { throw SpeechError("Google 拒绝实时转写，请检查密钥和模型权限") }
          if body["setupComplete"] != nil { ready = true }
          if let c = body["serverContent"] as? [String: Any] {
            if c["interimInputTranscription"] != nil || c["inputTranscription"] != nil {
              transcript.apply(c)
              lastUpdate = Date()
              preview(transcript)
            }
            if endingTurn, let final = c["inputTranscription"] as? [String: Any],
              let value = final["text"] as? String, !value.isEmpty
            {
              finalAfterEnd = true
            }
            if endingTurn && c["turnComplete"] as? Bool == true { turnEnded = true }
            if endingTurn && (c["turnComplete"] as? Bool == true || c["inputTranscription"] != nil)
            {
              complete = true
            }
          }
        }
      } catch {
        if let reason = ws.closeReason.flatMap({ String(data: $0, encoding: .utf8) }),
          !reason.isEmpty
        {
          receiveError = SpeechError(
            "Google Live 关闭连接（" + String(ws.closeCode.rawValue) + "）：" + String(reason.prefix(200)))
        } else {
          receiveError = error
        }
      }
    }
    // A stuck transport must also interrupt an outstanding send.
    let setupTimeout = Task {
      try await Task.sleep(nanoseconds: 12_000_000_000)
      if !ready { ws.cancel(with: .goingAway, reason: nil) }
    }
    var finishTimeout: Task<Void, Error>?
    defer {
      setupTimeout.cancel()
      finishTimeout?.cancel()
      receiver.cancel()
      cancel()
    }
    try await send(
      [
        "setup": [
          "model": "models/" + model, "generationConfig": ["responseModalities": ["TEXT"]],
          "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]],
          "inputAudioTranscription": [
            "languageCodes": ["zh-CN", "en-US"], "mode": "VERBATIM", "customVocabulary": terms,
          ],
        ]
      ], ws)
    while !ready {
      try Task.checkCancellation()
      if let receiveError { throw receiveError }
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    try file.seek(toOffset: 44)
    try await send(["realtimeInput": ["activityStart": [String: String]()]], ws)
    var offset: UInt64 = 0
    while true {
      try Task.checkCancellation()
      if let receiveError { throw receiveError }
      let sample = try snapshot()
      if sample.stopped && finishTimeout == nil {
        finishTimeout = Task {
          try await Task.sleep(nanoseconds: 10_000_000_000)
          ws.cancel(with: .goingAway, reason: nil)
        }
      }
      if offset < sample.bytes,
        let data = try file.read(upToCount: Int(min(16000, sample.bytes - offset))), !data.isEmpty
      {
        try await send(
          [
            "realtimeInput": [
              "audio": ["mimeType": "audio/pcm;rate=16000", "data": data.base64EncodedString()]
            ]
          ], ws)
        offset += UInt64(data.count)
        continue
      }
      if sample.stopped { break }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    endingTurn = true
    try await send(["realtimeInput": ["activityEnd": [String: String]()]], ws)
    while !(complete && transcript.interim.isEmpty && !transcript.confirmed.isEmpty
      && ((turnEnded && finalAfterEnd) || Date().timeIntervalSince(lastUpdate) > 0.30))
    {
      try Task.checkCancellation()
      if let receiveError { throw receiveError }
      if complete && transcript.confirmed.isEmpty && transcript.interim.isEmpty && offset == 0 {
        throw SpeechError("没有录到声音")
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    return transcript.confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct GeminiDraft: Drafting {
  let key: String, model: String
  func make(raw: String, mode: EntryMode, styles: [String]) async throws -> String {
    let body: [String: Any] = [
      "model": model, "store": false,
      "generation_config": ["thinking_level": model == SpeechModels.fastDraft ? "minimal" : "low"],
      "system_instruction": DraftPrompt.instructions,
      "input": try DraftPrompt.input(raw: raw, mode: mode, styles: styles),
    ]
    return try await GeminiInteraction.text(key: key, body: body, operation: "成稿")
  }
}

private enum GeminiInteraction {
  static func text(key: String, body: [String: Any], operation: String) async throws -> String {
    var req = URLRequest(
      url: URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!)
    req.httpMethod = "POST"
    req.timeoutInterval = 40
    req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, response) = try await URLSession.shared.data(for: req)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw SpeechError(
        "Google " + operation + "失败（HTTP " + String((response as? HTTPURLResponse)?.statusCode ?? 0)
          + "）")
    }
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    let steps = (json["steps"] as? [[String: Any]] ?? []).filter {
      $0["type"] as? String == "model_output"
    }
    let parts =
      json["outputs"] as? [[String: Any]]
      ?? steps.flatMap { $0["content"] as? [[String: Any]] ?? [] }
    let text =
      (json["output_text"] as? String
      ?? parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
      .joined()).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw SpeechError("Google 未返回" + operation + "文字") }
    return text
  }
}

@MainActor final class FileTranscription: LiveRecognizing {
  let key: String, model: String, terms: [String]
  init(key: String, model: String, terms: [String]) {
    self.model = model
    self.key = key
    self.terms = terms
  }
  func cancel() {}  // Cancelling the owning capture Task also cancels URLSession.
  func run(
    url: URL, snapshot: @escaping () throws -> (bytes: UInt64, stopped: Bool),
    preview: @escaping (Transcript) -> Void
  ) async throws -> String {
    while !(try snapshot().stopped) { try await Task.sleep(nanoseconds: 80_000_000) }
    try Task.checkCancellation()
    if model == SpeechModels.openAIFile {
      return try await OpenAITranscription.transcribe(url: url, key: key, terms: terms)
    }
    let audio = try Data(contentsOf: url, options: .mappedIfSafe)
    guard audio.count > 44 else { throw SpeechError("没有录到声音") }
    let body: [String: Any] = [
      "model": SpeechModels.file, "store": false,
      "input": [["type": "audio", "mime_type": "audio/wav", "data": audio.base64EncodedString()]],
      "generation_config": [
        "transcription_config": ["language_codes": ["zh-CN", "en-US"], "custom_vocabulary": terms]
      ],
    ]
    return try await GeminiInteraction.text(key: key, body: body, operation: "整段转写")
  }
}

enum SpeechModels {
  static let live = "gemini-3.5-transcribe-live", file = "gemini-3.5-transcribe",
    openAIFile = "gpt-transcribe", fastDraft = "gemini-3.5-flash-lite", draft = fastDraft
  static func isFile(_ model: String) -> Bool { model == file || model == openAIFile }
  static let doubao = "volc.seedasr.sauc.duration"
  static let recognition = [
    (doubao, "豆包流式语音识别 2.0 · 实时字幕"),
    (live, "Gemini 3.5 Transcribe Live · 实时字幕"), (file, "Gemini 3.5 Transcribe · 整段"),
    (openAIFile, "OpenAI · GPT-Transcribe · 整段"),
  ]
  static let writing =
    [
      (fastDraft, "Gemini 3.5 Flash-Lite · 快速"), ("gemini-4-hydrogen", "Gemini 4 Hydrogen · 均衡"),
      ("gemini-4-neon", "Gemini 4 Neon"),
      ("gemini-4-carbon", "Gemini 4 Carbon"),
    ] + SpeechProvider.openAIModels
}
