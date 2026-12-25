import AppKit
import XCTest

@testable import Hukan

/// ⌘F in the conversation, which reads folded tool calls without opening them, and the rail's
/// half of the same question: those calls are part of the transcript, not machinery under it.
final class TranscriptFindTests: XCTestCase {
  override class func setUp() {
    super.setUp()
    _ = NSApplication.shared
  }

  /// A command long enough that the folded line's 90-character summary cannot hold it, and whose
  /// tail is what a search has to be able to reach.
  private static let command =
    "git worktree add ../feature-x -b feature/a-branch-name-long-enough-to-be-clipped origin/main"
  private static let tail = "origin/main"

  // MARK: The fold is not a filter

  private func call(_ command: String, id: String, result: String) -> NSAttributedString {
    Transcript.toolUse(
      name: "Bash", input: ["command": command], id: id, result: ToolResult(text: result))
  }

  private func openCalls(_ view: ReadingView) -> [Bool] { view.toolCalls().map(\.isOpen) }

  private func shown(_ view: ReadingView) -> String {
    view.text(in: view.selectedRange) as String
  }

  func testSearchingOpensNothingButTheCallItStandsOn() {
    let (_, view) = makeReadingView()
    view.setContent(NSAttributedString(string: "needle in prose\n"))
    view.append(call("echo one", id: "a", result: "a needle\nand a NEEDLE"))
    view.append(call("echo two", id: "b", result: "nothing here"))
    view.append(call("echo needle", id: "c", result: "done"))

    view.find.search("needle", moving: false)
    XCTAssertEqual(view.find.matches.count, 4, "prose, a result twice, an argument once")
    XCTAssertEqual(openCalls(view), [false, false, false], "counting opens nothing")

    view.find.search("needle", moving: true)
    XCTAssertEqual(view.find.index, 0)
    XCTAssertEqual(openCalls(view), [false, false, false], "nor does a match in prose")

    view.find.step(by: 1)
    XCTAssertEqual(view.find.index, 1)
    XCTAssertEqual(openCalls(view), [true, false, false])
    XCTAssertEqual(shown(view), "needle")
    view.find.step(by: 1)
    XCTAssertEqual(view.find.index, 2)
    XCTAssertEqual(shown(view), "NEEDLE", "the second match of the same call, still open")
    XCTAssertEqual(openCalls(view), [true, false, false])

    view.find.step(by: 1)
    XCTAssertEqual(view.find.index, 3)
    XCTAssertEqual(openCalls(view), [false, false, true], "the call left behind folds again")
    XCTAssertEqual(shown(view), "needle")
    XCTAssertEqual(view.find.matches.count, 4, "the count is the same whatever is open")

    view.find.step(by: 1)
    XCTAssertEqual(view.find.index, 0, "and round to the first")
    XCTAssertEqual(openCalls(view), [false, false, false])
    view.find.step(by: -1)
    XCTAssertEqual(view.find.index, 3, "and back")

    view.find.end()
    XCTAssertEqual(openCalls(view), [false, false, true], "what was found is left in view")
  }

  func testACallTheReaderOpenedStaysOpen() {
    let (_, view) = makeReadingView()
    view.setContent(call("echo one", id: "a", result: "needle"))
    view.append(call("echo two", id: "b", result: "needle"))
    view.toggleFold(at: view.toolCalls()[0].range.location)

    view.find.search("needle", moving: true)
    view.find.step(by: 1)
    view.find.step(by: 1)
    XCTAssertEqual(view.find.index, 0)
    XCTAssertEqual(openCalls(view), [true, false])
  }

  func testTheCaptionsOfAnOpenedCallAreNotMatches() {
    let (_, view) = makeReadingView()
    view.setContent(call("echo one", id: "a", result: "the result"))
    view.find.search("result", moving: true)
    XCTAssertEqual(view.find.matches.count, 1)
    XCTAssertEqual(
      (view.text(in: NSRange(location: 0, length: NSMaxRange(view.selectedRange))) as String)
        .suffix(10), "the result")
  }

  func testTheFindGoesOnFromItsMatchWhenTheConversationGrows() {
    let (_, view) = makeReadingView()
    view.setContent(NSAttributedString(string: "needle one\nneedle two\n"))
    view.find.search("needle", moving: true)
    view.prepend(NSAttributedString(string: "an earlier needle\n"))
    view.append(NSAttributedString(string: "needle three\n"))
    view.find.step(by: 1)
    XCTAssertEqual(view.find.matches.count, 4)
    XCTAssertEqual(view.find.index, 2, "the one after the match it stood on")
  }

