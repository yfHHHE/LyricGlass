import AppKit
import CryptoKit

struct Preference: Codable {
  let kind: String
  let value: String
}
private func url64(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(
    of: "/", with: "_"
  ).replacingOccurrences(of: "=", with: "")
}
@MainActor final class ArchiveSync: ObservableObject {
  let library: Library
  let site: URL
  let account: String
  var verifier: String?
  @Published var status: String
  @Published var paired: Bool
  @Published var pairing = false
  private var token: String?
  private var running = false
  private var failures = [String: (attempt: Int, after: Date)]()
  private var lastPreferences = Date.distantPast
  private var cacheKey: String { "speech-preferences-" + site.absoluteString }
  var preferences: [Preference] {
    (try? JSONDecoder().decode(
      [Preference].self, from: UserDefaults.standard.data(forKey: cacheKey) ?? Data())) ?? []
  }
  init(library: Library, readSecret: (String) -> String? = Secrets.read) {
    self.library = library
    let configured = ProcessInfo.processInfo.environment["SPEECH_URL"].flatMap(URL.init(string:))
    if let u = configured, ["localhost", "127.0.0.1"].contains(u.host), u.scheme == "http" {
      site = URL(string: "http://" + u.host! + (u.port.map { ":" + String($0) } ?? ""))!
    } else {
      site = URL(string: "https://yufan.ai")!
    }
    account = "device-" + site.absoluteString
    token = readSecret(account)
    paired = token != nil
    status = token != nil ? "已连接" : "仅保存到本机"
  }
  func begin() {
    var r = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, r.count, &r) == errSecSuccess else {
      status = "无法创建配对请求"
      return
    }
    let v = url64(Data(r))
    verifier = v
    pairing = true
    let challenge = url64(Data(SHA256.hash(data: Data(v.utf8))))
    NSWorkspace.shared.open(
      URL(string: site.absoluteString + "/speech/device.html?challenge=" + challenge)!)
  }
  private func request(
    _ path: String, method: String = "GET", body: Data? = nil, file: URL? = nil, mime: String = "application/json"
  ) async throws -> Data {
    var req = URLRequest(url: site.appendingPathComponent("api/speech/device/" + path))
    req.httpMethod = method
    req.httpBody = body
    req.timeoutInterval = 30
    req.setValue(mime, forHTTPHeaderField: "Content-Type")
    if path != "exchange", let token {
      req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    }
    let d: Data, r: URLResponse
    if let file { (d, r) = try await URLSession.shared.upload(for: req, fromFile: file) }
    else { (d, r) = try await URLSession.shared.data(for: req) }
    let code = (r as? HTTPURLResponse)?.statusCode ?? 0
    if code == 401 && path != "exchange" {
      paired = false
      token = nil
      SecItemDelete(Secrets.query(account) as CFDictionary)
    }
    guard (200..<300).contains(code) else { throw SpeechError("同步请求失败（HTTP " + String(code) + "）") }
    return d
  }
  func exchange(_ code: String) async {
    guard let verifier else { return }
    do {
      let data = try await request(
        "exchange", method: "POST",
        body: JSONEncoder().encode([
          "code": code.trimmingCharacters(in: .whitespacesAndNewlines), "verifier": verifier,
        ]))
      guard let t = (try JSONSerialization.jsonObject(with: data) as? [String: String])?["token"]
      else { throw SpeechError("无效的设备授权") }
      try Secrets.save(t, account)
      token = t
      paired = true
      pairing = false
      self.verifier = nil
      status = "已授权"
      await sync()
    } catch { status = error.localizedDescription }
  }
  func sync() async {
    guard paired, !running else { return }
    running = true
    defer { running = false }
    do {
      var preferenceError: Error?
      if Date().timeIntervalSince(lastPreferences) > 60 {
        do {
          let bytes = try await request("preferences")
          _ = try JSONDecoder().decode([Preference].self, from: bytes)
          UserDefaults.standard.set(bytes, forKey: cacheKey)
          lastPreferences = Date()
        } catch {
          preferenceError = error
          if !paired { throw error }
        }
      }
      var oversized = false
      for id in try library.pendingIDs(site: site.absoluteString) {
        if let failed = failures[id], failed.after > Date() { continue }
        guard var e = try library.entry(id), e.state.ready else { continue }
        if e.syncSite != site.absoluteString {
          e.syncSite = site.absoluteString
          e.textSent = false
          e.audioSent = false
        }
        let path = "records/" + e.id
        do {
          if !e.textSent {
            let record: [String: Any] = [
              "created": e.created, "mode": e.mode.rawValue, "raw": e.raw, "draft": e.draft,
              "models": ["live": e.liveModel, "draft": e.draftModel],
            ]
            _ = try await request(
              path, method: "PUT", body: JSONSerialization.data(withJSONObject: record))
            e.textSent = true
            try library.save(e)
          }
          if e.hasAudio && !e.audioSent {
            let url = library.audio(e.id)
            if (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 32 * 1024 * 1024 {
              oversized = true
              continue
            }
            _ = try await request(
              path + "/audio", method: "PUT", file: url,
              mime: "audio/wav")
            e.audioSent = true
            try library.save(e)
          }
          failures.removeValue(forKey: e.id)
        } catch {
          let attempt = (failures[e.id]?.attempt ?? 0) + 1
          failures[e.id] = (
            attempt, Date().addingTimeInterval(min(900, 5 * pow(2, Double(min(8, attempt)))))
          )
          status = error.localizedDescription
          if !paired { return }
        }
      }
      if let preferenceError {
        status = "偏好读取失败 · " + preferenceError.localizedDescription
      } else if failures.isEmpty {
        status = oversized ? "文字已同步，超长原音保存在本机" : "同步完成"
      }
    } catch { status = error.localizedDescription }
  }
}
