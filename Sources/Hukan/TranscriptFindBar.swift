import AppKit

/// The bar over the conversation: the term, where the find stands, and the way out. It holds no
/// matches of its own; what was found is `TranscriptFind`'s.
final class TranscriptFindBar: NSView, NSSearchFieldDelegate {
  /// The term changed under the reader's typing.
  var onSearch: ((String) -> Void)?
  /// Go on to the next match (1) or the one before (-1).
  var onStep: ((Int) -> Void)?
  var onDone: (() -> Void)?

  let field = NSSearchField()
  private let label = NSTextField(labelWithString: "")
  private let steps = NSSegmentedControl()

  var term: String {
    get { field.stringValue }
    set { field.stringValue = newValue }
  }

  /// What the bar says of the find, as it reads on screen.
  var status: String { label.stringValue }

  init() {
    super.init(frame: .zero)
    field.placeholderString = "Find in Conversation"
    field.controlSize = .small
    field.font = .systemFont(ofSize: 11)
    field.delegate = self
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
    label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    label.textColor = .secondaryLabelColor
    label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

    steps.segmentCount = 2
    steps.trackingMode = .momentary
    steps.controlSize = .small
    for (index, step) in [("chevron.left", "Find Previous"), ("chevron.right", "Find Next")]
      .enumerated()
    {
      steps.setImage(
        NSImage(systemSymbolName: step.0, accessibilityDescription: step.1), forSegment: index)
      steps.setToolTip(step.1, forSegment: index)
    }
    steps.target = self
    steps.action = #selector(stepped)
    let done = NSButton(title: "Done", target: self, action: #selector(finished))
    done.controlSize = .small
    done.bezelStyle = .rounded
    done.font = .systemFont(ofSize: 11)

    let row = NSStackView(views: [field, label, steps, done])
    row.spacing = 8
    row.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    row.pin(to: self)
    let hairline = NSBox()
    hairline.boxType = .separator
    hairline.translatesAutoresizingMaskIntoConstraints = false
    addSubview(hairline)
    NSLayoutConstraint.activate([
      hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
      hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
      hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    show(count: 0, index: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  func show(count: Int, index: Int?) {
    if term.isEmpty {
      label.stringValue = ""
    } else if count == 0 {
      label.stringValue = "not found"
    } else if let index {
      label.stringValue = "\(index + 1) of \(count)"
    } else {
      label.stringValue = "\(count) found"
    }
    steps.isEnabled = count > 0
  }

  @objc private func stepped() { onStep?(steps.selectedSegment == 0 ? -1 : 1) }
  @objc private func finished() { onDone?() }

  func controlTextDidChange(_ notification: Notification) { onSearch?(term) }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      onStep?(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1)
    case #selector(NSResponder.cancelOperation(_:)):
      onDone?()
    default:
      return false
    }
    return true
  }
}
