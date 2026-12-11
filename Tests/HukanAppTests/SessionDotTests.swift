import XCTest

@testable import Hukan

/// The rail's dot (`SessionDot`), drawn from four facts: (a) whether an engine is up, (b) why not,
/// (c) how the last turn ended, (d) whether a decision waits on the person — each set in one
/// place, and (a)–(c) kept across a relaunch.
final class SessionDotTests: XCTestCase {
  private func dot(
    live: Bool = false, held: Bool = false, waiting: Bool = false, working: Bool = false,
    turnEnd: TurnEnd? = nil, down: DownReason? = nil,
    signedOut: Bool = false
  ) -> SessionDot {
    SessionDot.make(
      live: live, held: held, waiting: waiting, working: working,
      turnEnd: turnEnd, down: down, signedOut: signedOut)
  }

  /// With an engine up the dot is filled, and its shape is what waits on the person, then the turn
  /// under way, then how the last one ended.
  func testALiveDotIsFilledAndShapedByTheTurn() {
    XCTAssertEqual(
      dot(live: true, waiting: true, working: true).symbol, "exclamationmark.circle.fill")
    let working = dot(live: true, working: true, turnEnd: .done)
    XCTAssertEqual(working.symbol, "circle.fill")
    XCTAssertEqual(working.tint, .systemBlue)
    XCTAssertTrue(working.pulses)
    XCTAssertEqual(dot(live: true, turnEnd: .done).symbol, "checkmark.circle.fill")
    XCTAssertEqual(dot(live: true, turnEnd: .failed).symbol, "xmark.circle.fill")
    XCTAssertEqual(dot(live: true, turnEnd: .cutByYou).symbol, "stop.circle.fill")
    XCTAssertEqual(dot(live: true).symbol, "circle.fill")
    XCTAssertEqual(dot(live: true, turnEnd: .done).label, "done, running")
  }

  /// An engine brought up with nothing to say — Restart Session, the reconnect after `/login` —
  /// is up and idle: the dot is the last turn's end, not working, until a turn is really under way.
  func testAnEngineRestartedWithNoPromptIsNotWorking() {
    let restarted = dot(live: true, working: false, turnEnd: .done)
    XCTAssertEqual(restarted.symbol, "checkmark.circle.fill")
    XCTAssertEqual(restarted.label, "done, running")
    XCTAssertFalse(restarted.pulses)
    XCTAssertEqual(dot(live: true).label, "ready, running")
  }

  /// An interrupt the engine died before answering dies with it: the next engine's turn ends as
  /// itself, not as the one that was cut.
  func testAnInterruptDoesNotOutliveItsEngine() {
    let session = AgentSession(worktreeID: UUID(), isDetached: true)
    session.interrupt()
    session.engineExited(status: 137)
    session.apply(ClaudeEvent(type: "result", subtype: "success", payload: [:]))
    XCTAssertEqual(session.lastTurnEnd, .done)
  }

  /// With none up the dot is outlined, and its shape is why — every cause its own — whatever the
  /// last turn was. A box still standing turns it orange and is said first.
  func testADownDotIsShapedByWhy() {
    XCTAssertEqual(dot(turnEnd: .done, down: .stopped).symbol, "stop.circle")
    XCTAssertEqual(dot(turnEnd: .cutByYou, down: .takenDown).symbol, "pause.circle")
    XCTAssertEqual(dot(turnEnd: .failed, down: .exited).symbol, "xmark.circle")
    XCTAssertEqual(dot(down: .launchFailed).symbol, "exclamationmark.triangle")
    XCTAssertEqual(dot(down: .launchFailed, signedOut: true).label, "not running: signed out")
    XCTAssertEqual(dot().symbol, "circle.dashed")
    XCTAssertEqual(dot(waiting: true).symbol, "exclamationmark.circle")
    let waitingStopped = dot(waiting: true, down: .stopped)
    XCTAssertEqual(waitingStopped.symbol, "stop.circle")
    XCTAssertEqual(waitingStopped.tint, .systemOrange)
    XCTAssertEqual(waitingStopped.label, "needs you, stopped by you")
    XCTAssertEqual(
      dot(waiting: true, down: .exited).label, "needs you, not running: its engine exited")
    XCTAssertEqual(dot(live: true, held: true, turnEnd: .done).symbol, "lock.circle")
  }

