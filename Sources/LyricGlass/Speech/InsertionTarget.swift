import AppKit
import ApplicationServices
import Carbon

private func attribute(_ el: AXUIElement, _ key: CFString) -> CFTypeRef? {
  var result: CFTypeRef?
  return AXUIElementCopyAttributeValue(el, key, &result) == .success ? result : nil
}
private func child(_ el: AXUIElement, _ key: CFString) -> AXUIElement? {
  guard let value = attribute(el, key), CFGetTypeID(value) == AXUIElementGetTypeID() else {
    return nil
  }
  return (value as! AXUIElement)
}

struct InsertionTarget {
  let app: NSRunningApplication, window: AXUIElement, field: AXUIElement
  let title: String, selection: CFTypeRef
  static func capture() -> Self? {
    guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
      let app = NSWorkspace.shared.frontmostApplication,
      app.processIdentifier != ProcessInfo.processInfo.processIdentifier
    else { return nil }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    guard let win = child(ax, kAXFocusedWindowAttribute as CFString),
      let field = child(ax, kAXFocusedUIElementAttribute as CFString),
      attribute(field, kAXSubroleAttribute as CFString) as? String != "AXSecureTextField",
      let selection = attribute(field, kAXSelectedTextRangeAttribute as CFString)
    else { return nil }
    return Self(
      app: app, window: win, field: field,
      title: attribute(win, kAXTitleAttribute as CFString) as? String ?? "", selection: selection)
  }
  func deliver(_ text: String) -> Bool {
    guard let now = Self.capture(), now.app.processIdentifier == app.processIdentifier,
      CFEqual(now.window, window), CFEqual(now.field, field), now.title == title,
      CFEqual(now.selection, selection)
    else { return false }
    var writable = DarwinBoolean(false)
    if AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable)
      == .success, writable.boolValue
    {
      return AXUIElementSetAttributeValue(
        field, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }
    // Targeted paste fallback for rich editors. The clipboard remains available for recovery.
    guard
      let down = CGEvent(
        keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
      let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
    else { return false }
    NSPasteboard.general.clearContents()
    guard NSPasteboard.general.setString(text, forType: .string) else { return false }
    for event in [down, up] {
      event.flags = .maskCommand
      event.postToPid(app.processIdentifier)
    }
    return true
  }
}
