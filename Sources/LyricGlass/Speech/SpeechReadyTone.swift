import AVFoundation
import CoreAudio

enum SpeechCueLevel: String {
  case soft, quiet, off
  static let preference = "speechReadyCueLevel"
  var gain: Float {
    switch self {
    case .soft: return 1
    case .quiet: return 0.5
    case .off: return 0
    }
  }
}

@MainActor final class SpeechReadyTone: NSObject, AVAudioPlayerDelegate {
  private static let dictationSound = URL(fileURLWithPath:
    "/System/Library/PrivateFrameworks/AssistantServices.framework/Versions/A/Resources/dt-begin.caf")
  private let wave: Data
  private let bluetoothWave: Data?
  let hasPersonalVoice: Bool
  init(personalVoiceURL: URL? = nil, fallbackVoiceURL: URL? = nil) {
    for url in [personalVoiceURL, fallbackVoiceURL].compactMap({ $0 }) {
      guard let data = try? Data(contentsOf: url), let audio = try? AVAudioPlayer(data: data),
            (0.1...10).contains(audio.duration) else { continue }
      wave = Self.withOutputLead(url, seconds: 0.09) ?? data
      bluetoothWave = Self.withOutputLead(url, seconds: 0.65)
      hasPersonalVoice = true
      return
    }
    bluetoothWave = nil
    wave = Self.makeWave()
    hasPersonalVoice = false
  }
  private var player: AVAudioPlayer?

  private var completion: CheckedContinuation<Bool, Never>?
  private var timeout: Task<Void, Never>?

