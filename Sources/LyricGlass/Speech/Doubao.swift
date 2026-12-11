import Foundation
import zlib

enum DoubaoWire {
  static func frame(type: UInt8, payload: Data) -> Data {
    // V1, one header word, uncompressed; configuration is JSON and audio is raw PCM.
    var data = Data([0x11, type, type == 0x10 ? 0x10 : 0, 0])
    var count = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
    data.append(payload)
    return data
  }

  static func configuration(terms: [String]) throws -> Data {
    var request: [String: Any] = [
      "model_name": "bigmodel", "enable_itn": true, "enable_punc": true,
      "result_type": "full", "show_utterances": true, "enable_nonstream": true, "ssd_version": "200",
    ]
    if !terms.isEmpty {
      let context = try JSONSerialization.data(withJSONObject: ["hotwords": terms.map { ["word": $0] }])
      request["corpus"] = ["context": String(decoding: context, as: UTF8.self)]
    }
    return try frame(type: 0x10, payload: JSONSerialization.data(withJSONObject: [
      "user": ["uid": "lyricglass"], "request": request,
      "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1],
    ]))
  }

  private static func gunzip(_ data: Data) throws -> Data {
    var stream = z_stream()
    guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
      throw SpeechError("无法读取豆包的压缩回复")
    }
    defer { inflateEnd(&stream) }
    return try data.withUnsafeBytes { raw in
      stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
      stream.avail_in = UInt32(raw.count)
      var output = Data()
      var block = [UInt8](repeating: 0, count: 16384)
      repeat {
        let status = block.withUnsafeMutableBufferPointer { ptr in
          stream.next_out = ptr.baseAddress
          stream.avail_out = UInt32(ptr.count)
          return inflate(&stream, Z_NO_FLUSH)
        }
        output.append(contentsOf: block.prefix(block.count - Int(stream.avail_out)))
        guard output.count <= 8_388_608 else { throw SpeechError("豆包回复过大") }
        if status == Z_STREAM_END { return output }
        guard status == Z_OK else { throw SpeechError("豆包返回了损坏的压缩数据") }
      } while true
    }
  }

  static func response(_ data: Data) throws -> (text: Transcript?, last: Bool) {
    let invalid = SpeechError("豆包返回了无法读取的转写数据")
    guard data.count >= 4, data[0] >> 4 == 1 else { throw invalid }
    var pos = Int(data[0] & 15) * 4
    guard pos >= 4 else { throw invalid }
    func word() throws -> UInt32 {
      guard pos + 4 <= data.count else { throw invalid }
      defer { pos += 4 }
      return data[pos..<pos + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }
    let type = data[1] >> 4, flags = data[1] & 15
    if type == 15 { throw SpeechError("豆包转写失败（服务码 " + String(try word()) + "）") }
    guard type == 9 else { throw invalid }
    if flags & 1 != 0 { _ = try word() }
    let length = Int(try word())
    guard length == data.count - pos else { throw invalid }
    var payload = data.subdata(in: pos..<data.count)
    switch data[2] & 15 {
    case 0: break
    case 1: payload = try gunzip(payload)
    default: throw invalid
    }
    let last = flags & 2 != 0
    guard let json = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else { throw invalid }
    guard let result = json["result"] as? [String: Any], let full = result["text"] as? String,
          !full.isEmpty else { return (nil, last) }
    if last { return (Transcript(confirmed: full), true) }
    let parts = result["utterances"] as? [[String: Any]] ?? []
    let stable = parts.prefix { $0["definite"] as? Bool == true }.compactMap { $0["text"] as? String }.joined()
    let confirmed = full.hasPrefix(stable) ? stable : ""
    return (Transcript(confirmed: confirmed, interim: String(full.dropFirst(confirmed.count))), false)
  }
}