  private func waitingOnABox() -> AgentSession {
    let session = AgentSession(worktreeID: UUID(), isDetached: true)
    session.adoptWrapUpPreview(
      TurnWrapUp.replay([
        .prompted, .wrapUp(id: "w", input: ["recap": "Waiting on you.", "blocked": true]),
        .turnEnded,
      ]))
    return session
  }

  /// The person's stop is (b) and nothing else: the box waiting on them is (d) and stays.
  func testAStopByThePersonLeavesTheBox() {
    let session = waitingOnABox()
    session.stop()
    XCTAssertEqual(session.downReason, .stopped)
    XCTAssertEqual(session.railState, .needsAttention)
    XCTAssertEqual(session.dot.label, "needs you, stopped by you")
  }

  /// A swap — the reconnect after `/login` — records nothing and leaves the box.
  func testASwapRecordsNothing() {
    let session = waitingOnABox()
    session.swapEngine()
    XCTAssertNil(session.downReason)
    XCTAssertEqual(session.railState, .needsAttention)
  }

  /// (a)–(c) ride the window across a relaunch, and the launch's word is applied once.
  func testTheFactsRoundTrip() throws {
    let workspace = Workspace()
    let stopped = AgentSession(worktreeID: UUID(), isDetached: true)
    stopped.restoreDown(DotFacts(up: false, down: .stopped, turnEnd: .done))
    let wasUp = AgentSession(worktreeID: UUID(), isDetached: true)
    wasUp.restoreDown(DotFacts(up: false, down: .takenDown, turnEnd: .failed))
    let unknown = AgentSession(worktreeID: UUID(), isDetached: true)
    workspace.sessions = [stopped, wasUp, unknown]

    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    workspace.encodeState(to: archiver)
    archiver.finishEncoding()
    let restored = Workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))
    func revived(_ id: UUID) -> AgentSession {
      let session = AgentSession(id: id, worktreeID: UUID(), isDetached: true)
      restored.applyRestoredPrefs(to: session)
      return session
    }
    XCTAssertEqual(revived(stopped.id).dot.symbol, "stop.circle")
    let again = revived(wasUp.id)
    XCTAssertEqual(again.downReason, .takenDown)
    XCTAssertEqual(again.lastTurnEnd, .failed)
    XCTAssertEqual(revived(unknown.id).dot.symbol, "circle.dashed")
    XCTAssertNil(revived(wasUp.id).downReason, "applied once")
  }

  /// An engine up when the window saved comes back taken down by hukan, unless the person's stop
  /// was already on it.
  func testAnEngineUpWhenSavedComesBackTakenDownUnlessStopped() {
    let up = AgentSession(worktreeID: UUID(), isDetached: true)
    up.restoreDown(DotFacts(up: true, down: nil, turnEnd: .done))
    XCTAssertEqual(up.downReason, .takenDown)
    let stopping = AgentSession(worktreeID: UUID(), isDetached: true)
    stopping.restoreDown(DotFacts(up: true, down: .stopped, turnEnd: nil))
    XCTAssertEqual(stopping.downReason, .stopped)
  }

  /// A repository closed and opened again in the same window finds what its sessions left.
  func testAClosedRepositoryKeepsItsSessionsFacts() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = Workspace()
    let worktree = workspace.addWorktree(directory)
    let session = AgentSession(worktreeID: worktree.id, isDetached: true)
    workspace.sessions = [session]
    session.stop()
    workspace.closeRepository(worktree.repositoryID)
    let again = AgentSession(id: session.id, worktreeID: UUID(), isDetached: true)
    workspace.applyRestoredPrefs(to: again)
    XCTAssertEqual(again.downReason, .stopped)
  }
}
