import AppKit
import XCTest

@testable import Hukan

/// The queue's keyboard half: a line typed mid-turn queues on Return, and a second Return —
/// the field now empty — sends that line now rather than waiting for the turn. The row's own
/// send-now button without the trip to it.
final class TypeAheadTests: XCTestCase {
  /// Return on an empty field is reported as such, and Return on text is a send as before.
  @MainActor
  func testReturnOnTheEmptyFieldIsItsOwnSignal() throws {
    let input = ComposerInput()
    var sent: [String] = []
    var empties = 0
    input.onSend = { text, _ in sent.append(text) }
    input.onSendEmpty = { empties += 1 }
    let textView = try XCTUnwrap(composerTextView(in: input))

    textView.insertNewline(nil)
    XCTAssertEqual(empties, 1)
    XCTAssertEqual(sent, [])

    input.stringValue = "queue this"
    textView.insertNewline(nil)
    XCTAssertEqual(sent, ["queue this"])
    XCTAssertEqual(empties, 1, "a send is not an empty Return")
    XCTAssertEqual(input.stringValue, "", "the send clears the field, ready for the second Return")

    textView.insertNewline(nil)
    XCTAssertEqual(empties, 2)
  }

  /// A restored queue sits on a stopped session. Sending a line now brings the engine up first,
  /// and a line that has no engine to go to stays where it is: it used to be drawn into the
  /// transcript and handed to no one. With nothing queued the press does nothing at all.
  func testSendNowOnAStoppedSessionStartsItAndKeepsTheLine() {
    let session = AgentSession(worktreeID: UUID())
    var starts = 0
    session.onNeedsStart = { starts += 1 }
    session.restoreQueue(["first, typed ahead on purpose", "second, meant now"])

    session.sendLastQueuedNow()
    XCTAssertEqual(starts, 1)
    XCTAssertEqual(
      session.queuedMessages.map(\.text), ["first, typed ahead on purpose", "second, meant now"])
    XCTAssertFalse(session.transcript.string.contains("second, meant now"))

    let empty = AgentSession(worktreeID: UUID())
    empty.onNeedsStart = { starts += 1 }
    empty.sendLastQueuedNow()
    XCTAssertEqual(starts, 1, "nothing queued, nothing to send")
  }

  /// What was typed ahead of a turn that a relaunch cut comes back held, on either agent: the
  /// next turn's end must not send it on its own.
  func testRestoredLinesAreHeldOnEitherAgent() {
    for engine in [SessionEngine.claude, .codex] {
      let session = AgentSession(worktreeID: UUID(), engine: engine)
      session.restoreQueue(["typed ahead", "and another"])
      XCTAssertEqual(session.queuedMessages.map(\.requiresExplicitSend), [true, true])
    }
  }

  /// While a card waits, Send now on a queued line does what a line typed into the composer then
  /// does: the decision is dropped, the turn is cut, and the line opens the next turn.
  func testSendNowWhileACardWaitsAnswersItWithTheLine() {
    let session = AgentSession(worktreeID: UUID())
    session.apply(
      ClaudeEvent(
        type: "control_request", subtype: nil,
        payload: [
          "request_id": "r1",
          "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "ls"]],
        ]))
    XCTAssertNotNil(session.pendingApproval)
    session.queueTypeAhead("wait for me")
    session.queueTypeAhead("do this instead")

    session.sendQueuedNow(at: 1)
    XCTAssertNil(session.pendingApproval)
    XCTAssertTrue(session.transcript.string.contains("→ denied Bash"))
    XCTAssertEqual(session.queuedMessages.map(\.text), ["do this instead", "wait for me"])

    session.apply(ClaudeEvent(type: "result", subtype: "error_during_execution", payload: [:]))
    XCTAssertTrue(session.transcript.string.contains("do this instead"))
    XCTAssertEqual(session.queuedMessages.map(\.text), ["wait for me"])
  }

  /// A held line waits for your send without holding back type-ahead queued after it, and the
  /// turn a queued line opens is whoever's line it was — set when it opens, not when it queued.
  func testHeldLinesDoNotBlockTypeAheadAndALineOpensItsOwnersTurn() {
    let session = AgentSession(worktreeID: UUID())
    session.restoreQueue(["held from before the relaunch"])
    session.queueTypeAhead("another session's line", from: .peer)
    XCTAssertEqual(session.turnInput, .person, "queuing does not change whose turn is running")

    session.apply(ClaudeEvent(type: "result", subtype: "success", payload: [:]))
    XCTAssertTrue(session.transcript.string.contains("another session's line"))
    XCTAssertFalse(session.transcript.string.contains("held from before the relaunch"))
    XCTAssertEqual(session.queuedMessages.map(\.text), ["held from before the relaunch"])
    XCTAssertEqual(session.turnInput, .peer)
  }

  /// The stop button keeps what was typed ahead — it is text you typed, and nothing else would
  /// hand it back — but stopping is the whole of what it does: the cut turn's result leaves the
  /// queue where it stands rather than opening the next turn with it.
  func testStoppingATurnHoldsTypeAheadRatherThanDroppingOrSendingIt() {
    let session = AgentSession(worktreeID: UUID())
    session.queueTypeAhead("the line typed while it was working")

    session.interrupt()
    XCTAssertEqual(session.queuedMessages.count, 1, "the stop button is not a delete")

    session.apply(ClaudeEvent(type: "result", subtype: "error_during_execution", payload: [:]))
    XCTAssertEqual(session.queuedMessages.count, 1, "held, not flushed into the stopped turn")
    XCTAssertFalse(
      session.transcript.string.contains("the line typed while it was working"),
      "nothing was sent on the stop button's behalf")

    // One turn's hold only: the next turn to end flushes the queue as it always did.
    session.apply(ClaudeEvent(type: "result", subtype: "success", payload: [:]))
    XCTAssertEqual(session.queuedMessages.count, 0)
    XCTAssertTrue(session.transcript.string.contains("the line typed while it was working"))
  }

  /// The redirecting send is the other caller, and there the queued line *is* the redirect, so
  /// it opens the next turn the moment the cut turn's result lands.
  func testARedirectSendsItsQueuedLineWhenTheCutTurnEnds() {
    let session = AgentSession(worktreeID: UUID())
    session.queueTypeAhead("do this instead")

    session.interrupt(resending: true)
    session.apply(ClaudeEvent(type: "result", subtype: "error_during_execution", payload: [:]))
    XCTAssertEqual(session.queuedMessages.count, 0)
    XCTAssertTrue(session.transcript.string.contains("do this instead"))
  }

  private func composerTextView(in view: NSView) -> ComposerTextView? {
    if let textView = view as? ComposerTextView { return textView }
    for subview in view.subviews {
      if let found = composerTextView(in: subview) { return found }
    }
    return nil
  }
}
