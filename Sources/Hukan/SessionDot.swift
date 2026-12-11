import AppKit

/// Why a session's engine is not up — fact (b) of the rail's dot (`SessionDot`). Each is set in
/// one place, for one cause; a teardown hukan makes only to start the engine again (a restart, an
/// effort respawn, the reconnect after `/login`) sets none. Cleared when an engine comes up.
enum DownReason: String {
  /// The person stopped it: Stop, Archive, a scripted stop, closing its repository with it up.
  /// Set when the stop is asked for (`AgentSession.stop`), not when the engine has gone.
  case stopped
  /// hukan took it down: it was up when the window last saved and the next launch read that,
  /// or its worktree left. Set on restoring (`AgentSession.restoreDown`) and by the stranding.
  case takenDown
  /// It exited with no stop asked for (`onExit`).
  case exited
  /// It never came up: the launch threw, or the engine answered its initialize signed out.
  case launchFailed
}

/// How the last turn ended — fact (c). Set where a turn's `result` arrives, and nowhere else.
enum TurnEnd: String {
  case done
  case failed
  /// The person cut it (Escape, the composer's stop).
  case cutByYou
}

/// The rail's dot for a session, drawn from four facts and nothing else: (a) whether an engine is
/// up, (b) if not why (`DownReason`), (c) how the last turn ended (`TurnEnd`), and (d) whether a
/// decision — a next-step box, or a card — waits on the person. The fill is (a). With an engine up
/// the shape is (d), then work under way — a turn, or a subagent it left — then (c); with none up the shape is (b), and a box
/// still standing turns it orange. A lock outranks everything: another process holds it.
struct SessionDot: Equatable {
  let symbol: String
  let tint: NSColor
  /// What the dot says, for VoiceOver and the scripting dictionary's `dot` — the tint is never
  /// the only carrier of it.
  let label: String
  let pulses: Bool

  static func make(
    live: Bool, held: Bool, waiting: Bool, working: Bool, turnEnd: TurnEnd?,
    down: DownReason?, signedOut: Bool
  ) -> SessionDot {
    if held {
      return SessionDot(
        symbol: "lock.circle", tint: .tertiaryLabelColor, label: "held by another process",
        pulses: false)
    }
    if live {
      let (symbol, tint, label): (String, NSColor, String) =
        if waiting {
          ("exclamationmark.circle.fill", .systemOrange, "needs you")
        } else if working {
          ("circle.fill", .systemBlue, "working")
        } else {
          switch turnEnd {
          case .done: ("checkmark.circle.fill", .systemGreen, "done")
          case .failed: ("xmark.circle.fill", .systemRed, "failed")
          case .cutByYou: ("stop.circle.fill", .secondaryLabelColor, "turn stopped by you")
          case nil: ("circle.fill", .secondaryLabelColor, "ready")
          }
        }
      return SessionDot(
        symbol: symbol, tint: tint, label: label + ", running",
        pulses: working && !waiting)
    }
    let (symbol, tint, label): (String, NSColor, String) =
      switch down {
      case .stopped: ("stop.circle", .secondaryLabelColor, "stopped by you")
      case .takenDown: ("pause.circle", .secondaryLabelColor, "not running: taken down by hukan")
      case .exited: ("xmark.circle", .systemRed, "not running: its engine exited")
      case .launchFailed:
        (
          "exclamationmark.triangle", .systemRed,
          signedOut ? "not running: signed out" : "not running: could not start"
        )
      case nil:
        waiting
          ? ("exclamationmark.circle", .systemOrange, "not running")
          : ("circle.dashed", .quaternaryLabelColor, "not running")
      }
    // A box still standing waits on the person whatever took the engine down.
    return SessionDot(
      symbol: symbol, tint: waiting ? .systemOrange : tint,
      label: waiting ? "needs you, " + label : label, pulses: false)
  }

  /// The dot a folded family's row takes for what is going on inside it.
  static func rollUp(_ state: RunState) -> SessionDot {
    state == .needsAttention
      ? SessionDot(
        symbol: "exclamationmark.circle.fill", tint: .systemOrange, label: "needs you inside",
        pulses: false)
      : SessionDot(
        symbol: "circle.fill", tint: .systemBlue, label: "working inside", pulses: true)
  }
}

/// What a window saves of a session's dot for a relaunch: (a), (b) and (c) of `SessionDot`.
struct DotFacts: Equatable {
  var up: Bool
  var down: DownReason?
  var turnEnd: TurnEnd?
}
