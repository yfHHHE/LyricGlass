import Foundation

enum OpenAITranscription {
  // Capture writes a 44-byte WAV header followed by 16 kHz mono signed 16-bit PCM.
  // Leave room for multipart framing below the API's 25 MB per-file limit.
  static let chunkBytes = 24_000_000

  static func transcribe(url: URL, key: String, terms: [String], session: URLSession = .shared)
    async throws -> String
  {
    let audio = try Data(contentsOf: url, options: .mappedIfSafe)
    guard audio.count > 44 else { throw SpeechError("没有录到声音") }
    var start = 44
    var parts: [String] = []
    while start < audio.count {
      try Task.checkCancellation()
      let end = chunkEnd(in: audio, from: start)
      let wav = PCMFile.header(UInt32(end - start)) + audio[start..<end]
      let request = request(for: wav, key: key, terms: terms)
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        throw SpeechError(
          "OpenAI 转写失败（HTTP " + String((response as? HTTPURLResponse)?.statusCode ?? 0) + "）")
      }
      struct Result: Decodable { let text: String }
      let text = try JSONDecoder().decode(Result.self, from: data).text.trimmingCharacters(
        in: .whitespacesAndNewlines)
      if !text.isEmpty { parts.append(text) }
      start = end
    }
    guard !parts.isEmpty else { throw SpeechError("没有识别到清晰的语音") }
    return parts.joined(separator: "\n")
  }

  static func chunkEnd(in audio: Data, from start: Int) -> Int {
    let limit = start + chunkBytes
    guard limit < audio.count else { return audio.count }
    // Prefer the quietest 20 ms in the last three seconds to avoid cutting through a word.
    var cut = limit
    var lowest = Int.max
    for i in stride(from: limit - 96_000, to: limit, by: 640) {
      var volume = 0
      for j in stride(from: i, to: i + 640, by: 2) {
        let bits = UInt16(audio[j]) | UInt16(audio[j + 1]) << 8
        volume += abs(Int(Int16(bitPattern: bits)))
      }
      if volume < lowest {
        lowest = volume
        cut = i + 320
      }
    }
    return cut
  }

  static func request(for wav: Data, key: String, terms: [String]) -> URLRequest {
    let boundary = UUID().uuidString
    var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 150
    request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    request.setValue(
      "multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
    var body = Data()
    func field(_ name: String, _ value: String) {
      body.append(
        contentsOf:
          "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
          .utf8)
    }
    field("model", SpeechModels.openAIFile)
    for language in ["zh", "en"] { field("languages[]", language) }
    for term in terms
    where !term.isEmpty
      && term.rangeOfCharacter(from: CharacterSet(charactersIn: "<>").union(.newlines)) == nil
    {
      field("keywords[]", term)
    }
    body.append(
      contentsOf:
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n"
        .utf8)
    body.append(wav)
    body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
    request.httpBody = body
    return request
  }
}
