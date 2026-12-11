import AppKit
import CryptoKit

@MainActor final class CloudAccount: ObservableObject {
  static let account = "speech-cloud-device-v1"
  @Published private(set) var token: String?
  @Published private(set) var status: String
  @Published private(set) var pairing = false
  private var task: Task<Void, Never>?
  private let site = URL(string: "https://yufan.ai")!
  init() {
    let stored = Secrets.read(Self.account)
    token = stored
    status = stored == nil ? "登录后即可使用语音服务" : "已登录 · 免费使用"
  }
  private func call(_ path: String, _ body: [String: String], token: String? = nil) async throws -> [String: Any] {
    var req = URLRequest(url: site.appendingPathComponent("api/speech/v1/" + path))
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    req.httpBody = try JSONEncoder().encode(body)
    let (data,r) = try await URLSession.shared.data(for: req)
    let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    let code = (r as? HTTPURLResponse)?.statusCode ?? 0
    if code == 401, token != nil { clear() }
    guard (200..<300).contains(code) else { throw SpeechError(result["error"] as? String ?? "服务连接失败（HTTP \(code)）") }
    return result
  }
  func begin() {
    guard !pairing else { return }
    pairing = true
    status = "正在打开 Google 登录"
    task = Task {
      defer { pairing = false }
      do {
        func encode(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"") }
        var bytes = [UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes) == errSecSuccess else { throw SpeechError("无法生成配对请求") }
        let verifier = encode(Data(bytes))
        let pair = try await call("pair",["challenge":encode(Data(SHA256.hash(data:Data(verifier.utf8))))])
        guard let id = pair["id"] as? String, UUID(uuidString:id) != nil else { throw SpeechError("配对响应无效") }
        status = "请在浏览器中授权 · 配对号 " + id.prefix(8)
        guard NSWorkspace.shared.open(URL(string:"https://yufan.ai/speech/login?pair="+id)!) else { throw SpeechError("无法打开浏览器") }
        let deadline = ContinuousClock.now + .seconds(600)
        while ContinuousClock.now < deadline {
          try await Task.sleep(for:.seconds(2.5))
          let reply = try await call("exchange",["id":id,"verifier":verifier])
          if reply["pending"] as? Bool == true { continue }
          guard let value = reply["token"] as? String, value.count == 43 else { throw SpeechError("设备凭证无效") }
          try Secrets.save(value,Self.account)
          token = value
          status = "已登录 · 免费使用"
          return
        }
        throw SpeechError("登录已过期，请重试")
      } catch { status = error.localizedDescription }
    }
  }
  private func clear() {
    SecItemDelete(Secrets.query(Self.account) as CFDictionary)
    token = nil
    status = "请登录 yufan.ai"
  }
  func logout() async {
    guard let token else { return }
    do { _ = try await call("logout",[:],token:token); clear() }
    catch { status = error.localizedDescription }
  }
  func check() async {
    guard let existing = token else { return }
    var req = URLRequest(url:site.appendingPathComponent("api/speech/v1/status"))
    req.setValue("Bearer " + existing,forHTTPHeaderField:"Authorization")
    if let (_, reply) = try? await URLSession.shared.data(for:req),
       (reply as? HTTPURLResponse)?.statusCode == 401, token == existing { clear() }
  }
  func text(_ path: String, _ body: [String:String], using token: String) async throws -> String {
    let result = try await call(path,body,token:token)
    guard let text = result["text"] as? String, !text.isEmpty else { throw SpeechError("服务未返回文字") }
    return text
  }
}
struct CloudDraft: Drafting {
  let account: CloudAccount, token: String, model: String
  func make(raw: String, mode: EntryMode, styles: [String]) async throws -> String {
    try await account.text("draft",["raw":raw,"mode":mode.rawValue,"model":model],using:token)
  }
}
@MainActor final class CloudFile: LiveRecognizing {
  let account: CloudAccount, token: String, model: String, terms: [String]
  init(_ account: CloudAccount,_ token: String,_ model: String,_ terms: [String]){
    self.account=account;self.token=token;self.model=model;self.terms=terms
  }
  func cancel() {}
  func run(url: URL, snapshot: @escaping () throws -> (bytes: UInt64, stopped: Bool), preview: @escaping (Transcript) -> Void) async throws -> String {
    while !(try snapshot().stopped) { try await Task.sleep(for:.milliseconds(80)) }
    let audio=try Data(contentsOf:url,options:.mappedIfSafe)
    guard audio.count>44 else { throw SpeechError("没有录到声音") }
    var result=[String](), offset=44
    while offset<audio.count {
      try Task.checkCancellation()
      let end=min(offset+32000*300,audio.count)
      let body=["model":model,"pcm":audio.subdata(in:offset..<end).base64EncodedString(),"terms":terms.prefix(64).joined(separator:"、")]
      result.append(try await account.text("file",body,using:token))
      offset=end
    }
    return result.joined(separator:"\n")
  }
}
