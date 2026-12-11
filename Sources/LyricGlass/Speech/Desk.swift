import AVFoundation
import ApplicationServices
import SwiftUI

extension Notification.Name {
  static let speechGestureDidChange = Notification.Name("ai.yufan.speech.recordingGestureChanged")
}

private final class DeskSelection: ObservableObject {
  @Published var tab: Int
  @Published var selected: String?
  init(_ tab: Int) { self.tab = tab }
}

private final class ReviewForm: ObservableObject {
  @Published var checked: String
  var player: AVAudioPlayer?
  init(_ checked: String) { self.checked = checked }
}
private final class CredentialsForm: ObservableObject {
  @Published var secret = ""
  @Published var openAISecret = ""
  @Published var doubaoSecret = ""
  @Published var inputs = [AVCaptureDevice]()
  @Published var code = ""
}

@MainActor struct SpeechDesk: View {
  @ObservedObject var session: Dictation
  @AppStorage(RecordingGesture.preference) var gesture = RecordingGesture.toggle
  @StateObject private var form: DeskSelection
  @ObservedObject var shortcuts: Shortcuts
  init(session: Dictation, shortcuts: Shortcuts) {
    self.shortcuts = shortcuts
    self.session = session
    _form = StateObject(
      wrappedValue: DeskSelection(
        !CommandLine.arguments.contains("--speech-settings")
          && session.hasKey(SpeechProvider.forModel(session.liveModel))
          && session.hasKey(SpeechProvider.forModel(session.draftModel)) ? 0 : 1))
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("", selection: $form.tab) {
        Text("口述历史").tag(0)
        Text("设置").tag(1)
      }.pickerStyle(.segmented).frame(width: 210)
      if form.tab == 1 {
        if let account = session.services.cloud { SpeechSettings(session: session, account: account, shortcuts: shortcuts) }
      } else if session.entries.isEmpty {
        VStack(alignment: .leading, spacing: 10) {
          Text("从第一句开始").font(.title2)
          Text(
            "语音输入 " + shortcuts.label(.input) + "，随手记 " + shortcuts.label(.note) + "。"
              + gesture.startHint + "，" + gesture.finishHint + "。")
          Spacer()
        }.padding(.top, 24)
      } else {
        HSplitView {
          VStack {
            List(session.entries, selection: $form.selected) { entry in
              VStack(alignment: .leading) {
                Text(entry.mode == .input ? "语音输入" : "随手记").font(.caption)
                Text(entry.draft.isEmpty ? (entry.raw.isEmpty ? "待核对录音" : entry.raw) : entry.draft)
                  .lineLimit(2)
                Text(entry.created).font(.caption2).foregroundStyle(.secondary)
              }.tag(entry.id)
            }
            if session.hasOlderEntries || session.historyPage > 0 {
              HStack {
                Button("上一页") { session.loadHistory(page: session.historyPage - 1) }.disabled(session.historyPage == 0)
                Text("第 \(session.historyPage + 1) 页")
                Button("下一页") { session.loadHistory(page: session.historyPage + 1) }.disabled(!session.hasOlderEntries)
              }
            }
          }.frame(minWidth: 175, idealWidth: 220)
          if let entry = session.entries.first(where: { $0.id == form.selected })
            ?? session.entries.first
          {
            EntryDetail(session: session, entry: entry).id(entry.id).frame(minWidth: 275)
          }
        }
      }
      if !session.message.isEmpty {
        Text(session.message).font(.callout).foregroundStyle(.secondary)
      }
    }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}

