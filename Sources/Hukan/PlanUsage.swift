import AppKit

/// Leave room between the last percent sign and the next logo or CPU symbol.
private final class PlanUsageLabel: NSTextField {
  // AppKit aligns labels on their text, leaving two points of the view on
  // either side. End this hover target where the next label's view begins.
  override var alignmentRectInsets: NSEdgeInsets {
    var insets = super.alignmentRectInsets
    insets.right = -insets.left
    return insets
  }

  override var intrinsicContentSize: NSSize {
    let size = super.intrinsicContentSize
    return NSSize(width: size.width + 8, height: size.height)
  }
}

/// Keep the logo and the figures in a single native hover target per account.
final class PlanUsageItem: NSToolbarItem {
  private let field = PlanUsageLabel(labelWithString: "")

  override init(itemIdentifier: NSToolbarItem.Identifier) {
    super.init(itemIdentifier: itemIdentifier)
    field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    field.textColor = .secondaryLabelColor
    field.lineBreakMode = .byTruncatingTail
    view = field
    isHidden = true
  }

  func display(_ usage: PlanUsage) {
    let details = usage.tooltip
    field.attributedStringValue = usage.headline
    field.toolTip = details
    field.setAccessibilityLabel(details)
    toolTip = details
    isHidden = details == nil
  }
}

/// The unlabelled percentage beside each logo is the account's week. Shorter
/// windows carry their duration even when the account has no weekly limit.
struct PlanUsage {
  let headline = NSMutableAttributedString()
  private var details: [String] = []
  var tooltip: String? { details.isEmpty ? nil : details.joined(separator: "\n") }
  private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
  private static let weekMinutes = 7 * 24 * 60

  init(codex: CodexUsage) {
    guard let main = codex.pools["codex"] ?? codex.pools.values.min(by: { $0.id < $1.id })
    else { return }
    var values: [String] = []
    let extra = codex.pools.values.filter { $0.id != main.id }.sorted { $0.id < $1.id }
    for pool in [main] + extra {
      let name = pool.name ?? pool.id
      let source = name.lowercased() == "codex" ? "Codex" : "Codex · \(name)"
      var windows = [(pool.primary, "Primary"), (pool.secondary, "Secondary")]
      if pool.secondary?.minutes == Self.weekMinutes { windows.swapAt(0, 1) }
      for (window, fallback) in windows {
        guard let window else { continue }
        let label = Self.duration(window.minutes) ?? fallback
        if pool.id == main.id {
          let prefix = window.minutes == Self.weekMinutes ? "" : "\(label) "
          values.append("\(prefix)\(window.percent)%")
        }
        detail("\(source) · \(label)", percent: window.percent, reset: window.resetsAt)
      }
    }
    agent(.codex, values)
  }

  init(claude: ClaudeUsage.Snapshot) {
    var values: [String] = []
    if let week = claude.weekly.first(where: { $0.label == "all models" }) {
      values.append("\(week.percent)%")
      detail("Claude · Week (all models)", percent: week.percent, reset: week.resetsAt)
    } else if let bar = claude.weekly.first {
      // A scoped week must never look like the whole account's allowance.
      values.append("\(bar.label) \(bar.percent)%")
    }
    if let limit = claude.session {
      values.append("5h \(limit.percent)%")
      detail("Claude · 5h", percent: limit.percent, reset: limit.resetsAt)
    }
    for bar in claude.weekly where bar.label != "all models" {
      detail("Claude · Week (\(bar.label))", percent: bar.percent, reset: bar.resetsAt)
    }
    agent(.claude, values)
  }

  private func agent(_ engine: SessionEngine, _ values: [String]) {
    guard !values.isEmpty else { return }
    if let logo = NSImage(named: "rail-\(engine.rawValue)") {
      image(logo, size: 14)
    } else {
      append(engine.name)
    }
    append("  " + values.joined(separator: " · "))
  }

  private func image(_ image: NSImage, size: CGFloat) {
    let icon = NSTextAttachment()
    icon.image = image
    icon.bounds = CGRect(x: 0, y: (Self.font.capHeight - size) / 2, width: size, height: size)
    headline.append(NSAttributedString(attachment: icon))
  }

  private func append(_ text: String) {
    headline.append(
      NSAttributedString(
        string: text, attributes: [.font: Self.font, .foregroundColor: NSColor.secondaryLabelColor])
    )
  }

  private mutating func detail(_ name: String, percent: Int, reset: Date?) {
    var line = "\(name) · \(percent)% used · \(100 - percent)% left"
    if let reset {
      let formatter = DateFormatter()
      formatter.setLocalizedDateFormatFromTemplate("yMMMEdjm")
      line += " · resets \(formatter.string(from: reset))"
    }
    details.append(line)
  }

  /// The primary window can itself be a week.
  private static func duration(_ minutes: Int?) -> String? {
    guard let minutes else { return nil }
    if minutes == weekMinutes { return "Week" }
    if minutes.isMultiple(of: 1440) { return "\(minutes / 1440)d" }
    if minutes.isMultiple(of: 60) { return "\(minutes / 60)h" }
    return "\(minutes)m"
  }
}
