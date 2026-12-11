import XCTest

@testable import Hukan

/// The engine's argv, read without launching it. What is pinned here is the lines hukan adds to the
/// system prompt: the window follows a session between worktrees by the results of `EnterWorktree`
/// and `ExitWorktree`, and labels its row by what `set_tags` was given — and nothing but these lines
/// steers the model toward either.
final class LaunchArgumentsTests: XCTestCase {
  private func flag(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
      return nil
    }
    return arguments[index + 1]
  }

  /// The id hukan mints goes to the engine in the CLI's own spelling, so the transcript it
  /// creates is named like every other one in the store rather than in `uuidString`'s upper case.
  func testTheSessionIDIsPassedInLowerCase() {
    let id = UUID(uuidString: "FFF40972-FBDE-40F0-B6F8-1EA442254E7C")!
    XCTAssertEqual(
      flag("--session-id", in: ClaudeSession.launchArguments(id: id)),
      "fff40972-fbde-40f0-b6f8-1ea442254e7c")
    XCTAssertEqual(
      flag("--resume", in: ClaudeSession.launchArguments(id: id, resume: true)),
      "fff40972-fbde-40f0-b6f8-1ea442254e7c")
  }

  func testTheWorktreeInstructionIsAppendedToTheSystemPrompt() {
    let arguments = ClaudeSession.launchArguments(id: UUID())
    XCTAssertEqual(
      flag("--append-system-prompt", in: arguments),
      ClaudeSession.worktreeInstruction + "\n" + ClaudeSession.tagInstruction + "\n"
        + ClaudeSession.pullRequestInstruction + "\n" + ClaudeSession.planInstruction + "\n"
        + ClaudeSession.wrapUpInstruction + "\n" + ClaudeSession.sessionsInstruction)
    XCTAssertTrue(ClaudeSession.worktreeInstruction.contains("EnterWorktree"))
    XCTAssertTrue(ClaudeSession.worktreeInstruction.contains("ExitWorktree"))
  }

  /// Passed on every launch: a resume reads the prompt the conversation was begun with
  /// (`prompt_snapshot`), but an engine with no snapshot to resume on reads this one,
  /// so a resume carries it too — unlike `--model`, which a resume leaves to the engine.
  func testTheInstructionRidesAResumeAsWell() {
    let arguments = ClaudeSession.launchArguments(id: UUID(), model: "opus", resume: true)
    XCTAssertEqual(
      flag("--append-system-prompt", in: arguments), ClaudeSession.systemPromptAppendix)
    XCTAssertNil(flag("--model", in: arguments))
  }

  /// Nothing about the app itself: identity is not an instruction, and the only behaviour it
  /// could add is the agent driving the app.
  func testTheInstructionDoesNotNameTheApp() {
    XCTAssertFalse(ClaudeSession.worktreeInstruction.lowercased().contains("hukan"))
    // The tag line names the tool, whose name carries the server's; that is the only place.
    let tool = "mcp__hukan__set_tags"
    XCTAssertTrue(ClaudeSession.tagInstruction.contains(tool))
    XCTAssertFalse(
      ClaudeSession.tagInstruction.replacingOccurrences(of: tool, with: "").lowercased()
        .contains("hukan"))
    // The pull-request line names the desktop app's server, never hukan.
    XCTAssertTrue(ClaudeSession.pullRequestInstruction.contains("mcp__ccd_pr__bind_pr"))
    XCTAssertFalse(ClaudeSession.pullRequestInstruction.lowercased().contains("hukan"))
    // And the task list's.
    XCTAssertTrue(ClaudeSession.planInstruction.contains("mcp__ccd_turn__update_plan"))
    XCTAssertFalse(ClaudeSession.planInstruction.lowercased().contains("hukan"))
    // And the wrap-up's.
    XCTAssertTrue(ClaudeSession.wrapUpInstruction.contains("mcp__ccd_turn__wrap_up"))
    XCTAssertFalse(ClaudeSession.wrapUpInstruction.lowercased().contains("hukan"))
    // So does the section on starting sessions, and the side session's own.
    XCTAssertFalse(
      ClaudeSession.sessionsInstruction
        .replacingOccurrences(of: "mcp__hukan__start_session", with: "")
        .replacingOccurrences(of: "mcp__hukan__hand_off_to_session", with: "")
        .lowercased().contains("hukan"))
    XCTAssertFalse(
      ClaudeSession.sideSessionInstruction(notes: nil).lowercased().contains("hukan"))
  }

  /// The tool the line names is one the server actually lists — a renamed tool would leave the
  /// line steering the model at nothing.
  func testTheTagInstructionNamesAToolTheServerLists() {
    XCTAssertTrue(HukanMCP.tools.contains { $0.name == HukanMCP.setTagsTool })
    XCTAssertTrue(ClaudeSession.tagInstruction.contains("`kind: value`"))
  }

  /// The sessions section says to report a session by its title. It does not name the list that
  /// maps a messaging name to one: no line names the session-management server (see
  /// `SessionManagementTests`), whose own description carries `agentName`.
  func testTheSessionsInstructionSaysToCallASessionByItsTitle() {
    XCTAssertTrue(ClaudeSession.sessionsInstruction.contains("call another session by its title"))
    let list = SessionManagementMCP.tools.first { $0.name == SessionManagementMCP.listSessionsTool }
    XCTAssertTrue(list?.description.contains("agentName") ?? false)
  }

  func testThePullRequestInstructionNamesAToolTheServerLists() {
    XCTAssertTrue(PullRequestMCP.tools.contains { $0.name == PullRequestMCP.bindTool })
  }

  /// One line, plan A: every turn that did work closes with the call, and the answer follows it
  /// in full; the fields and their limits are the description's.
  func testTheWrapUpInstructionIsOneLineNamingAToolTheServerLists() {
    XCTAssertTrue(TurnPlanMCP.tools.contains { $0.name == TurnPlanMCP.wrapUpTool })
    XCTAssertFalse(ClaudeSession.wrapUpInstruction.contains("\n"))
    XCTAssertTrue(ClaudeSession.wrapUpInstruction.contains("changed files"))
    XCTAssertTrue(ClaudeSession.wrapUpInstruction.contains("ran commands"))
    XCTAssertTrue(ClaudeSession.wrapUpInstruction.contains("kept a task list"))
    XCTAssertTrue(ClaudeSession.wrapUpInstruction.contains("in full after it"))
    XCTAssertTrue(TurnPlanMCP.wrapUpDescription.contains("recap never replaces"))
  }

  /// One line: the cue is a request that edits files or runs more than one command, and the
  /// practice — beside another call, advanced as steps finish — is the tool description's.
  func testThePlanInstructionIsOneLineNamingAToolTheServerLists() {
    XCTAssertTrue(TurnPlanMCP.tools.contains { $0.name == TurnPlanMCP.updatePlanTool })
    XCTAssertFalse(ClaudeSession.planInstruction.contains("\n"))
    XCTAssertTrue(ClaudeSession.planInstruction.contains("edits files"))
    XCTAssertTrue(ClaudeSession.planInstruction.contains("more than one command"))
    XCTAssertTrue(TurnPlanMCP.description.contains("IN THE SAME MESSAGE"))
    XCTAssertTrue(TurnPlanMCP.description.contains("{\"advance\": true}"))
  }

  /// A resume is not given `--model` — the engine starts on the model it remembered — so a model
  /// picked while the session was down is held for its next start to send down the stream, the way
  /// a pick on a running engine is. Left to the flag, the pick was dropped: the engine reported its
  /// old model on the first turn and the picker snapped back to it.
  func testAModelPickedWhileTheEngineIsDownIsHeldForTheNextStart() {
    let session = AgentSession(worktreeID: UUID(), isDetached: true)
    session.model = "opus"
    session.setModel("sonnet")
    XCTAssertNil(
      flag(
        "--model", in: ClaudeSession.launchArguments(id: session.id, model: "sonnet", resume: true))
    )
    XCTAssertEqual(session.modelPickedWhileDown, "sonnet")
    XCTAssertEqual(session.model, "sonnet")
  }
}