@MainActor private struct EntryDetail: View {
  @ObservedObject var session: Dictation
  let entry: Entry
  @StateObject private var form: ReviewForm
  init(session: Dictation, entry: Entry) {
    self.session = session
    self.entry = entry
    _form = StateObject(wrappedValue: ReviewForm(entry.raw + entry.interim))
  }
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if entry.state.ready {
          Text("成稿").font(.headline)
          Text(entry.draft).textSelection(.enabled)
          Button("复制成稿") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.draft, forType: .string)
            session.message = "已复制成稿"
          }
          if let ms = entry.draftStartMs { Text("结束录音至开始整理 " + String(ms) + " ms").font(.caption) }
          if let outcome = entry.earlyDraftOutcome { Text("提前整理 · " + outcome).font(.caption) }
          if let ms = entry.finalizeMs { Text("结束录音至确认全文 " + String(ms) + " ms").font(.caption) }
          if let ms = entry.draftMs { Text("结束录音至成稿 " + String(ms) + " ms").font(.caption) }
          if let ms = entry.deliveryMs { Text("结束录音至交付 " + String(ms) + " ms").font(.caption) }
          Divider()
        }
        if let ms = entry.micReadyMs { Text("开始至麦克风就绪 " + String(ms) + " ms").font(.caption) }
        Text("转写 · " + entry.liveModel + "    成稿 · " + entry.draftModel)
          .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        Text("转写原文").font(.headline)
        if !entry.raw.isEmpty { Text(entry.raw).textSelection(.enabled) }
        if !entry.interim.isEmpty { Text("未确认尾句 · " + entry.interim).foregroundStyle(.secondary) }
        if !entry.detail.isEmpty { Text(entry.detail).font(.callout) }
        if entry.hasAudio {
          Button("播放原音") {
            do {
              form.player = try AVAudioPlayer(contentsOf: session.library.audio(entry.id))
              form.player?.play()
            } catch { session.message = error.localizedDescription }
          }.disabled(session.busy)
        }
        if !entry.state.ready {
          if entry.hasAudio {
            Button("从原音重新转写") { Task { await session.retryAudio(entry) } }.disabled(session.busy)
          }
          Text("核对后的原文").font(.headline)
          TextEditor(text: $form.checked).frame(minHeight: 90)
          HStack {
            Button("使用原文") {
              Task { await session.recover(entry, text: form.checked, redraft: false) }
            }
            Button("重新整理") {
              Task { await session.recover(entry, text: form.checked, redraft: true) }
            }
          }.disabled(
            session.busy || form.checked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
    }.onReceive(NotificationCenter.default.publisher(for: .speechWillPausePlayback, object: session)) { _ in
      form.player?.pause()
    }.onChange(of: entry.raw) { _, raw in form.checked = raw + entry.interim }.onDisappear {
      form.player?.stop()
    }
  }
}

@MainActor private struct SpeechSettings: View {
  @ObservedObject var session: Dictation
  @ObservedObject var account: CloudAccount
  @StateObject private var form = CredentialsForm()
  @ObservedObject var shortcuts: Shortcuts
  @AppStorage("automaticTextInsertion") var autoInsert = false
  @AppStorage(RecordingGesture.preference) var gesture = RecordingGesture.toggle
  @AppStorage(Microphone.preference) var inputDevice = ""
  @AppStorage(SpeechCueLevel.preference) var cueLevel = SpeechCueLevel.soft
  @AppStorage(SpeechVocabulary.preference) var localVocabulary = ""
  @AppStorage("liveModel") var liveModel = SpeechModels.doubao
  @AppStorage("draftModel") var draftModel = "gemini-4-hydrogen"
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        Text("yufan.ai 账号").font(.headline)
        Text(account.status)
        if account.token == nil {
          Button("用 Google 登录") { account.begin() }.disabled(account.pairing)
        } else {
          Button("退出登录") { Task { await account.logout() } }.disabled(session.busy)
        }
        Divider()
        Text("快捷键").font(.headline)
        Picker("录音方式", selection: $gesture) {
          Text("按一下开始，再按结束").tag(RecordingGesture.toggle)
          Text("按住说话，松开结束").tag(RecordingGesture.hold)
        }.pickerStyle(.segmented).disabled(session.busy)
          .onChange(of: gesture) { _, _ in
            NotificationCenter.default.post(name: .speechGestureDidChange, object: nil)
          }

