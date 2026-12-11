import Foundation
import SQLite3
import Security

struct SpeechError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

enum EntryMode: String, Codable { case input, note }
enum Delivery: String, Codable {
  case recording, review, needsDraft, inserting, inserted, copy, copied, note
  var ready: Bool { [.inserting, .inserted, .copy, .copied, .note].contains(self) }
}
struct Entry: Codable, Identifiable {
  var id = UUID().uuidString.lowercased()
  var created = ISO8601DateFormatter().string(from: Date())
  var mode: EntryMode
  var liveModel: String
  var draftModel: String
  var micReadyMs: Int?
  var finalizeMs: Int?
  var draftStartMs: Int?
  var earlyDraftOutcome: String?
  var draftMs: Int?
  var deliveryMs: Int?
  var raw = ""
  var interim = ""
  var draft = ""
  var state = Delivery.recording
  var detail = ""
  var syncSite: String?
  var textSent = false
  var audioSent = false
  var hasAudio = false
}

final class Library {
  private static let ready = "json_extract(body,'$.state') IN ('inserting','inserted','copy','copied','note')"
  private static let archivedAt = """
    coalesce(CASE WHEN json_extract(body,'$.textSent') AND
      (NOT json_extract(body,'$.hasAudio') OR json_extract(body,'$.audioSent'))
      THEN json_extract(body,'$.syncSite') END,'')
    """
  let folder: URL
  private var db: OpaquePointer?
  init(folder: URL) throws {
    self.folder = folder
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard sqlite3_open(folder.appendingPathComponent("history.sqlite").path, &db) == SQLITE_OK
    else { throw SpeechError("无法打开本地历史") }
    try execute(
      "CREATE TABLE IF NOT EXISTS entries(id TEXT PRIMARY KEY, created TEXT NOT NULL, body TEXT NOT NULL)"
    )
    try execute("CREATE INDEX IF NOT EXISTS entries_created ON entries(created)")
    try execute("CREATE INDEX IF NOT EXISTS entries_state ON entries(json_extract(body,'$.state'))")
    try execute("CREATE INDEX IF NOT EXISTS entries_archive ON entries(\(Self.archivedAt)) WHERE \(Self.ready)")
    // Persist the uncertainty before any delivery; never replay a paste after a crash.
    for var e in try read("SELECT body FROM entries WHERE json_extract(body,'$.state') IN ('recording','inserting')") {
      if e.state == .recording {
        e.state = .review
        e.hasAudio = (try? PCMFile.repair(audio(e.id))) == true
        e.detail = "上次录音中断，可回听并核对原文"
      } else {
        e.state = .copy
        e.detail = "上次写回中断，请先核对目标窗口"
      }
      try save(e)
    }
  }
  deinit { sqlite3_close(db) }
  func audio(_ id: String) -> URL { folder.appendingPathComponent(id + ".wav") }
  private func statement(_ sql: String, _ strings: [String]) throws -> OpaquePointer {
    var p: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &p, nil) == SQLITE_OK, let p else {
      throw SpeechError("无法读取本地历史")
    }
    for (i, s) in strings.enumerated() {
      sqlite3_bind_text(p, Int32(i + 1), s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    return p
  }
  private func execute(_ sql: String, _ strings: [String] = []) throws {
    let p = try statement(sql, strings)
    defer { sqlite3_finalize(p) }
    guard sqlite3_step(p) == SQLITE_DONE else { throw SpeechError("本地历史保存失败，请检查磁盘") }
  }
  func save(_ e: Entry) throws {
    let json = String(decoding: try JSONEncoder().encode(e), as: UTF8.self)
    try execute(
      "INSERT INTO entries VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET body=excluded.body",
      [e.id, e.created, json])
  }
  func history(limit: Int, offset: Int = 0) throws -> [Entry] {
    try read("SELECT body FROM entries ORDER BY created DESC,rowid DESC LIMIT ? OFFSET ?", [String(limit), String(offset)])
  }
  func entry(_ id: String) throws -> Entry? {
    try read("SELECT body FROM entries WHERE id=?", [id]).first
  }
  // Only IDs are retained across network waits, and completed rows need no JSON decoding.
  func pendingIDs(site: String) throws -> [String] {
    let sql = """
      SELECT id FROM (
        SELECT id,created,rowid AS seq FROM entries INDEXED BY entries_archive WHERE \(Self.ready) AND \(Self.archivedAt) < ?
        UNION ALL
        SELECT id,created,rowid AS seq FROM entries INDEXED BY entries_archive WHERE \(Self.ready) AND \(Self.archivedAt) > ?
      ) ORDER BY created,seq
      """
    let p = try statement(sql, [site, site])
    defer { sqlite3_finalize(p) }
    var ids = [String]()
    var step = sqlite3_step(p)
    while step == SQLITE_ROW {
      ids.append(String(cString: sqlite3_column_text(p, 0)))
      step = sqlite3_step(p)
    }
    guard step == SQLITE_DONE else { throw SpeechError("读取待同步记录失败") }
    return ids
  }
  private func read(_ sql: String, _ params: [String] = []) throws -> [Entry] {
    let p = try statement(sql, params)
    defer { sqlite3_finalize(p) }
    var entries = [Entry]()
    var step = sqlite3_step(p)
    while step == SQLITE_ROW {
      let json = String(cString: sqlite3_column_text(p, 0))
      entries.append(try JSONDecoder().decode(Entry.self, from: Data(json.utf8)))
      step = sqlite3_step(p)
    }
    guard step == SQLITE_DONE else { throw SpeechError("读取历史失败") }
    return entries
  }
  func discard(_ e: Entry) throws {
    if FileManager.default.fileExists(atPath: audio(e.id).path) {
      try FileManager.default.removeItem(at: audio(e.id))
    }
    try execute("DELETE FROM entries WHERE id=?", [e.id])
  }
}

enum Secrets {
  static func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "ai.yufan.speech",
      kSecAttrAccount as String: account,
    ]
  }
  static func read(_ account: String) -> String? {
    var q = query(account)
    q[kSecReturnData as String] = true
    var value: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &value) == errSecSuccess, let data = value as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
  static func save(_ value: String, _ account: String) throws {
    let q = query(account)
    let attributes = [kSecValueData as String: Data(value.utf8)]
    let status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw SpeechError("无法更新钥匙串") }
    var add = q.merging(attributes) { _, v in v }
    add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
      throw SpeechError("无法写入钥匙串")
    }
  }
}
