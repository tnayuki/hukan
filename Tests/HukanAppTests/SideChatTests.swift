import XCTest

@testable import Hukan

/// A side chat: the parent's conversation branched into an engine that reads and writes nothing
/// down (`AgentSession.sideChatOf`). What is pinned is the launch that makes it so, and the two
/// ways in — `/btw` in the composer and a selection's menu.
final class SideChatTests: XCTestCase {
  private func flag(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
      return nil
    }
    return arguments[index + 1]
  }

  /// A branch of the parent, kept off disk, with the built-in tools cut to reading and no MCP
  /// server at all — `--tools` alone leaves the account's connectors in.
  func testTheLaunchBranchesTheParentReadOnlyAndKeepsNothing() {
    let parent = UUID(uuidString: "FFF40972-FBDE-40F0-B6F8-1EA442254E7C")!
    let arguments = ClaudeSession.sideChatArguments(id: UUID(), parent: parent, effort: "high")
    XCTAssertEqual(flag("--resume", in: arguments), "fff40972-fbde-40f0-b6f8-1ea442254e7c")
    XCTAssertTrue(arguments.contains("--fork-session"))
    XCTAssertTrue(arguments.contains("--no-session-persistence"))
    XCTAssertEqual(flag("--tools", in: arguments), "Read,Grep,Glob")
    XCTAssertTrue(arguments.contains("--strict-mcp-config"))
    XCTAssertNil(flag("--mcp-config", in: arguments))
    XCTAssertEqual(flag("--permission-mode", in: arguments), "default")
    // No settings file is read, so no hook a user or a project configured runs for an aside.
    XCTAssertEqual(flag("--setting-sources", in: arguments), "")
    XCTAssertEqual(flag("--settings", in: arguments), #"{"disableAllHooks":true}"#)
    XCTAssertEqual(flag("--effort", in: arguments), "high")
    // The resumed conversation runs on its own prompt, and keeps its own model.
    XCTAssertNil(flag("--append-system-prompt", in: arguments))
    XCTAssertNil(flag("--model", in: arguments))
  }

  /// None of hukan's servers is hosted for it, so nothing the window carries out is in reach.
  func testTheInitializeHostsNoServers() {
    XCTAssertNil(ClaudeSession.sideChatInitializeRequest["sdkMcpServers"])
    XCTAssertEqual(ClaudeSession.sideChatInitializeRequest["subtype"] as? String, "initialize")
  }

  func testBtwIsReadOnlyAsTheCommand() {
    XCTAssertEqual(AgentSession.sideChatQuestion(in: "/btw why is this slow?"), "why is this slow?")
    XCTAssertEqual(AgentSession.sideChatQuestion(in: "  /btw\n"), "")
    XCTAssertEqual(
      AgentSession.sideChatQuestion(in: "/btw\nline one\nline two"), "line one\nline two")
    XCTAssertNil(AgentSession.sideChatQuestion(in: "/btwx"))
    XCTAssertNil(AgentSession.sideChatQuestion(in: "see /btw"))
  }

  /// `/btw` from the composer never reaches the engine: it asks the window for a side chat, and
  /// nothing starts.
  func testBtwInASessionAsksForASideChatInstead() {
    let session = AgentSession(worktreeID: UUID())
    var asked: [String] = []
    var started = 0
    session.onSideChatRequested = { question, _ in asked.append(question) }
    session.onNeedsStart = { started += 1 }
    session.askAside("what does this flag do?")
    XCTAssertEqual(asked, ["what does this flag do?"])
    XCTAssertEqual(started, 0)
    XCTAssertFalse(session.hasSent)
  }

  /// A line arriving any other way — a script, an outside client, another session's brief — is a
  /// message to the conversation, whatever it starts with: opening a tab is not its to do.
  func testBtwSentFromOutsideTheComposerIsAMessage() {
    let session = AgentSession(worktreeID: UUID())
    var asked: [String] = []
    var started = 0
    session.onSideChatRequested = { question, _ in asked.append(question) }
    session.onNeedsStart = { started += 1 }
    session.send("/btw what does this flag do?")
    XCTAssertEqual(asked, [])
    XCTAssertEqual(started, 1)
  }

  /// What came with `/btw` goes with it: a screenshot attached to the question is what it is about.
  func testBtwTakesItsAttachmentsAlong() {
    let session = AgentSession(worktreeID: UUID())
    var asked: [(String, [Attachment])] = []
    session.onSideChatRequested = { asked.append(($0, $1)) }
    let shot = Attachment(path: "/tmp/screenshot.png", isImage: true)
    session.askAside("what is this?", attachments: [shot])
    XCTAssertEqual(asked.map(\.0), ["what is this?"])
    XCTAssertEqual(asked.map(\.1), [[shot]])
  }

  /// An aside is not a prompt of the conversation, so it is not offered back as one — whether it
  /// was sent as `/btw` from the session's composer or typed in a side chat's own.
  func testAnAsideStaysOutOfThePastPrompts() throws {
    let workspace = Workspace()
    let worktree = try workspace.makeScratch()
    defer {
      workspace.dropRepository(worktree.repository)
      try? FileManager.default.removeItem(at: worktree.url)
      try? FileManager.default.removeItem(at: ClaudeSessionStore.directory(for: worktree.url))
    }
    worktree.repository.promptHistory = []
    workspace.selectedWorktreeID = worktree.id

    let column = RunningColumnViewController()
    column.workspace = workspace
    column.loadViewIfNeeded()
    column.composerForScripting.onSend?("/btw why is this slow?", [])
    column.composerForScripting.onSend?("make it faster", [])

    let side = RunningColumnViewController(
      sideChat: AgentSession(worktreeID: worktree.id, sideChatOf: UUID()))
    side.workspace = workspace
    side.loadViewIfNeeded()
    side.composerForScripting.onSend?("and the cache?", [])

    XCTAssertEqual(
      workspace.promptHistory(forWorktree: worktree.id).map(\.text), ["make it faster"])
  }

  /// In a side chat there is nowhere further aside to go: the question is asked where it was typed.
  func testBtwInASideChatAsksThere() {
    let session = AgentSession(worktreeID: UUID(), sideChatOf: UUID())
    var asked: [String] = []
    var started = 0
    session.onSideChatRequested = { question, _ in asked.append(question) }
    session.onNeedsStart = { started += 1 }
    session.askAside("and this one?")
    XCTAssertEqual(asked, [])
    XCTAssertEqual(started, 1)
  }

  func testASelectionIsQuotedWithRoomForTheQuestion() {
    XCTAssertEqual(
      AgentSession.sideChatDraft(quoting: "\nfirst line\n\nthird line\n"),
      "> first line\n>\n> third line\n\n")
  }

  /// Past the desktop app's cap the quote is cut, and says so.
  func testALongSelectionIsCutAtTheCap() {
    let draft = AgentSession.sideChatDraft(quoting: String(repeating: "a", count: 2000))
    XCTAssertEqual(
      draft, "> " + String(repeating: "a", count: AgentSession.sideChatQuoteLimit) + "…\n\n")
  }

  /// A selection asked about in a side chat already open joins what is being typed there, under it.
  func testAQuoteJoinsAnOpenSideChatsDraft() {
    let session = AgentSession(worktreeID: UUID(), sideChatOf: UUID())
    session.draft = "and also"
    let column = RunningColumnViewController(sideChat: session)
    column.appendToDraft("> the cache\n\n")
    XCTAssertEqual(session.draft, "and also\n\n> the cache\n\n")
    column.loadViewIfNeeded()
    column.reload()
    column.appendToDraft("> the key\n\n")
    XCTAssertEqual(session.draft, "and also\n\n> the cache\n\n> the key\n\n")
    XCTAssertEqual(column.composerForScripting.stringValue, session.draft)
  }

  /// Offered beside Copy only where there is somewhere to ask — never in a side chat's own view.
  func testASelectionOffersToBeAskedAboutAside() throws {
    _ = NSApplication.shared
    let (scrollView, textView) = makeReadingView()
    scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.setContent(Transcript.markdown("The cache is keyed by the worktree.\n"))
    textView.setSelectedRange(NSRange(location: 4, length: 5))
    let rect = try XCTUnwrap(textView.rects(for: NSRange(location: 4, length: 1)).first)
    let point = CGPoint(x: rect.midX, y: rect.midY)

    XCTAssertEqual(try XCTUnwrap(textView.menu(at: point)).items.map(\.title), ["Copy"])

    var asked: [String] = []
    textView.onAskAboutSelection = { asked.append($0) }
    let menu = try XCTUnwrap(textView.menu(at: point))
    XCTAssertEqual(menu.items.map(\.title), ["Copy", "Ask in Side Chat"])
    textView.askAboutSelection(menu.items[1])
    XCTAssertEqual(asked, ["cache"])
  }
}
