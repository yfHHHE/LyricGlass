import AVFoundation
import Foundation

enum PCMFile {
  static func header(_ count: UInt32, sampleRate: UInt32 = 16000, channels: UInt16 = 1) -> Data {
    var d = Data("RIFF".utf8)
    func n<T: FixedWidthInteger>(_ v: T) {
      var x = v.littleEndian
      withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }
    n(count + 36)
    d.append(contentsOf: "WAVEfmt ".utf8)
    n(UInt32(16))
    n(UInt16(1))
    n(channels)
    n(sampleRate)
    n(sampleRate * UInt32(channels) * 2)
    n(channels * 2)
    n(UInt16(16))
    d.append(contentsOf: "data".utf8)
    n(count)
    return d
  }
  static func repair(_ url: URL) throws -> Bool {
    let f = try FileHandle(forUpdating: url)
    defer { try? f.close() }
    let size = try f.seekToEnd()
    guard size > 44, size < UInt32.max else { return false }
    try f.seek(toOffset: 0)
    try f.write(contentsOf: header(UInt32(size - 44)))
    return true
  }
}

// A single writer owns conversion and the file. The socket reads committed PCM by offset,
// so opening a connection or waiting for the network never stalls the microphone.
protocol Recording: AnyObject {
  func start(url: URL) throws
  func stop()
  func suppressCueAudio(_ suppress: Bool)
  var hasInputSamples: Bool { get }
  func snapshot() throws -> (UInt64, Float)
  @MainActor func finishCapture(_ completed: @escaping @MainActor () -> Void)
}
extension Recording {
  @MainActor func finishCapture(_ completed: @escaping @MainActor () -> Void) {
    stop()
    completed()
  }
}

// AVCaptureSession follows the selected input across Bluetooth profile changes and converts
// device-native frames to the exact PCM format consumed by Gemini and the WAV archive.
final class Microphone: NSObject, Recording, AVCaptureAudioDataOutputSampleBufferDelegate,
  @unchecked Sendable
{
  static let preference = "speechInputDevice"
  static func inputs() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(
      deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
    ).devices
  }
  private let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "ai.yufan.speech.samples")
  private let output = AVCaptureAudioDataOutput()
  private var file: FileHandle?
  var hasInputSamples: Bool { queue.sync { lastSample > 0 } }
  private var suppressCue = false
  func suppressCueAudio(_ suppress: Bool) { queue.sync { suppressCue = suppress } }
  private var bytes: UInt64 = 0
  private var level: Float = 0
  private var failure: Error?
  private var started: TimeInterval = 0
  private var lastSample: TimeInterval = 0
  private(set) var deviceName = "麦克风"

  // Capture lifecycle calls are serialized, while sample writes, reads and file closure use queue.
  func start(url: URL) throws { try shutdown.sync { try openCapture(url: url) } }
  private func openCapture(url: URL) throws {
    let choice = UserDefaults.standard.string(forKey: Self.preference) ?? ""
    let device =
      choice.isEmpty
      ? AVCaptureDevice.default(for: .audio) : Self.inputs().first { $0.uniqueID == choice }
    guard let device else { throw SpeechError("找不到所选麦克风，请在 Speech 设置中重新选择") }
    deviceName = device.localizedName
    let input = try AVCaptureDeviceInput(device: device)
    session.beginConfiguration()
    guard session.canAddInput(input) else {
      session.commitConfiguration()
      throw SpeechError("无法打开 " + deviceName)
    }
    session.addInput(input)
    output.audioSettings = [
      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false,
    ]
    guard session.canAddOutput(output) else {
      session.commitConfiguration()
      throw SpeechError("麦克风音频输出不可用")
    }
    session.addOutput(output)
    output.setSampleBufferDelegate(self, queue: queue)
    session.commitConfiguration()
    try PCMFile.header(0).write(to: url)
    file = try FileHandle(forWritingTo: url)
    try file?.seekToEnd()
    // The WAV is already readable. Start the device on the lifecycle queue so the
    // island can draw and the transcriber can connect during Bluetooth route setup.
    queue.sync { started = ProcessInfo.processInfo.systemUptime }
    shutdown.async {
      self.session.startRunning()
      if !self.session.isRunning {
        self.queue.sync { self.failure = SpeechError(self.deviceName + " 未进入录音状态") }
      }
    }
  }
  func captureOutput(
    _ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let file, failure == nil, CMSampleBufferDataIsReady(sample),
      CMSampleBufferGetNumSamples(sample) > 0
    else { return }
    guard let format = CMSampleBufferGetFormatDescription(sample),
      let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
      description.mFormatID == kAudioFormatLinearPCM, description.mSampleRate == 16000,
      description.mChannelsPerFrame == 1, description.mBitsPerChannel == 16,
      let block = CMSampleBufferGetDataBuffer(sample)
    else {
      failure = SpeechError("麦克风未返回 16 kHz PCM 音频")
      return
    }
    let length = CMBlockBufferGetDataLength(block)
    guard length > 0 else { return }
    if suppressCue {
      lastSample = ProcessInfo.processInfo.systemUptime
      level = 0
      return
    }
    var pcm = Data(count: length)
    let status = pcm.withUnsafeMutableBytes { buffer in
      CMBlockBufferCopyDataBytes(
        block, atOffset: 0, dataLength: length, destination: buffer.baseAddress!)
    }
    guard status == noErr else {
      failure = SpeechError("读取麦克风采样失败")
      return
    }
    do {
      guard bytes + UInt64(length) <= UInt64(UInt32.max) - 36 else {
        throw SpeechError("录音文件已达长度上限")
      }
      try file.write(contentsOf: pcm)
      bytes += UInt64(length)
      lastSample = ProcessInfo.processInfo.systemUptime
      level = pcm.withUnsafeBytes { buffer in
        let samples = buffer.bindMemory(to: Int16.self)
        return Float(
          stride(from: 0, to: samples.count, by: 8).reduce(0) { max($0, abs(Int(samples[$1]))) })
          / 32768
      }
    } catch { failure = error }
  }
  func snapshot() throws -> (UInt64, Float) {
    try queue.sync {
      if let failure { throw failure }
      if file != nil, started > 0,
        ProcessInfo.processInfo.systemUptime - max(started, lastSample) > 6
      {
        throw SpeechError(deviceName + " 没有返回音频，请在设置中切换麦克风")
      }
      return (bytes, level)
    }
  }
  private let shutdown = DispatchQueue(label: "ai.yufan.speech.stop")
  @MainActor func finishCapture(_ completed: @escaping @MainActor () -> Void) {
    shutdown.async {
      self.closeCapture()
      Task { @MainActor in completed() }
    }
  }
  func stop() { shutdown.sync { closeCapture() } }
  private func closeCapture() {
    if session.isRunning { session.stopRunning() }
    queue.sync {
      guard let file else { return }
      do {
        try file.seek(toOffset: 0)
        try file.write(contentsOf: PCMFile.header(UInt32(bytes)))
        try file.close()
      } catch { failure = error }
      self.file = nil
    }
  }
}
