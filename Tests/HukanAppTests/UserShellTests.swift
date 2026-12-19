import XCTest

@testable import Hukan

/// A command the person runs after `!` — Claude Code's bash mode, Codex's user shell. The record
/// shapes are real ones, trimmed: Claude Code files the command and its output as two messages
/// (hukan writes the same two), Codex as a `commandExecution` item whose source is `userShell`.
final class UserShellTests: XCTestCase {
  func testOnlyABangWithSomethingAfterItRunsACommand() {
    XCTAssertEqual(AgentSession.shellCommand(in: "!git status"), "git status")
    XCTAssertEqual(AgentSession.shellCommand(in: "! ls -la \n"), "ls -la")
    XCTAssertNil(AgentSession.shellCommand(in: "!"))
    XCTAssertNil(AgentSession.shellCommand(in: "!  "))
    XCTAssertNil(AgentSession.shellCommand(in: " !ls"))
    XCTAssertNil(AgentSession.shellCommand(in: "run !ls"))
  }

  /// Read `lines` as a transcript.
  private func history(_ lines: [[String: Any]]) throws -> [HistoryRecord] {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("t.jsonl")
    let data = try lines.map { try JSONSerialization.data(withJSONObject: $0) }
      .reduce(into: Data()) { $0 += $1 + Data([0x0a]) }
    try data.write(to: url)
    return try XCTUnwrap(ClaudeSessionStore.history(at: url)).records
  }

  /// The terminal UI's shape: the output a message of its own, and — on a session's first
  /// command — the engine's attachment records between the two.
  func testClaudeCodesTwoMessagesReadBackAsOneCommandWithItsOutput() throws {
    let records = try history([
      [
        "type": "user", "uuid": "a", "parentUuid": NSNull(),
        "timestamp": "2026-12-19T01:26:31.000Z",
        "message": [
          "role": "user",
          "content": [["type": "text", "text": "<bash-input>echo hi</bash-input>"]],
        ],
      ],
      [
        "type": "attachment", "uuid": "att", "parentUuid": "a",
        "timestamp": "2026-12-19T01:26:31.050Z", "attachment": ["type": "date_change"],
      ],
      [
        "type": "user", "uuid": "b", "parentUuid": "att",
        "timestamp": "2026-12-19T01:26:31.100Z",
        "message": [
          "role": "user",
          "content": "<bash-stdout>hi</bash-stdout><bash-stderr>warning</bash-stderr>",
        ],
      ],
      [
        "type": "user", "uuid": "c", "parentUuid": "b", "timestamp": "2026-12-19T01:26:40.000Z",
        "message": ["role": "user", "content": "what did it print?"],
      ],
    ])
    XCTAssertEqual(records.count, 2)
    guard case .userShell(let command, let exitCode) = records[0].kind else {
      return XCTFail("\(records[0].kind)")
    }
    XCTAssertEqual(command, "echo hi")
    XCTAssertNil(exitCode)
    XCTAssertEqual(records[0].result?.text, "hi\nwarning")
    guard case .userText(let text) = records[1].kind else { return XCTFail("\(records[1].kind)") }
    XCTAssertEqual(text, "what did it print?")

    let drawn = Transcript.render(records).string
    XCTAssertTrue(drawn.contains("! echo hi"), drawn)
    XCTAssertTrue(drawn.contains("hi\nwarning"), drawn)
    XCTAssertFalse(drawn.contains("bash-"), drawn)
  }

