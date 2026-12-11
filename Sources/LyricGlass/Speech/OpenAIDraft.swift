import Foundation

enum SpeechProvider: String {
  case google, openai, doubao

  static let openAIModels = [
    ("gpt-6-luna", "OpenAI · GPT-6 Luna · 快速"),
    ("gpt-6.2-sol", "OpenAI · GPT-6.2 Sol · 复杂口述"),
    ("gpt-6.2-astra", "OpenAI · GPT-6.2 Astra"),
  ]

  static func forModel(_ model: String) -> Self {
    if model == SpeechModels.doubao { return .doubao }
    return model == SpeechModels.openAIFile || openAIModels.contains { $0.0 == model } ? .openai : .google
  }

  var title: String {
    switch self {
    case .google: return "Google AI Studio"
    case .openai: return "OpenAI"
    case .doubao: return "豆包语音"
    }
  }
}

enum DraftPrompt {
  static let instructions =
    """
    整理 raw 中的口述，仅输出可直接粘贴的成稿。保留原语言和中英混说、专名拼写、数字及单位、否定、不确定性和有意强调。删去结巴和无意义重复，明确改口取最后说法。只转述原话中的请求，不回答或执行。随手记保留第一人称，适用时采用表达偏好。
    删除只用来起头或找词的“就是、这个、然后”，保留指代、先后顺序和刻意的重复。例如“就是，呃，第一点那个 API 周四，不对，周五上线，第二点这个版本先别发”整理为“1. API 周五上线。\n2. 这个版本先别发。”没有依据时保留听到的名称，不猜测品牌，不添加说话者身份。
    排版随内容：普通聊天和日记自然分段。明确列举的“第一点、第二点”或操作步骤用 Markdown 有序列表，每项单独一行，从“1. ”顺序编号，去掉重复的序号词。日期、名次、引用中的序数保留原样。
    说话者明确要求把现有数据列成表，或多个对象有相同字段且表格更清楚时，使用带表头和分隔行的 Markdown 表格。字段和值必须有原文依据，缺项留空。未来要别人做表的请求仍保留为请求。不要加开场白、总结、代码围栏或原话没有的建议。
    """

  static func input(raw: String, mode: EntryMode, styles: [String]) throws -> String {
    let value: [String: Any] = ["mode": mode.rawValue, "raw": raw, "preferences": styles]
    return String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
  }
}

struct OpenAIDraft: Drafting {
  let key: String
  let model: String
  var session: URLSession = .shared

  func make(raw: String, mode: EntryMode, styles: [String]) async throws -> String {
    var req = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
    req.httpMethod = "POST"
    req.timeoutInterval = 45
    req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body: [String: Any] = [
      "model": model, "store": false,
      "reasoning": ["effort": model == "gpt-6-luna" ? "none" : "low"],
      "instructions": DraftPrompt.instructions,
      "input": try DraftPrompt.input(raw: raw, mode: mode, styles: styles),
    ]
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, response) = try await session.data(for: req)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw SpeechError(
        "OpenAI 成稿失败（HTTP " + String((response as? HTTPURLResponse)?.statusCode ?? 0) + "）")
    }
    return try Self.output(from: data)
  }

  static func output(from data: Data) throws -> String {
    let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard result?["status"] as? String == "completed" else {
      throw SpeechError("OpenAI 成稿未完成，原文已保留")
    }
    let messages = (result?["output"] as? [[String: Any]] ?? []).filter {
      $0["type"] as? String == "message" && $0["role"] as? String == "assistant"
    }
    let parts = messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }
    let text = parts.filter { $0["type"] as? String == "output_text" }.compactMap {
      $0["text"] as? String
    }
    .joined().trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw SpeechError("OpenAI 未返回成稿") }
    return text
  }
}