  func testASubagentsConversationIsSearchedOnceRead() {
    let (_, view) = makeReadingView()
    let child = NSAttributedString(string: "the subagent saw a needle\n")
    view.setContent(
      Transcript.toolUse(
        name: "Agent", input: ["prompt": "look"], subagent: { child }, id: "a",
        result: ToolResult(text: "a needle in the report, which is not drawn")))
    view.find.search("subagent saw", moving: false)
    XCTAssertEqual(view.find.matches.count, 0)
    XCTAssertEqual(view.find.unreadSubagents(), ["a"])
    view.find.setSubagents(["a": "the sub"], returned: [])
    XCTAssertEqual(view.find.unreadSubagents(), ["a"], "read before the call returned")
    view.find.setSubagents(["a": child.string], returned: view.find.returnedSubagents())
    XCTAssertEqual(view.find.unreadSubagents(), [])
    view.find.search("needle", moving: true)
    XCTAssertEqual(view.find.matches.count, 1)
    XCTAssertEqual(shown(view), "needle")
  }

  /// The gesture the app makes: ⌘F on a conversation whose tool calls are folded opens the bar
  /// and leaves them folded, and a term only a fold holds is found.
  @MainActor
  func testFindOpensTheBarAndLeavesTheFoldsShut() throws {
    let workspace = Workspace()
    let repo = Repository(id: "/repo/hukan")
    let main = Worktree(url: URL(fileURLWithPath: "/repo/hukan"), branch: "main", repository: repo)
    repo.worktrees = [main]
    workspace.repositories = [repo]
    let session = AgentSession(worktreeID: main.id)
    session.transcript.append(Transcript.toolUse(name: "Bash", input: ["command": Self.command]))
    workspace.sessions = [session]
    workspace.selectedWorktreeID = main.id
    workspace.selectedSessionID = session.id

    let column = RunningColumnViewController()
    column.findPasteboard = NSPasteboard.withUniqueName()
    column.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = column.view
    column.reload()
    window.contentView?.layoutSubtreeIfNeeded()

    let item = NSMenuItem()
    item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
    column.performFind(item)
    window.contentView?.layoutSubtreeIfNeeded()

    XCTAssertFalse(column.findBar.isHidden, "⌘F shows the bar")
    XCTAssertFalse(session.transcript.string.contains(Self.tail), "and opens nothing")

    column.findBar.term = Self.tail
    column.findBar.onSearch?(Self.tail)
    XCTAssertEqual(column.findBar.status, "1 of 1")
    XCTAssertTrue(
      session.transcript.string.contains(Self.tail),
      "the call holding the match opens, in the session's own copy as well as the view's")

    column.findBar.onDone?()
    window.contentView?.layoutSubtreeIfNeeded()
    XCTAssertTrue(column.findBar.isHidden)
    XCTAssertEqual(column.findBar.frame.height, 0, "and the transcript has its room back")
  }