  /// hukan's shape: one message of two blocks, with the exit code, and tags printed inside the
  /// command or the output read as text rather than as the end of the record.
  func testHukansOneMessageReadsBackWithItsExitCodeAndLiteralTags() throws {
    let records = try history([
      [
        "type": "user", "uuid": "a", "parentUuid": NSNull(),
        "message": [
          "role": "user",
          "content": [
            ["type": "text", "text": "<bash-input>echo '</bash-input>'; false</bash-input>"],
            [
              "type": "text",
              "text": "<bash-stdout></bash-stdout> printed</bash-stdout><bash-stderr>"
                + "</bash-stderr><bash-exit-code>1</bash-exit-code>",
            ],
          ],
        ],
      ]
    ])
    XCTAssertEqual(records.count, 1)
    guard case .userShell(let command, let exitCode) = records[0].kind else {
      return XCTFail("\(records[0].kind)")
    }
    XCTAssertEqual(command, "echo '</bash-input>'; false")
    XCTAssertEqual(exitCode, 1)
    XCTAssertEqual(records[0].result?.text, "</bash-stdout> printed")
    XCTAssertEqual(records[0].result?.isError, true)
  }

  func testACodexCommandsTurnChecksOffNoStep() {
    let shell: [String: Any] = [
      "id": "t1", "status": "completed",
      "items": [
        [
          "type": "commandExecution", "id": "c", "source": "userShell",
          "command": "/bin/zsh -lc pwd", "status": "completed",
        ]
      ],
    ]
    var agents = shell
    agents["items"] = [["type": "agentMessage", "id": "m", "text": "done"]]
    let ended = { (turn: [String: Any]) in
      CodexHistory.snapshot(turns: [turn]).planEvents.contains {
        if case .turnEnded = $0 { return true }
        return false
      }
    }
    XCTAssertFalse(ended(shell))
    XCTAssertTrue(ended(agents))
  }