  // Feed actual silent frames through the same output stream as the cue. A delay
  // before opening the player would leave a sleeping headset in the same state.
  private static func withOutputLead(_ url: URL, seconds: Double) -> Data? {
    guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true),
      file.length > 0, file.length < 1_000_000,
      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
      (try? file.read(into: buffer)) != nil,
      let samples = buffer.audioBufferList.pointee.mBuffers.mData else { return nil }
    let rate = UInt32(file.processingFormat.sampleRate)
    let channels = UInt16(file.processingFormat.channelCount)
    let byteCount = Int(buffer.frameLength) * Int(channels) * 2
    let leadBytes = Int(Double(rate) * seconds) * Int(channels) * 2
    return PCMFile.header(UInt32(leadBytes + byteCount), sampleRate: rate, channels: channels)
      + Data(count: leadBytes) + Data(bytes: samples, count: byteCount)
  }

  private struct OutputRoute: Equatable {
    let device: AudioDeviceID
    let transport: UInt32
    let sampleRate: Float64
    var isBluetooth: Bool {
      transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
  }

  private static var outputRoute: OutputRoute {
    func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout T) {
      var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
      var size = UInt32(MemoryLayout<T>.size)
      withUnsafeMutableBytes(of: &value) { bytes in
        _ = AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
      }
    }
    var device: AudioDeviceID = 0, transport: UInt32 = 0, rate: Float64 = 0
    read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, into: &device)
    read(device, kAudioDevicePropertyTransportType, into: &transport)
    read(device, kAudioDevicePropertyNominalSampleRate, into: &rate)
    return OutputRoute(device: device, transport: transport, sampleRate: rate)
  }

  private static func dictationSamples() -> (samples: [Float], rate: UInt32)? {
    guard let file = try? AVAudioFile(forReading: dictationSound, commonFormat: .pcmFormatFloat32, interleaved: false),
          file.length > 0, file.length <= 192000,
          (16000...96000).contains(file.processingFormat.sampleRate),
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { return nil }
    do { try file.read(into: buffer) } catch { return nil }
    guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
    let count = Int(buffer.format.channelCount)
    var mono = [Float](repeating: 0, count: Int(buffer.frameLength))
    for c in 0..<count {
      for i in mono.indices { mono[i] += channels[c][i] / Float(count) }
    }
    guard mono.allSatisfy(\.isFinite), mono.contains(where: { abs($0) > 0.001 }) else { return nil }
    // A lower playback rate softens the on-device cue and preserves its natural decay.
    return (mono, UInt32(file.processingFormat.sampleRate * 0.8))
  }

  static func makeWave() -> Data {
    let (samples, rate) = dictationSamples() ?? fallback()
    let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
    let attack = max(1, Int(rate) * 18 / 1000)
    let release = max(1, Int(rate) * 22 / 1000)
    // Give a newly opened Bluetooth output time to wake before either channel becomes audible.
    let lead = Int(rate) * 90 / 1000
    var stereo = [Int16](repeating: 0, count: (lead + samples.count) * 2)
    for i in samples.indices {
      let fade = min(1, Float(i) / Float(attack), Float(samples.count - 1 - i) / Float(release))
      // Cap the source peak at -22 dBFS before the regular system output volume is applied.
      let value = Int16(2600 * samples[i] / peak * fade).littleEndian
      let left = (lead + i) * 2
      stereo[left] = value
      stereo[left + 1] = value
    }
    var data = PCMFile.header(UInt32(stereo.count * 2), sampleRate: rate, channels: 2)
    stereo.withUnsafeBytes { data.append(contentsOf: $0) }
    return data
  }

  private static func fallback() -> ([Float], UInt32) {
    let rate = 48000
    let samples = (0..<(rate / 4)).map { index -> Float in
      let time = Double(index) / Double(rate)
      return Float(sin(2 * .pi * 400 * time) * exp(-15 * time))
    }
    return (samples, UInt32(rate))
  }

  private var level: SpeechCueLevel {
    UserDefaults.standard.string(forKey: SpeechCueLevel.preference)
      .flatMap(SpeechCueLevel.init(rawValue:)) ?? .soft
  }

  private func resolve(_ finished: Bool) {
    timeout?.cancel()
    timeout = nil
    let waiting = completion
    completion = nil
    waiting?.resume(returning: finished)
  }

  func audioPlayerDidFinishPlaying(_ sender: AVAudioPlayer, successfully flag: Bool) {
    guard sender === player else { return }
    resolve(flag)
  }

  func audioPlayerDecodeErrorDidOccur(_ sender: AVAudioPlayer, error: Error?) {
    guard sender === player else { return }
    resolve(false)
  }

  func stop() {
    player?.delegate = nil
    player?.stop()
    player = nil
    resolve(false)
  }

  func playForRecording() async throws -> Bool {
    guard level != .off else { return true }
    stop()
    for _ in 0..<2 {
      try Task.checkCancellation()
      let route = Self.outputRoute
      let output = route.isBluetooth ? bluetoothWave ?? wave : wave
      let next = try AVAudioPlayer(data: output)
      player = next
      next.volume = level.gain
      next.delegate = self
      guard next.prepareToPlay() else { continue }
      let started = ProcessInfo.processInfo.systemUptime
      let finished = await withCheckedContinuation { continuation in
        completion = continuation
        guard next.play() else { resolve(false); return }
        // Missing completion or an interrupted output must never count as a full cue.
        timeout = Task { @MainActor in
          try? await Task.sleep(for: .seconds(next.duration + 2))
          guard !Task.isCancelled, self.player === next else { return }
          self.resolve(false)
        }
      }
      try Task.checkCancellation()
      guard player === next else { throw CancellationError() }
      if finished, route == Self.outputRoute, ProcessInfo.processInfo.systemUptime - started >= next.duration - 0.025 { return true }
      stop()
    }
    return false
  }

  func play() -> Bool {
    guard level != .off else { return true }
    guard completion == nil else { return false }
    do {
      stop()
      let next = try AVAudioPlayer(data: Self.outputRoute.isBluetooth ? bluetoothWave ?? wave : wave)
      player = next
      next.volume = level.gain
      next.pan = 0
      return next.prepareToPlay() && next.play()
    } catch { return false }
  }
}
