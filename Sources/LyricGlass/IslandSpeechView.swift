import AppKit

/// This page lives in the same nonactivating panel as the lyrics page.
final class IslandSpeechView: NSView {
    private let status = NSTextField(labelWithString: "")
    private let caption = NSTextField(wrappingLabelWithString: "")
    private let meter = NSLevelIndicator()
    private let finish = NSButton(title: "结束", target: nil, action: nil)
    private let cancel = NSButton(title: "取消", target: nil, action: nil)
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    var topInset: CGFloat = 8 { didSet { needsLayout = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.025, alpha: 1).cgColor
        layer?.cornerRadius = 16
        appearance = NSAppearance(named: .darkAqua)
        status.font = .systemFont(ofSize: 14, weight: .semibold)
        status.textColor = .white
        caption.font = .systemFont(ofSize: 16)
        caption.textColor = .white
        caption.maximumNumberOfLines = 3
        caption.lineBreakMode = .byWordWrapping
        meter.levelIndicatorStyle = .continuousCapacity
        meter.minValue = 0; meter.maxValue = 1
        meter.setAccessibilityLabel("麦克风音量")
        for (button, action) in [(finish, #selector(stopRecording)), (cancel, #selector(cancelRecording))] {
            button.target = self; button.action = action; button.bezelStyle = .rounded
        }
        for view in [status, caption, meter, finish, cancel] { addSubview(view) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func present(_ state: String, caption text: String, level: Float, canFinish: Bool, canCancel: Bool) {
        if status.stringValue != state { status.stringValue = state }
        let tail = String(text.suffix(max(32, Int(bounds.width / 17) * 2)))
        if caption.stringValue != tail { caption.stringValue = tail }
        meter.doubleValue = Double(level)
        meter.isHidden = !canFinish
        finish.isHidden = !canFinish
        cancel.isHidden = !canCancel
    }
    @objc private func stopRecording() { onFinish?() }
    @objc private func cancelRecording() { onCancel?() }
    override func layout() {
        super.layout()
        let top = bounds.height - topInset
        status.frame = NSRect(x: 20, y: top - 25, width: max(1, bounds.width - 160), height: 22)
        meter.frame = NSRect(x: bounds.width - 99, y: top - 20, width: 76, height: 10)
        caption.frame = NSRect(x: 20, y: 43, width: max(1, bounds.width - 40), height: max(25, top - 75))
        finish.frame = NSRect(x: bounds.width - 83, y: 8, width: 65, height: 27)
        cancel.frame = NSRect(x: bounds.width - 153, y: 8, width: 65, height: 27)
    }
}