  func testCodexsWrappedCommandIsUnquotedBackToWhatWasTyped() {
    XCTAssertEqual(
      CodexHistory.userShellCommand("/bin/zsh -lc 'echo hi | tr a-z A-Z; pwd'"),
      "echo hi | tr a-z A-Z; pwd")
    XCTAssertEqual(
      CodexHistory.userShellCommand(#"/bin/zsh -lc 'echo '"'"'quoted'"'"''"#), "echo 'quoted'")
    XCTAssertEqual(CodexHistory.userShellCommand(#"/bin/bash -c "say \"hi\"""#), #"say "hi""#)
    XCTAssertEqual(CodexHistory.userShellCommand("/bin/zsh -lc ls"), "ls")
    XCTAssertEqual(CodexHistory.userShellCommand("ls -la"), "ls -la")
  }

  func testACodexUserShellItemIsTheCommandNotAToolCall() throws {
    let item: [String: Any] = [
      "type": "commandExecution", "id": "db61b117", "source": "userShell",
      "command": "/bin/zsh -lc 'false; echo out'", "status": "completed",
      "aggregatedOutput": "out\n", "exitCode": 1,
    ]
    let record = try XCTUnwrap(CodexHistory.record(item))
    guard case .userShell(let command, let exitCode) = record.kind else {
      return XCTFail("\(record.kind)")
    }
    XCTAssertEqual(command, "false; echo out")
    XCTAssertEqual(exitCode, 1)
    XCTAssertEqual(record.result?.text, "out\n")

    var agents = item
    agents["source"] = "agent"
    guard case .toolUse = try XCTUnwrap(CodexHistory.record(agents)).kind else {
      return XCTFail("an agent's command is a tool call")
    }
  }

  func testTheOutputSaysAFailureAndAnEmptyRunAndCapsWhatItDraws() {
    XCTAssertTrue(
      Transcript.userShellOutput("boom", exitCode: 2).string.contains("Exit code 2"))
    XCTAssertTrue(Transcript.userShellOutput("", exitCode: 0).string.contains("No output"))
    XCTAssertFalse(Transcript.userShellOutput("fine\n", exitCode: 0).string.contains("No output"))
    let long = (1...250).map(String.init).joined(separator: "\n")
    let drawn = Transcript.userShellOutput(long, exitCode: nil).string
    XCTAssertTrue(drawn.contains("\n200\n"), drawn)
    XCTAssertFalse(drawn.contains("201"), drawn)
    XCTAssertTrue(drawn.contains("… 50 more lines"), drawn)
    let crlf = (1...250).map(String.init).joined(separator: "\r\n")
    XCTAssertTrue(
      Transcript.userShellOutput(crlf, exitCode: nil).string.contains("… 50 more lines"))
  }

  func testARunCapturesBothStreamsAndTheStatus() {
    let done = expectation(description: "ran")
    var outcome: UserShell.Outcome?
    let shell = UserShell(
      "echo out; echo err >&2; exit 3", in: FileManager.default.temporaryDirectory
    ) {
      outcome = $0
      done.fulfill()
    }
    wait(for: [done], timeout: 30)
    _ = shell
    XCTAssertTrue(outcome?.stdout.hasSuffix("out\n") == true, outcome?.stdout ?? "")
    XCTAssertTrue(outcome?.stderr.contains("err") == true, outcome?.stderr ?? "")
    XCTAssertEqual(outcome?.status, 3)
    XCTAssertEqual(outcome?.cancelled, false)
  }

  func testOutputIsCappedWhileItIsRead() {
    let done = expectation(description: "ran")
    var outcome: UserShell.Outcome?
    let shell = UserShell(
      "head -c 2000000 /dev/zero | tr '\\0' x", in: FileManager.default.temporaryDirectory
    ) {
      outcome = $0
      done.fulfill()
    }
    wait(for: [done], timeout: 30)
    _ = shell
    let stdout = outcome?.stdout ?? ""
    XCTAssertLessThan(stdout.count, UserShell.outputLimit + 200)
    XCTAssertTrue(stdout.contains("output truncated"), String(stdout.suffix(200)))
  }

  /// A process left in the background holds the pipes open; the command is over when the shell
  /// is, not when that process lets go.
  func testABackgroundedProcessDoesNotHoldTheRunOpen() {
    let done = expectation(description: "ran")
    var outcome: UserShell.Outcome?
    let started = Date()
    let shell = UserShell("sleep 8 & echo done", in: FileManager.default.temporaryDirectory) {
      outcome = $0
      done.fulfill()
    }
    wait(for: [done], timeout: 30)
    XCTAssertTrue(outcome?.stdout.contains("done") == true, outcome?.stdout ?? "")
    XCTAssertLessThan(Date().timeIntervalSince(started), 6)
    shell.cancel()
  }

  func testAStopReachesWhatTheCommandStarted() {
    let done = expectation(description: "stopped")
    var outcome: UserShell.Outcome?
    let shell = UserShell("sleep 30", in: FileManager.default.temporaryDirectory) {
      outcome = $0
      done.fulfill()
    }
    // Past the rc, so the `sleep` is running when the stop lands.
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { shell.cancel() }
    wait(for: [done], timeout: 20)
    XCTAssertEqual(outcome?.cancelled, true)
  }

  // MARK: When a session may run one

  /// A session on an engine that was never started: it is asked things and answers nothing.
  private func session() -> AgentSession {
    let session = AgentSession(worktreeID: UUID())
    session.runner = ClaudeSession(
      id: session.id, worktree: FileManager.default.temporaryDirectory)
    return session
  }

  func testSendNowDoesNotRunACommandBeforeTheFolderChangeIsAnswered() {
    let session = session()
    session.moveFolder(to: "/elsewhere") { _ in }
    session.runShell("!true")
    XCTAssertEqual(session.queuedMessages.count, 1)
    session.sendQueuedNow(at: 0)
    XCTAssertEqual(session.queuedMessages.map(\.text), ["!true"])
    XCTAssertFalse(session.isTurnActive, "it would have run in the checkout being left")
  }

  func testACommandWaitsForTheOneBeingStopped() {
    let session = session()
    session.runShell("!sleep 30")
    XCTAssertTrue(session.isTurnActive)
    // A turn of the engine's own opens beside it, and the stop takes both.
    session.apply(ClaudeEvent(type: "system", subtype: "init", payload: [:]))
    session.interrupt()
    XCTAssertFalse(session.isTurnActive)
    session.runShell("!true")
    XCTAssertEqual(session.queuedMessages.map(\.text), ["!true"])
  }
}