@MainActor final class DoubaoLive: LiveRecognizing {
  let key: String, terms: [String]
  var cloud = false
  private var socket: URLSessionWebSocketTask?
  init(key: String, terms: [String]) { self.key = key; self.terms = terms }
  func cancel() { socket?.cancel(with: .goingAway, reason: nil) }

  func run(url: URL, snapshot: @escaping () throws -> (bytes: UInt64, stopped: Bool),
           preview: @escaping (Transcript) -> Void) async throws -> String {
    var request: URLRequest
    if cloud {
      request = URLRequest(url: URL(string: "wss://yufan.ai/api/speech/v1/live/doubao")!)
      request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    } else {
      request = URLRequest(url: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!)
      request.setValue(key, forHTTPHeaderField: "X-Api-Key")
      request.setValue(SpeechModels.doubao, forHTTPHeaderField: "X-Api-Resource-Id")
      request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
    }
    let ws = URLSession.shared.webSocketTask(with: request)
    ws.maximumMessageSize = 8_388_608
    socket = ws
    ws.resume()
    func timeout() -> Task<Void, Never> {
      Task {
        do { try await Task.sleep(for: .seconds(10)); ws.cancel(with: .goingAway, reason: nil) }
        catch {}
      }
    }
    var deadline = timeout()
    var sender: Task<Void, Never>?
    var sendFailure: Error?
    var sentLast = false
    defer { deadline.cancel(); sender?.cancel(); cancel(); socket = nil }
    func receive() async throws -> (text: Transcript?, last: Bool) {
      guard case .data(let data) = try await ws.receive() else { throw SpeechError("豆包回复格式不正确") }
      return try DoubaoWire.response(data)
    }
    do {
      try await ws.send(.data(DoubaoWire.configuration(terms: terms)))
      _ = try await receive() // Server acknowledges the full client request before the first PCM packet.
      deadline.cancel()
      sender = Task {
        do {
          let file = try FileHandle(forReadingFrom: url)
          defer { try? file.close() }
          try file.seek(toOffset: 44)
          var offset: UInt64 = 0
          while !Task.isCancelled {
            let sample = try snapshot()
            guard sample.bytes >= offset else { throw SpeechError("录音文件长度发生变化") }
            let remaining = sample.bytes - offset
            // Keep the tail until stop so the terminal frame carries actual audio.
            if !sample.stopped && remaining <= 6400 { try await Task.sleep(for: .milliseconds(12)); continue }
            guard remaining > 0 else { throw SpeechError("没有录到声音") }
            let n = Int(min(remaining, 6400))
            guard let bytes = try file.read(upToCount: n), bytes.count == n else { throw SpeechError("录音读取不完整") }
            sentLast = sample.stopped && remaining == UInt64(n)
            if sentLast { deadline = timeout() }
            try await ws.send(.data(DoubaoWire.frame(type: sentLast ? 0x22 : 0x20, payload: bytes)))
            offset += UInt64(n)
            if sentLast { return }
            if remaining > 12800 { try await Task.sleep(for: .milliseconds(100)) }
          }
        } catch { sendFailure = error; ws.cancel(with: .goingAway, reason: nil) }
      }
      var lastText = Transcript()
      while true {
        try Task.checkCancellation()
        let packet = try await receive()
        if let text = packet.text { lastText = text; preview(text) }
        if packet.last {
          guard sentLast else { throw SpeechError("豆包提前结束了转写，本地录音可在历史中恢复") }
          guard lastText.interim.isEmpty else { throw SpeechError("豆包没有确认最后一句，可从历史中的原音重试") }
          let text = lastText.confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty else { throw SpeechError("豆包没有识别到清晰的语音") }
          return text
        }
      }
    } catch {
      if let sendFailure { throw sendFailure }
      if let status = (ws.response as? HTTPURLResponse)?.statusCode, status >= 400 {
        throw SpeechError("豆包连接失败（HTTP " + String(status) + "），请检查语音 API Key 和 2.0 小时版服务")
      }
      throw error
    }
  }
}