        ForEach(SpeechAction.allCases, id: \.rawValue) { action in
          LabeledContent(action.title) {
            Button(shortcuts.editing == action ? "按下新组合键 · Esc 取消" : shortcuts.label(action)) {
              shortcuts.begin(action)
            }.disabled(session.busy)
          }
          if let issue = shortcuts.issues[action] {
            Text(issue).font(.callout).foregroundStyle(.orange)
          }
        }
        Divider()
        Text("麦克风").font(.headline)
        Picker("输入设备", selection: $inputDevice) {
          Text("跟随系统 · " + (AVCaptureDevice.default(for: .audio)?.localizedName ?? "未找到输入")).tag("")
          ForEach(form.inputs, id: \.uniqueID) { device in
            Text(device.localizedName).tag(device.uniqueID)
          }
          if !inputDevice.isEmpty && !form.inputs.contains(where: { $0.uniqueID == inputDevice }) {
            Text("已断开的麦克风").tag(inputDevice)
          }
        }.disabled(session.busy)
        HStack {
          Picker(session.services.personalVoice ? "起始音 · 喂喂喂" : "就绪提示音", selection: $cueLevel) {
            Text(session.services.personalVoice ? "人声 · 标准" : "轻声").tag(SpeechCueLevel.soft)
            Text("更轻").tag(SpeechCueLevel.quiet)
            Text("关闭").tag(SpeechCueLevel.off)
          }.fixedSize()
          Button("试听提示音") {
            session.message = session.services.readyCue() ? "已向当前输出设备播放提示音" : "提示音播放失败，请检查声音输出"
          }.disabled(cueLevel == .off)
        }.disabled(session.busy)
        HStack {
          Button("检查麦克风 · 3 秒") { Task { await session.checkMicrophone() } }
          Button("用示例音频测试所选模型") { Task { await session.checkCaptions() } }.disabled(
            !session.hasKey(SpeechProvider.forModel(liveModel))
              || !session.hasKey(SpeechProvider.forModel(draftModel)))
        }.disabled(session.busy)
        Divider()
        Text("模型").font(.headline)
        modelPicker("语音转写", selection: $liveModel, choices: SpeechModels.recognition)
        Text("转写专有词").font(.headline)
        TextField("例如 OpenAI、Google AI Studio、Cloudflare", text: $localVocabulary)
        Text("用逗号或顿号分隔。下次录音时会把这些词提供给转写模型。").font(.caption).foregroundStyle(.secondary)
        modelPicker("理解成稿", selection: $draftModel, choices: SpeechModels.writing)
        Divider()
        Toggle("自动填入其他 App 的输入框", isOn: $autoInsert)
        if autoInsert {
          Text("自动填入需要 macOS 辅助功能权限，以确认光标位置。无法确认时会复制成稿。")
            .font(.callout).foregroundStyle(.secondary)
          Button("检查辅助功能授权") {
            let options =
              [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            session.message =
              AXIsProcessTrustedWithOptions(options) ? "辅助功能已授权" : "请在系统设置中允许 Yufan Speech，或关闭自动填入"
          }
        } else {
          Text("语音输入会复制成稿，按 ⌘V 粘贴。随手记只存入历史。").font(.callout).foregroundStyle(.secondary)
        }
        Divider()
        Text("口述历史保存在这台 Mac 上。").font(.callout)
      }.padding(.vertical, 8)
    }
    .onAppear { form.inputs = Microphone.inputs() }
    .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification))
    { _ in form.inputs = Microphone.inputs() }
    .onReceive(
      NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
    ) { _ in form.inputs = Microphone.inputs() }
    .onDisappear { shortcuts.end() }
  }
  private func modelPicker(_ title: String, selection: Binding<String>, choices: [(String, String)])
    -> some View
  {
    Picker(title, selection: selection) {
      ForEach(choices, id: \.0) { choice in Text(choice.1).tag(choice.0) }
      if !choices.contains(where: { $0.0 == selection.wrappedValue }) {
        Text("原有配置 · " + selection.wrappedValue).tag(selection.wrappedValue)
      }
    }.pickerStyle(.menu).disabled(session.busy)
  }
}
