import AppKit
import Carbon
import AVFoundation
import SwiftUI

@MainActor final class WorkbenchSpeech {
  let shortcuts = Shortcuts()
  let session: Dictation
  private var localEvents: Any?
  private var localPressed: (code: UInt16, action: SpeechAction)?
  private var timer: Timer?
  init(pauseMedia: @escaping @MainActor () async throws -> Void, resumeMedia: @escaping @MainActor () -> Void, show: @escaping (String, String, Float, Bool) -> Void) throws {
    let support = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    var services = SpeechServices()
    let cloud = CloudAccount()
    services.cloud = cloud
    services.readSecret = { _ in nil }
    services.recognize = { token, model, terms in
      if SpeechModels.isFile(model) { return CloudFile(cloud, token, model, terms) }
      if model == SpeechModels.doubao {
        let live = DoubaoLive(key: token, terms: terms)
        live.cloud = true
        return live
      }
      let live = GeminiLive(key: token, model: model, terms: terms)
      live.cloud = true
      return live
    }
    services.draft = { CloudDraft(account: cloud, token: $0, model: $1) }
    services.pauseMedia = pauseMedia
    services.show = show
    services.resumeMedia = resumeMedia
    let speechFolder = support.appendingPathComponent("ai.yufan.speech")
    let cue = SpeechReadyTone(personalVoiceURL: speechFolder.appendingPathComponent("ready-voice.wav"),
                              fallbackVoiceURL: Bundle.main.url(forResource: "ready-voice", withExtension: "wav"))
    if let url = Bundle.main.url(forResource: "bye-voice", withExtension: "mp3") {
      let goodbye = SpeechReadyTone(personalVoiceURL: url)
      if goodbye.hasPersonalVoice {
        services.completionCue = { (try? await goodbye.playForRecording()) == true }
      }
    }
    services.personalVoice = cue.hasPersonalVoice
    services.recordingCue = { try await cue.playForRecording() }
    services.stopCue = { cue.stop() }
    services.readyCue = { cue.play() }
    session = Dictation(
      try Library(folder: speechFolder), services: services)
  }
  func start() {
    var events = [
      EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
      EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
    ]
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var id = EventHotKeyID()
        GetEventParameter(
          event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
          MemoryLayout<EventHotKeyID>.size, nil, &id)
        let app = Unmanaged<WorkbenchSpeech>.fromOpaque(context).takeUnretainedValue()
        guard id.signature == 0x5953_5048 else { return OSStatus(eventNotHandledErr) }
        app.key(id.id, pressed: GetEventKind(event) == UInt32(kEventHotKeyPressed))
        return noErr
      }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), nil)
    shortcuts.activate()
    // App-directed events can reach the key window without going through the global Carbon handler.
    localEvents = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) {
      [weak self] event in
      guard let self, self.shortcuts.editing == nil else { return event }
      if event.type == .keyUp {
        guard let held = self.localPressed, held.code == event.keyCode else { return event }
        self.localPressed = nil
        self.key(held.action.rawValue, pressed: false)
        return nil
      }
      guard let chord = KeyChord.from(event),
        let action = SpeechAction.allCases.first(where: {
          self.shortcuts.chords[$0]?.matches(chord) == true && self.shortcuts.issues[$0] == nil
        })
      else { return event }
      if !event.isARepeat, self.localPressed == nil {
        self.localPressed = (event.keyCode, action)
        self.key(action.rawValue, pressed: true)
      }
      return nil
    }
    timer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        if !self.shortcuts.issues.isEmpty && self.shortcuts.editing == nil { self.shortcuts.activate() }
        await self.session.services.cloud?.check()
      }
    }
    Task { await session.services.cloud?.check() }
  }
  func resignActive() {
    shortcuts.end()
    if let held = localPressed {
      localPressed = nil
      key(held.action.rawValue, pressed: false)
    }
  }
  func key(_ id: UInt32, pressed: Bool) {
    guard let action = SpeechAction(rawValue: id),
      !shortcuts.consumeRegistered(action, pressed: pressed)
    else { return }
    if action == .cancel {
      if pressed { session.cancel() }
    } else {
      session.shortcut(action == .input ? .input : .note, pressed: pressed)
    }
  }
  func makeDesk() -> NSView {
    NSHostingView(rootView: SpeechDesk(session: session, shortcuts: shortcuts))
  }
}
