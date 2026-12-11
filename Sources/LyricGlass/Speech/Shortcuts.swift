import AppKit
import Carbon

enum SpeechAction: UInt32, CaseIterable {
  case input = 1
  case note, cancel
  var title: String {
    switch self {
    case .input: return "语音输入"
    case .note: return "随手记"
    case .cancel: return "取消录音"
    }
  }
  var defaultChord: KeyChord {
    switch self {
    case .input:
      return KeyChord(key: UInt32(kVK_DownArrow), modifiers: UInt32(cmdKey), name: "↓")
    case .note:
      return KeyChord(key: UInt32(kVK_ANSI_J), modifiers: UInt32(optionKey | shiftKey), name: "J")
    case .cancel:
      return KeyChord(key: UInt32(kVK_ANSI_X), modifiers: UInt32(optionKey | shiftKey), name: "X")
    }
  }
  var preferenceKey: String { "speech.shortcut." + String(rawValue) }
}

struct KeyChord: Codable {
  let key: UInt32, modifiers: UInt32, name: String
  static let navigationNames: [Int: String] = [
    kVK_PageDown: "Page Down", kVK_PageUp: "Page Up", kVK_Home: "Home", kVK_End: "End",
    kVK_ForwardDelete: "⌦", kVK_Help: "Help",
  ]
  var label: String {
    let parts = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
    return parts.filter { modifiers & UInt32($0.0) != 0 }.map { $0.1 }.joined()
      + (Self.navigationNames[Int(key)] ?? name)
  }
  func matches(_ other: Self) -> Bool { key == other.key && modifiers == other.modifiers }
  static func from(_ event: NSEvent) -> Self? {
    let flags = event.modifierFlags
    let parts: [(NSEvent.ModifierFlags, Int)] = [
      (.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey),
    ]
    let mask = parts.filter { flags.contains($0.0) }.reduce(UInt32(0)) { $0 | UInt32($1.1) }
    let functions = [
      kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11,
      kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]
    let code = Int(event.keyCode)
    if let index = functions.firstIndex(of: code) {
      return Self(key: UInt32(code), modifiers: mask, name: "F" + String(index + 1))
    }
    guard mask & UInt32(optionKey | cmdKey | controlKey) != 0 else { return nil }
    let special = [
      kVK_Space: "空格", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_LeftArrow: "←",
      kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
    ]
    guard
      let name = special[code] ?? navigationNames[code]
        ?? event.characters(byApplyingModifiers: [])?.uppercased(),
      !name.isEmpty
    else { return nil }
    return Self(key: UInt32(code), modifiers: mask, name: name)
  }
}

@MainActor final class Shortcuts: ObservableObject {
  @Published private(set) var chords = [SpeechAction: KeyChord]()
  @Published private(set) var editing: SpeechAction?
  @Published private(set) var issues = [SpeechAction: String]()
  var changed: () -> Void = {}
  private var handles = [SpeechAction: EventHotKeyRef]()
  private var monitor: Any?
  init() {
    for action in SpeechAction.allCases {
      let saved = UserDefaults.standard.data(forKey: action.preferenceKey).flatMap {
        try? JSONDecoder().decode(KeyChord.self, from: $0)
      }
      chords[action] = saved ?? action.defaultChord
    }
  }
  func label(_ action: SpeechAction) -> String { (chords[action] ?? action.defaultChord).label }
  private func register(_ chord: KeyChord, for action: SpeechAction) -> EventHotKeyRef? {
    var ref: EventHotKeyRef?
    let result = RegisterEventHotKey(
      chord.key, chord.modifiers, EventHotKeyID(signature: 0x5953_5048, id: action.rawValue),
      GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
    return result == noErr ? ref : nil
  }
  func activate() {
    for action in SpeechAction.allCases where handles[action] == nil {
      handles[action] = register(chords[action] ?? action.defaultChord, for: action)
      issues[action] = handles[action] == nil ? "快捷键被占用，请换一组" : nil
    }
    changed()
  }
  func begin(_ action: SpeechAction) {
    end()
    editing = action
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, self.editing != nil else { return event }
      if event.keyCode == kVK_Escape {
        self.end()
        return nil
      }
      if event.isARepeat { return nil }
      guard let chord = KeyChord.from(event) else {
        self.issues[action] = "请使用 ⌘、⌥ 或 ⌃ 搭配一个键，或单独使用 F1–F20"
        return nil
      }
      self.assign(chord, to: action)
      return nil
    }
  }
  // Existing registered shortcuts reach Carbon before an AppKit local key monitor.
  func consumeRegistered(_ action: SpeechAction, pressed: Bool) -> Bool {
    guard let editing else { return false }
    if pressed, let chord = chords[action] { assign(chord, to: editing) }
    return true
  }
  func assign(_ chord: KeyChord, to action: SpeechAction) {
    if chords.contains(where: { $0.key != action && $0.value.matches(chord) }) {
      issues[action] = "已用于另一个动作，请换一组"
      return
    }
    if chords[action]?.matches(chord) == true, handles[action] != nil {
      issues[action] = nil
      end()
      return
    }
    guard let newHandle = register(chord, for: action) else {
      issues[action] = "系统或其他 App 已占用这个快捷键，请换一组"
      return
    }
    if let old = handles[action] { UnregisterEventHotKey(old) }
    handles[action] = newHandle
    chords[action] = chord
    issues[action] = nil
    UserDefaults.standard.set(try? JSONEncoder().encode(chord), forKey: action.preferenceKey)
    end()
    changed()
  }
  func end() {
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
    if let editing, handles[editing] != nil { issues[editing] = nil }
    editing = nil
  }
}
