import XCTest

@testable import Hukan

/// Naming a session from its transcript. Claude Code renames itself during the opening
/// exchange and then re-appends the settled name for the rest of the run, so the mistake
/// these guard against is taking the first `ai-title` and showing a name the session has
/// already dropped.
final class SessionTitleTests: XCTestCase {
  private var worktree: URL!

  override func setUpWithError() throws {
    worktree = URL(fileURLWithPath: "/tmp/hukan-title-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: ClaudeSessionStore.directory(for: worktree), withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: ClaudeSessionStore.directory(for: worktree))
  }

  /// Writes `lines` as a transcript and returns the name it is read back under.
  private func title(_ lines: [String]) throws -> String? {
    let id = UUID()
    try lines.joined(separator: "\n").write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: worktree),
      atomically: true, encoding: .utf8)
    return ClaudeSessionStore.title(id: id, worktree: worktree)
  }

  private func userLine(_ text: String) -> String {
    #"{"type":"user","message":{"role":"user","content":"\#(text)"}}"#
  }

  private func titleLine(_ text: String) -> String {
    #"{"type":"ai-title","aiTitle":"\#(text)"}"#
  }

  func testLastNameWins() throws {
    // The rename during the opening exchange, then the same name re-appended as it runs.
    let lines =
      [userLine("start"), titleLine("First guess"), titleLine("Settled name")]
      + (0..<50).map { _ in titleLine("Settled name") }
    XCTAssertEqual(try title(lines), "Settled name")
  }

  func testNameFarBackIsStillFound() throws {
    // Named once at the top and never again, then a long run of turns: the search from the
    // end has no window to fall short of.
    let lines =
      [userLine("start"), titleLine("Named once")]
      + (0..<400).map { userLine("turn \($0)") }
    XCTAssertEqual(try title(lines), "Named once")
  }

  func testMentioningTheMarkerIsNotAName() throws {
    // The search jumps to the last "ai-title" in the bytes, which a turn can talk about
    // without being one — that line parses to no name and the search carries on.
    let lines = [
      userLine("start"), titleLine("Settled name"),
      userLine("why is ai-title written twice?"),
    ]
    XCTAssertEqual(try title(lines), "Settled name")
  }

  func testFallsBackToTheFirstThingTheUserTyped() throws {
    let lines = [
      #"{"type":"user","isMeta":true,"message":{"role":"user","content":"boilerplate"}}"#,
      #"{"type":"user","isSidechain":true,"message":{"role":"user","content":"subagent"}}"#,
      userLine("what the user typed"),
      userLine("a later turn"),
    ]
    XCTAssertEqual(try title(lines), "what the user typed")
  }

  func testBlankNameDoesNotCountAsOne() throws {
    XCTAssertEqual(try title([userLine("typed"), titleLine("   ")]), "typed")
  }

  /// A rename writes `custom-title` and `agent-name`, and the engine re-appends them every time it
  /// starts — with the `ai-title` it drew up written after them. Read by position, the drawn-up
  /// name would come back over the chosen one on every restart, so the kind outranks the place.
  func testAChosenNameBeatsADrawnUpOneWrittenAfterIt() throws {
    let lines = [
      userLine("start"), titleLine("Drawn up"),
      #"{"type":"custom-title","customTitle":"Chosen name"}"#,
      #"{"type":"agent-name","agentName":"Chosen name"}"#,
      // An engine starting again: the chosen name re-appended, then the drawn-up one.
      #"{"type":"custom-title","customTitle":"Chosen name"}"#,
      titleLine("Drawn up"),
    ]
    XCTAssertEqual(try title(lines), "Chosen name")
  }

  /// What a conversation reset carries over is only a name someone chose: one the engine drew up
  /// was drawn from the conversation that is gone.
  func testOnlyAChosenNameIsCarriedOverAReset() throws {
    func chosen(_ lines: [String]) throws -> String? {
      let id = UUID()
      try lines.joined(separator: "\n").write(
        to: ClaudeSessionStore.transcriptURL(id: id, worktree: worktree),
        atomically: true, encoding: .utf8)
      return ClaudeSessionStore.chosenTitle(id: id, worktree: worktree)
    }
    XCTAssertNil(try chosen([userLine("start"), titleLine("Drawn up")]))
    XCTAssertNil(try chosen([userLine("start")]))
    XCTAssertEqual(
      try chosen([
        userLine("start"), #"{"type":"custom-title","customTitle":"Chosen name"}"#,
        titleLine("Drawn up"),
      ]), "Chosen name")
    XCTAssertNil(ClaudeSessionStore.chosenTitle(id: UUID(), worktree: worktree))
  }

  /// The engine's own list reads `agent-name` before `custom-title`, so hukan does too — they
  /// only disagree when a name came from somewhere other than a rename.
  func testAnAgentNameBeatsACustomTitle() throws {
    let lines = [
      userLine("start"), #"{"type":"agent-name","agentName":"Agent"}"#,
      #"{"type":"custom-title","customTitle":"Custom"}"#,
    ]
    XCTAssertEqual(try title(lines), "Agent")
  }

  /// Followed live, the strongest name in what was appended is the one taken — the restart's
  /// trailing `ai-title` must not undo the rename written just before it.
  func testTheTailReadKeepsTheChosenName() throws {
    let id = UUID()
    let url = ClaudeSessionStore.transcriptURL(id: id, worktree: worktree)
    try (userLine("start") + "\n").write(to: url, atomically: true, encoding: .utf8)
    let cursor = ClaudeSessionStore.HistoryCursor(
      offset: (try Data(contentsOf: url)).count, lastUUID: nil)
    let handle = try FileHandle(forWritingTo: url)
    handle.seekToEndOfFile()
    handle.write(
      Data(
        ([#"{"type":"custom-title","customTitle":"Chosen name"}"#, titleLine("Drawn up")]
          .joined(separator: "\n") + "\n").utf8))
    try handle.close()
    guard
      case .appended(_, _, let title, _, _) = ClaudeSessionStore.historyTail(
        id: id, worktree: worktree, since: cursor)
    else { return XCTFail("expected the appended names to be read") }
    XCTAssertEqual(title, "Chosen name")
  }

  /// What a suggestion is drawn from: everything the person typed, in order, and nothing else.
  func testPromptsAreWhatThePersonTyped() throws {
    let id = UUID()
    try [
      #"{"type":"user","isMeta":true,"message":{"role":"user","content":"boilerplate"}}"#,
      userLine("first"), titleLine("Name"), userLine("second"),
      #"{"type":"user","isSidechain":true,"message":{"role":"user","content":"subagent"}}"#,
      userLine("third"),
    ].joined(separator: "\n").write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: worktree),
      atomically: true, encoding: .utf8)
    XCTAssertEqual(
      ClaudeSessionStore.prompts(id: id, worktree: worktree), ["first", "second", "third"])
  }

  func testMissingTranscriptHasNoName() {
    XCTAssertNil(ClaudeSessionStore.title(id: UUID(), worktree: worktree))
  }

  /// Writes `lines` as a transcript and returns the message the engine is asked to name it from.
  private func firstPrompt(_ lines: [String]) throws -> String? {
    let id = UUID()
    try lines.joined(separator: "\n").write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: worktree),
      atomically: true, encoding: .utf8)
    return ClaudeSessionStore.firstPrompt(id: id, worktree: worktree)
  }

  /// The engine names a conversation from its opening, so that is what it is handed — skipping
  /// the records nobody typed, and whatever name the session already carries.
  func testNameIsAskedForFromTheOpeningMessage() throws {
    let lines = [
      #"{"type":"user","isMeta":true,"message":{"role":"user","content":"boilerplate"}}"#,
      titleLine("Old name"),
      userLine("what the user typed"),
      userLine("a later turn"),
    ]
    XCTAssertEqual(try firstPrompt(lines), "what the user typed")
  }

  /// Whole, not cut to a row: the cap is the rail's, and the engine sizes its own input.
  func testOpeningMessageIsHandedOverWhole() throws {
    let long = String(repeating: "あ", count: 500)
    XCTAssertEqual(try firstPrompt([userLine(long + "\\nsecond line")]), long + "\nsecond line")
  }

  /// The engine's name arrives on the stream — the reply to the request, and a rename made
  /// elsewhere — and takes over from hukan's guess in the same shape a stored name has.
  func testTitleChangeOnTheStreamRenamesTheSession() {
    let session = AgentSession(worktreeID: UUID())
    session.title = "what the user typed"
    session.apply(
      ClaudeEvent(
        type: "system", subtype: "session_title_changed",
        payload: ["title": String(repeating: "x", count: 500)]))
    XCTAssertEqual(session.title?.count, 61)
    session.apply(
      ClaudeEvent(type: "system", subtype: "session_title_changed", payload: ["title": "  "]))
    XCTAssertEqual(session.title?.count, 61, "a blank name is no name")
  }

  /// A title is a rail row, and the rail typesets it on one line with `sizeToFit`. The fallback
  /// is the first message someone sent, which in a real project runs to hundreds of thousands of
  /// characters — uncapped, one such row cost 256 ms of CoreText and a switch 2.4 s. The cap is
  /// what keeps a title a title.
  func testFallbackIsCutToOneShortLine() throws {
    let long = String(repeating: "あ", count: 900_000)
    let name = try title([userLine(long)])
    XCTAssertEqual(name?.count, 61, "sixty characters plus the ellipsis")
    XCTAssertEqual(name?.last, "…")
  }

  /// Only the first line: a pasted message's second paragraph is not part of its name.
  func testFallbackTakesTheFirstLineOnly() throws {
    let name = try title([userLine("fix the gutter\\nand also the rail\\nand the browser")])
    XCTAssertEqual(name, "fix the gutter")
  }

  /// The engine's own name goes through the same shape. It comes from outside hukan, and one
  /// invariant covering every title beats trusting the writer to keep it short.
  func testEngineNameIsCappedTheSameWay() throws {
    let name = try title([titleLine(String(repeating: "x", count: 500))])
    XCTAssertEqual(name?.count, 61)
    XCTAssertEqual(name?.last, "…")
  }

  /// The live guess and the one read back off disk are the same string, so a session's row does
  /// not change form when it is restored.
  func testLiveGuessMatchesTheStoredFallback() throws {
    let message = "refactor the transcript so it loads tail-first, then check the rail"
    // As typed: padded, and with a blank first line the trim has to eat before the cut.
    let typed = "  \n  " + message + "  "
    XCTAssertEqual(ClaudeSessionStore.titleLine(from: typed), try title([userLine(message)]))
  }
}