  /// History the view was holding back is brought in, and what was typed meanwhile is gone to.
  @MainActor
  func testFindReachesTheHistoryNotYetRendered() throws {
    let workspace = RailPreviewTests.sampleWorkspace()
    let session = workspace.sessions[0]
    session.transcript.append(NSAttributedString(string: "the latest line\n"))
    session.pendingPrefix = [HistoryRecord(kind: .assistantText("an early needle"), stamp: nil)]
    workspace.selectedWorktreeID = session.worktreeID
    workspace.selectedSessionID = session.id
    let column = RunningColumnViewController()
    column.findPasteboard = NSPasteboard.withUniqueName()
    column.workspace = workspace
    column.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    column.reload()
    column.performFind(nil)
    column.findBar.term = "needle"
    column.findBar.onSearch?("needle")
    let deadline = Date(timeIntervalSinceNow: 5)
    while column.findBar.status != "1 of 1", Date() < deadline {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    XCTAssertEqual(column.findBar.status, "1 of 1")
  }

  /// A column on one session, with a find pasteboard of its own holding `shared`.
  @MainActor
  private func makeColumn(sharing shared: String? = nil, prefix: [HistoryRecord] = [])
    -> (RunningColumnViewController, AgentSession)
  {
    let workspace = RailPreviewTests.sampleWorkspace()
    let session = workspace.sessions[0]
    session.transcript.append(NSAttributedString(string: "the latest line\n"))
    session.pendingPrefix = prefix
    workspace.selectedWorktreeID = session.worktreeID
    workspace.selectedSessionID = session.id
    let column = RunningColumnViewController()
    column.findPasteboard = NSPasteboard.withUniqueName()
    if let shared { column.findPasteboard.setString(shared, forType: .string) }
    column.workspace = workspace
    column.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    column.reload()
    return (column, session)
  }

  @MainActor
  private func waitForStatus(_ status: String, of column: RunningColumnViewController) {
    let deadline = Date(timeIntervalSinceNow: 5)
    while column.findBar.status != status, Date() < deadline {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    XCTAssertEqual(column.findBar.status, status)
  }

  /// Find Next or Previous with a term only unrendered history holds: the step is made when the
  /// history lands, in the direction it was asked for.
  @MainActor
  func testAStepAskedForBeforeTheHistoryLandsIsMadeWhenItDoes() {
    for (action, status) in [
      (NSFindPanelAction.next, "1 of 2"), (NSFindPanelAction.previous, "2 of 2"),
    ] {
      let (column, _) = makeColumn(
        sharing: "needle",
        prefix: [HistoryRecord(kind: .assistantText("a needle, another needle"), stamp: nil)])
      let item = NSMenuItem()
      item.tag = Int(action.rawValue)
      column.performFind(item)
      waitForStatus(status, of: column)
    }
  }

  /// What the agent says while the bar is up is counted, a folded call's result included, and
  /// does not take the reader to it.
  @MainActor
  func testWhatArrivesUnderTheFindIsCounted() {
    let (column, session) = makeColumn()
    column.performFind(nil)
    column.findBar.term = "needle"
    column.findBar.onSearch?("needle")
    XCTAssertEqual(column.findBar.status, "not found")

    let said = NSAttributedString(string: "a needle\n")
    session.transcript.append(said)
    session.onAppend?(said)
    waitForStatus("1 found", of: column)

    let earlier = NSAttributedString(string: "nothing of the kind\n")
    session.transcript.insert(earlier, at: 0)
    session.onPrepend?(earlier)
    XCTAssertEqual(column.findBar.status, "1 found", "history without it moves nobody to the reply")

    let call = Transcript.toolUse(name: "Bash", input: ["command": "echo"], id: "a")
    session.transcript.append(call)
    session.onAppend?(call)
    XCTAssertNil(
      Transcript.settingResult(
        ToolResult(text: "needle"), toToolUse: "a", in: session.transcript))
    session.onFoldedResult?()
    waitForStatus("2 found", of: column)
  }

  /// History that lands before a reply was counted, and does not hold the term, is not what takes
  /// the reader to the reply; history that does hold it still is.
  @MainActor
  func testAReplyNotYetCountedDoesNotMakeTheAwaitedMove() {
    for (earlier, status) in [("nothing\n", "1 found"), ("an early needle\n", "1 of 2")] {
      let (column, session) = makeColumn(
        prefix: [HistoryRecord(kind: .assistantText(earlier), stamp: nil)])
      column.performFind(nil)
      column.findBar.term = "needle"
      column.findBar.onSearch?("needle")
      let said = NSAttributedString(string: "a needle\n")
      session.transcript.append(said)
      session.onAppend?(said)
      waitForStatus(status, of: column)
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
      XCTAssertEqual(column.findBar.status, status)
    }
  }

  @MainActor
  func testATypedTermIsStillThereWhenTheBarOpensAgain() {
    let (column, _) = makeColumn(sharing: "old")
    column.performFind(nil)
    XCTAssertEqual(column.findBar.term, "old")
    column.findBar.term = "new"
    column.findBar.onSearch?("new")
    column.findBar.onDone?()
    column.performFind(nil)
    XCTAssertEqual(column.findBar.term, "new")
  }

  private func findScrollView(in view: NSView) -> NSScrollView? {
    if let scrollView = view as? NSScrollView, scrollView.documentView is ReadingView {
      return scrollView
    }
    for subview in view.subviews {
      if let found = findScrollView(in: subview) { return found }
    }
    return nil
  }

  private func findBar(in view: NSView) -> TranscriptFindBar? {
    if let bar = view as? TranscriptFindBar { return bar }
    for subview in view.subviews {
      if let found = findBar(in: subview) { return found }
    }
    return nil
  }

  /// The routing itself: ⌘F is one item, and where it lands is where the focus is. With the
  /// transcript focused it must reach the conversation even though the desk is what the key used
  /// to be wired to unconditionally.
  @MainActor
  func testTheFocusDecidesWhichColumnFindMeans() throws {
    let workspace = RailPreviewTests.sampleWorkspace()
    workspace.selectedWorktreeID = workspace.sessions[0].worktreeID
    workspace.selectedSessionID = workspace.sessions[0].id
    workspace.sessions[0].transcript.append(
      Transcript.toolUse(name: "Bash", input: ["command": Self.command]))

    let controller = WorkspaceWindowController(workspace: workspace)
    let window = try XCTUnwrap(controller.window)
    window.setFrame(NSRect(x: 0, y: -4000, width: 1200, height: 700), display: true)
    window.makeKeyAndOrderFront(nil)
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
    controller.arrangeColumnsIfNeeded()
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
    defer { window.close() }

    let scrollView = try XCTUnwrap(findScrollView(in: try XCTUnwrap(window.contentView)))
    let textView = try XCTUnwrap(scrollView.documentView as? ReadingView)
    window.makeFirstResponder(textView)

    let item = NSMenuItem()
    item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
    XCTAssertTrue(controller.validateMenuItem(item), "the key is live over a conversation")
    controller.find(item)
    window.contentView?.layoutSubtreeIfNeeded()

    let field = try XCTUnwrap(findBar(in: try XCTUnwrap(window.contentView))?.field)
    XCTAssertNotNil(field.currentEditor(), "⌘F with the transcript focused finds in the transcript")
  }

  // MARK: The rail's half of the same question

  /// What decides whether a session matches at all. A tool call is on screen, so it counts — and
  /// it counts in full, because the 90 characters the folded line shows are a reading
  /// convenience and the search must not inherit them as a limit.
  func testTheRailsGateReadsToolCallsInFull() throws {
    let worktree = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-find-\(UUID().uuidString)")
    let id = UUID()
    let directory = ClaudeSessionStore.directory(for: worktree)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

    let lines = [
      #"{"type":"user","uuid":"a","message":{"role":"user","content":"cut me a branch"}}"#,
      """
      {"type":"assistant","parentUuid":"a","uuid":"b","message":{"role":"assistant",\
      "content":[{"type":"text","text":"Making the worktree."},\
      {"type":"tool_use","name":"Bash","input":{"command":"\(Self.command)"}}]}}
      """,
    ]
    try lines.joined(separator: "\n").write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: worktree), atomically: true,
      encoding: .utf8)

    let records = try XCTUnwrap(ClaudeSessionStore.history(id: id, worktree: worktree)?.records)
    let gate = SessionRailViewController.gateText(records)

    XCTAssertTrue(gate.contains("cut me a branch"), "what the person typed")
    XCTAssertTrue(gate.contains("making the worktree"), "what the agent answered")
    XCTAssertTrue(gate.contains("bash"), "the tool's name, which is on the line")
    XCTAssertTrue(gate.contains(Self.tail), "and its argument past the summary's cut")
    XCTAssertFalse(
      Transcript.render(records).string.contains(Self.tail),
      "which the rendered transcript alone could never have answered for")
  }
}

