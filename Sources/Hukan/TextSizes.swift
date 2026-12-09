import AppKit

/// The point size of the two monospace surfaces a person reads for long stretches — the source
/// pane and the terminal — which the zoom keys change when one of them is the tab on the desk.
///
/// One size per kind, not per tab: a tab is a file or a shell, and the size is how far away the
/// reader is sitting, which does not change between two files. That is VS Code's split too —
/// `editor.fontSize` and `terminal.integrated.fontSize`, each one value for every tab of its kind
/// — and the two stay apart because the reason to enlarge one (a log scrolling past, a file read
/// across the room) is seldom the reason to enlarge the other. Kept across a relaunch, unlike a
/// web tab's zoom: that one is what a page needed, this is what the reader needs.
final class TextSizes {
  enum Kind: String, CaseIterable {
    case editor
    case terminal

    /// The size each kind was drawn at before it could be changed, so ⌘0 lands where the app has
    /// always been: the editor's 12 (`monospace`), and the terminal's 13 — SwiftTerm's own
    /// default, the system font size.
    var standard: CGFloat {
      switch self {
      case .editor: return 12
      case .terminal: return NSFont.systemFontSize
      }
    }
  }

  /// Posted when a size changes, the kind's raw value as the object.
  static let didChange = Notification.Name("HukanTextSizeDidChange")

  /// A ladder rather than a point per press: a second press should land somewhere meant, and both
  /// standards sit on it, so walking back with ⌘− reaches exactly where ⌘0 puts you.
  static let ladder: [CGFloat] = [9, 10, 11, 12, 13, 14, 16, 18, 20, 24, 28, 32, 36]

  /// Under XCTest the store is memory only, so a test that zooms neither reads nor writes the
  /// sizes the person set in the app.
  static let shared = TextSizes(
    defaults: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
      ? .standard : nil)

  private let defaults: UserDefaults?
  private var memory: [Kind: CGFloat] = [:]

  init(defaults: UserDefaults?) { self.defaults = defaults }

  private static func key(_ kind: Kind) -> String { "textSize.\(kind.rawValue)" }

  func size(_ kind: Kind) -> CGFloat {
    let stored =
      defaults.map { CGFloat($0.double(forKey: Self.key(kind))) } ?? memory[kind] ?? 0
    return stored > 0 ? stored : kind.standard
  }

  private func set(_ size: CGFloat, for kind: Kind) {
    guard size != self.size(kind) else { return }
    if let defaults {
      // The standard is not written down, so the default can move with the app.
      if size == kind.standard {
        defaults.removeObject(forKey: Self.key(kind))
      } else {
        defaults.set(Double(size), forKey: Self.key(kind))
      }
    } else {
      memory[kind] = size
    }
    NotificationCenter.default.post(name: Self.didChange, object: kind.rawValue)
  }

  /// One rung along the ladder from whichever is nearest; the ends hold rather than wrap.
  func step(_ kind: Kind, by delta: Int) {
    let ladder = Self.ladder
    let current = size(kind)
    let nearest =
      ladder.indices.min { abs(ladder[$0] - current) < abs(ladder[$1] - current) } ?? 0
    set(ladder[min(max(nearest + delta, 0), ladder.count - 1)], for: kind)
  }

  /// ⌘0: the standard itself, not a walk back toward it.
  func reset(_ kind: Kind) { set(kind.standard, for: kind) }

  func font(_ kind: Kind) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size(kind), weight: .regular)
  }
}
