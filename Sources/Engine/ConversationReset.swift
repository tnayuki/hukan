import Foundation

/// The engine replaced the conversation under a running process: `/clear` (and its `/reset` and
/// `/new` aliases), leaving plan mode with the clear-context option, a fresh session started to
/// carry out an approved plan, or onboarding re-run inside a session. The process stays up; the
/// conversation it holds from then on is a new one, with a transcript of its own, and the old
/// transcript stays on disk where it was.
///
/// The frame does not say what the new conversation is called. `new_conversation_id` is the key
/// the desktop app mounts a fresh transcript view under, and it is not the session id: measured
/// on 2.1.330, it names no file, while the `system/init` that follows the frame carries a session
/// id of its own — the name of the new `<id>.jsonl`, and what `--resume` takes. So a reset is
/// read in two steps (`AgentSession.apply`): this frame says one happened and why, and the first
/// event after it that carries another `session_id` says what the session is called now.
struct ConversationReset: Equatable {
  /// What discarded the conversation, as the engine spells it. The engine calls it informational:
  /// every reset is followed, whatever it says — this only words the note in the transcript.
  enum Trigger: String {
    case clear
    case planModeExit = "plan_mode_exit"
    case freshSession = "fresh_session"
    case onboarding
  }

  /// Nil when the frame carries none (an older engine) or one this build does not know.
  let trigger: Trigger?
  /// The conversation that was replaced: the frame's `session_id`, the old one.
  let previousID: UUID?
  /// When the reset happened, by the clock of the process that did it.
  let timestamp: Date?

  /// Read a `conversation_reset` frame. A frame without a `new_conversation_id` is dropped, as
  /// the engine's own adapter drops it: it is not one the engine stands behind.
  init?(_ event: ClaudeEvent) {
    guard event.type == "conversation_reset",
      let key = event.payload["new_conversation_id"] as? String, !key.isEmpty
    else { return nil }
    trigger = (event.payload["trigger"] as? String).flatMap(Trigger.init(rawValue:))
    previousID = (event.payload["session_id"] as? String).flatMap(UUID.init(uuidString:))
    timestamp = (event.payload["timestamp"] as? String).flatMap(Self.parse)
  }

  init(trigger: Trigger?, previousID: UUID? = nil, timestamp: Date? = nil) {
    self.trigger = trigger
    self.previousID = previousID
    self.timestamp = timestamp
  }

  private static func parse(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
  }
}

extension ClaudeSessionStore {
  /// What a transcript says it was started from, when that was a reset: the engine writes a
  /// `derived-from` record near the top of the new conversation's file, naming the old one and
  /// how it was left (`via`). Only the first few lines are read — the record is written when the
  /// file is — and only a reset's `via` counts; a fork names its source the same way and is not
  /// one.
  static func resetOrigin(inTranscript data: Data) -> (
    previousID: UUID, trigger: ConversationReset.Trigger
  )? {
    for line in data.split(separator: 0x0a, maxSplits: 8).prefix(8) {
      guard line.count < 4096,
        let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
        record["type"] as? String == "derived-from",
        let source = (record["sessions"] as? [[String: Any]])?.first,
        let trigger = (source["via"] as? String).flatMap(ConversationReset.Trigger.init),
        let id = (source["id"] as? String).flatMap(UUID.init(uuidString:))
      else { continue }
      return (id, trigger)
    }
    return nil
  }
}