/// ⏎ on the rail's field is the expensive gesture, and it has to look like it happened. The rail
/// used to keep the title filter's rows up for the whole scan — the answer to the other question,
/// with the note that would have said so suppressed, because that note only ever drew over an
/// empty rail.
final class RailSearchFeedbackTests: XCTestCase {
  override class func setUp() {
    super.setUp()
    _ = NSApplication.shared
  }

  @MainActor
  func testReturnEmptiesTheRailAndSaysNothingUntilItHasAnAnswer() throws {
    let rail = SessionRailViewController()
    rail.workspace = RailPreviewTests.sampleWorkspace()
    rail.loadViewIfNeeded()
    rail.reload()

    // Typing narrows by title, in memory — the rows that survive are what the scan replaces.
    let field = rail.filterSearchField
    field.stringValue = "session"
    rail.controlTextDidChange(
      Notification(name: NSControl.textDidChangeNotification, object: field))
    XCTAssertFalse(rail.filteredSessionIDs.isEmpty, "the title filter has something to show")

    let label = try XCTUnwrap(note(in: rail.view))
    _ = rail.control(
      field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))

    XCTAssertTrue(rail.filteredSessionIDs.isEmpty, "⏎ clears the rail, so the gesture takes")
    XCTAssertTrue(
      label.isHidden,
      "and says nothing at all until the note fires — an emptied rail is not 'no matches' yet")

    // These sessions have no transcripts on disk, so the scan answers from the titles alone, and
    // quickly. The rows come back when it does.
    settle()
    XCTAssertFalse(rail.filteredSessionIDs.isEmpty, "the answer refills the rail")
    XCTAssertTrue(label.isHidden, "and nothing is said over rows there are")

    // A query nothing answers to is where the note belongs, and only once the scan is in.
    field.stringValue = "zzzz-no-session-says-this"
    rail.controlTextDidChange(
      Notification(name: NSControl.textDidChangeNotification, object: field))
    _ = rail.control(
      field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
    settle()

    XCTAssertTrue(rail.filteredSessionIDs.isEmpty, "nothing matched")
    XCTAssertFalse(label.isHidden, "so the rail says why it is empty")
    XCTAssertEqual(label.stringValue, "No matching sessions")
  }

  /// Let the scan land and the reload that follows it run.
  private func settle() {
    let landed = expectation(description: "the scan answers")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { landed.fulfill() }
    wait(for: [landed], timeout: 3)
  }

  /// The rail's own note, which is the label that is centred over its list.
  private func note(in view: NSView) -> NSTextField? {
    if let label = view as? NSTextField, label.alignment == .center, !label.isEditable,
      label.font?.pointSize == 12
    {
      return label
    }
    for subview in view.subviews {
      if let found = note(in: subview) { return found }
    }
    return nil
  }
}
