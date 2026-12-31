import XCTest

@testable import Hukan

/// An archive is kept where each engine keeps its own: Claude Code's mark beside the transcript,
/// Codex's archived threads. The notes hold only what an engine has not taken yet, which is also
/// what every archive made before this was.
final class ArchiveTests: XCTestCase {
  private var root: URL!
  private var notes: URL!

  override func setUpWithError() throws {
    let base = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-archive-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    root = base.resolvingSymlinksInPath()
    notes = root.appendingPathComponent("notes")
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: ClaudeSessionStore.directory(for: root))
    try? FileManager.default.removeItem(at: root)
  }

  private func line(_ text: String, at date: Date, extra: String = "") -> String {
    let stamp = ISO8601DateFormatter().string(from: date)
    return
      #"{"type":"user","timestamp":"\#(stamp)"\#(extra),"message":{"role":"user","content":"\#(text)"}}"#
      + "\n"
  }

  private func record(_ id: UUID, _ lines: String) throws {
    try FileManager.default.createDirectory(
      at: ClaudeSessionStore.directory(for: root), withIntermediateDirectories: true)
    try lines.write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: root), atomically: true,
      encoding: .utf8)
  }

  private func mark(_ id: UUID, _ archived: Bool, at date: Date) throws {
    let url = ClaudeSessionStore.archiveURL(id: id, worktree: root)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let stamp = ISO8601DateFormatter().string(from: date)
    try #"{"archived":\#(archived),"at":"\#(stamp)","by":"sdk"}"#.write(
      to: url, atomically: true, encoding: .utf8)
  }

  private func workspace() -> (Workspace, Worktree) {
    let repository = Repository(id: root.path)
    let tree = Worktree(url: root, branch: "main", repository: repository)
    repository.worktrees = [tree]
    let workspace = Workspace()
    workspace.notes = SessionNotesStore(directory: notes)
    workspace.transcriptExists = { _ in true }
    workspace.repositories = [repository]
    return (workspace, tree)
  }

  private func stored(_ id: UUID) -> SessionNote? {
    SessionNotesStore(directory: notes).note(for: id, inRepository: root.path)
  }

  private func filed(_ id: UUID) -> Bool? {
    ClaudeSessionStore.isArchived(id: id, worktree: root)
  }

  private func eventually(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) {
    let deadline = Date().addingTimeInterval(10)
    while !condition(), Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  // MARK: Claude Code

  func testArchivingWritesClaudeCodesMarkAndNotTheNote() throws {
    let (workspace, tree) = workspace()
    let session = AgentSession(worktreeID: tree.id, isDetached: true)
    try record(session.id, line("hello", at: Date(timeIntervalSinceNow: -60)))
    let transcript = ClaudeSessionStore.transcriptURL(id: session.id, worktree: root)
    let before = try Data(contentsOf: transcript)
    workspace.sessions = [session]

    XCTAssertNil(filed(session.id))
    XCTAssertTrue(workspace.setArchived(true, for: [session]))
    XCTAssertEqual(filed(session.id), true)
    let url = ClaudeSessionStore.archiveURL(id: session.id, worktree: root)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    XCTAssertEqual(json["archived"] as? Bool, true)
    XCTAssertNotNil(json["at"] as? String)
    XCTAssertTrue(url.path.contains(session.id.uuidString.lowercased()))
    XCTAssertEqual(try Data(contentsOf: transcript), before)
    workspace.saveNotes()
    XCTAssertNil(stored(session.id)?.pendingArchive)

    XCTAssertTrue(workspace.setArchived(false, for: [session]))
    XCTAssertEqual(filed(session.id), false)
  }

  func testOnlyAPromptTypedSinceTakesTheMarkOff() throws {
    let archived = Date(timeIntervalSinceNow: -60)
    let old = line("hello", at: archived.addingTimeInterval(-60))
    let cases: [(String, String, Bool)] = [
      ("nothing", "", true),
      ("prompt", line("go on", at: Date()), false),
      ("meta", line("go on", at: Date(), extra: #","isMeta":true"#), true),
      ("peer", line("go on", at: Date(), extra: #","origin":{"kind":"peer"}"#), true),
      ("person", line("go on", at: Date(), extra: #","origin":{"kind":"human"}"#), false),
      ("cut", line("[Request interrupted by user]", at: Date()), true),
      ("command", line("<command-name>/clear</command-name>", at: Date()), true),
      ("shell", line("<bash-input>ls</bash-input>", at: Date()), false),
      ("markup", line("<b>go</b>", at: Date(), extra: #","origin":{"kind":"human"}"#), false),
      ("record", #"{"type":"last-prompt","lastPrompt":"hello"}"# + "\n", true),
    ]
    for (name, added, expected) in cases {
      let id = UUID()
      try record(id, old + added)
      try mark(id, true, at: archived)
      XCTAssertEqual(filed(id), expected, name)
    }
  }

  func testAnArchiveKeptInTheNotesIsHandedOverOnce() throws {
    let kept = UUID()
    let answered = UUID()
    let gone = UUID()
    try record(kept, line("hello", at: Date(timeIntervalSinceNow: -60)))
    try record(answered, line("hello", at: Date(timeIntervalSinceNow: -60)))
    // Unarchived in another client since: its answer stands.
    try mark(answered, false, at: Date())
    let store = SessionNotesStore(directory: notes)
    let note = SessionNote(tags: ["A: 1"], archived: true)
    store.update([kept: note, answered: note, gone: note], inRepository: root.path)

    let (workspace, _) = workspace()
    workspace.discoverSessions()
    XCTAssertEqual(workspace.archivedSessionIDs, [kept])
    XCTAssertEqual(filed(kept), true)
    XCTAssertEqual(filed(answered), false)
    workspace.saveNotes()
    XCTAssertEqual(
      stored(kept), SessionNote(tags: ["A: 1"], instructedAt: stored(kept)?.instructedAt))
    XCTAssertNil(stored(answered)?.archived)
    XCTAssertEqual(stored(gone)?.archived, true, "not seen, so not decided about")
  }

  func testAMarkAnotherClientChangedIsReadByTheNextDiscovery() throws {
    let id = UUID()
    try record(id, line("hello", at: Date(timeIntervalSinceNow: -60)))
    let (workspace, _) = workspace()
    workspace.discoverSessions()
    XCTAssertTrue(workspace.archivedSessionIDs.isEmpty)
    try mark(id, true, at: Date())
    workspace.discoverSessions()
    XCTAssertEqual(workspace.archivedSessionIDs, [id])
    try mark(id, false, at: Date())
    workspace.discoverSessions()
    XCTAssertTrue(workspace.archivedSessionIDs.isEmpty)
  }

  func testASessionWithNoTranscriptKeepsItsArchiveInTheNote() {
    let (workspace, tree) = workspace()
    let session = AgentSession(worktreeID: tree.id)
    workspace.sessions = [session]
    XCTAssertTrue(workspace.setArchived(true, for: [session]))
    workspace.saveNotes()
    XCTAssertEqual(stored(session.id)?.pendingArchive, true)
    XCTAssertNil(filed(session.id))
    XCTAssertTrue(workspace.setArchived(false, for: [session]))
    workspace.saveNotes()
    XCTAssertNil(stored(session.id)?.pendingArchive)
  }

  func testAFailedWriteOutranksTheStaleMarkItWasToReplace() throws {
    let id = UUID()
    try record(id, line("hello", at: Date(timeIntervalSinceNow: -60)))
    try mark(id, false, at: Date(timeIntervalSinceNow: -30))
    let folder = ClaudeSessionStore.archiveURL(id: id, worktree: root).deletingLastPathComponent()
    let (first, _) = workspace()
    first.discoverSessions()
    let row = try XCTUnwrap(first.session(id: id))
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    XCTAssertTrue(first.setArchived(true, for: [row]))
    first.saveNotes()
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    XCTAssertEqual(filed(id), false)
    XCTAssertEqual(stored(id)?.pendingArchive, true)

    let (next, _) = workspace()
    next.discoverSessions()
    XCTAssertEqual(next.archivedSessionIDs, [id])
    XCTAssertEqual(filed(id), true)
    XCTAssertNil(next.session(id: id)?.pendingArchive)
  }

  func testAMarkThatCannotBeReadIsNotTakenForNone() throws {
    let id = UUID()
    let url = ClaudeSessionStore.archiveURL(id: id, worktree: root)
    try record(id, line("hello", at: Date(timeIntervalSinceNow: -60)))
    try mark(id, true, at: Date())
    let folder = url.deletingLastPathComponent().path
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
    XCTAssertNil(filed(id))
    XCTAssertFalse(ClaudeSessionStore.setArchived(false, id: id, worktree: root))
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
    XCTAssertTrue(ClaudeSessionStore.setArchived(false, id: id, worktree: root))
    XCTAssertEqual(filed(id), false)
  }

  func testAStrandedSessionsMarkIsReadAgainToo() throws {
    let gone = root.appendingPathComponent("gone")
    let id = UUID()
    let store = ClaudeSessionStore.directory(for: gone)
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: store) }
    try line("hello", at: Date(timeIntervalSinceNow: -60)).write(
      to: ClaudeSessionStore.transcriptURL(id: id, worktree: gone), atomically: true,
      encoding: .utf8)
    let (workspace, tree) = workspace()
    let session = AgentSession(id: id, worktreeID: tree.id, isDetached: true)
    session.goneWorktree = GoneWorktree(url: gone, branch: nil)
    workspace.sessions = [session]
    workspace.discoverSessions()
    XCTAssertTrue(workspace.session(id: id) === session)
    XCTAssertTrue(workspace.archivedSessionIDs.isEmpty)
    XCTAssertTrue(ClaudeSessionStore.setArchived(true, id: id, worktree: gone))
    workspace.discoverSessions()
    XCTAssertEqual(workspace.archivedSessionIDs, [id])
  }

  func testDeletingTheTranscriptTakesTheMarkAndLeavesOtherFiles() throws {
    let bare = UUID()
    let full = UUID()
    for id in [bare, full] {
      try record(id, line("hello", at: Date()))
      try mark(id, true, at: Date())
    }
    let other = ClaudeSessionStore.archiveURL(id: full, worktree: root)
      .deletingLastPathComponent().appendingPathComponent("other")
    try Data().write(to: other)
    for id in [bare, full] {
      XCTAssertTrue(ClaudeSessionStore.delete(id: id, worktree: root))
      XCTAssertNil(filed(id))
    }
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: ClaudeSessionStore.archiveURL(id: bare, worktree: root)
          .deletingLastPathComponent().path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
  }

  // MARK: Codex

  /// A reader whose threads are the files in `threads`, each holding "open" or "archived".
  private func reader() -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
      "-u", "-c",
      #"""
      import json, pathlib, sys
      root = pathlib.Path(sys.argv[1])
      threads = root / 'threads'
      held=[]
      def lines():
          for line in sys.stdin:
              yield line
              if not (root/'hold').exists():
                  while held: yield held.pop(0)
      for line in lines():
          m=json.loads(line); method=m['method']; p=m.get('params',{})
          def answer(**r): print(json.dumps(dict(id=m['id'],result=r)))
          def refuse(): print(json.dumps(dict(id=m['id'],error=dict(code=-32600,message='no rollout found'))))
          if method=='initialize': answer(codexHome=str(root/'codex'))
          elif method=='initialized': pass
          elif method=='thread/list':
              wanted='archived' if p['archived'] else 'open'
              answer(data=[dict(id=f.name,cwd=str(root),source='cli',preview=f.name,updatedAt=1900000000)
                           for f in threads.iterdir() if f.read_text()==wanted])
          elif method in ('thread/archive','thread/unarchive'):
              with open(root/'asked','a') as log: log.write(method+' '+p['threadId']+'\n')
              f=threads/p['threadId']
              # Held until the test lets it go, with lists answered meanwhile.
              if (root/'hold').exists():
                  held.append(line); continue
              was,now=('open','archived') if method=='thread/archive' else ('archived','open')
              if not f.exists() or f.read_text()!=was: refuse()
              else:
                  f.write_text(now); answer()
          elif 'id' in m: refuse()
      """#, root.path,
    ]
    return process
  }

  private func thread(_ id: String) -> String? {
    try? String(contentsOf: root.appendingPathComponent("threads/\(id)"), encoding: .utf8)
  }

  private func put(_ id: String, _ state: String) throws {
    let threads = root.appendingPathComponent("threads")
    try FileManager.default.createDirectory(at: threads, withIntermediateDirectories: true)
    try state.write(
      to: threads.appendingPathComponent(id), atomically: true, encoding: .utf8)
  }

  func testCodexKeepsItsOwnArchive() throws {
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("codex"), withIntermediateDirectories: true)
    try put("kept", "open")
    try put("already", "archived")
    try put("elsewhere", "archived")
    let (workspace, tree) = workspace()
    let status = CodexAvailability.shared.status
    CodexAvailability.shared.update(.available)
    defer { CodexAvailability.shared.update(status) }
    // Two archived by a version that kept it in the note: one Codex has open, one it does not.
    var rows: [String: AgentSession] = [:]
    for id in ["kept", "already"] {
      let row = AgentSession(worktreeID: tree.id, isDetached: true, engine: .codex)
      row.codexThread = CodexThread(id: id, cwd: root.path, path: nil, title: id)
      row.pendingArchive = true
      rows[id] = row
    }
    workspace.sessions = Array(rows.values)
    workspace.archivedSessionIDs = Set(rows.values.map(\.id))
    let process = reader()
    workspace.codexReaderProcess = { process }
    workspace.syncCodexDiscovery()
    defer { workspace.codexDiscovery = nil }

    eventually {
      thread("kept") == "archived" && rows.values.allSatisfy { $0.pendingArchive == nil }
        && workspace.sessions.count == 3
    }
    let elsewhere = try XCTUnwrap(workspace.sessions.first { $0.nativeID == "elsewhere" })
    XCTAssertEqual(workspace.archivedSessionIDs, Set(workspace.sessions.map(\.id)))
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("asked"), encoding: .utf8),
      "thread/archive kept\n", "what Codex already has is not asked for")

    // Known from the note alone, before the next list or without one.
    let row = try XCTUnwrap(rows["kept"])
    workspace.saveNotes()
    XCTAssertNil(stored(row.id)?.pendingArchive)
    XCTAssertEqual(stored(row.id)?.codex?.archived, true)
    let (restored, _) = self.workspace()
    let again = AgentSession(
      id: row.id, worktreeID: restored.worktrees[0].id, isDetached: true, engine: .codex)
    restored.applyNote(to: again, inRepository: root.path, fallback: .distantPast)
    XCTAssertTrue(restored.archivedSessionIDs.contains(row.id))
    XCTAssertNil(again.pendingArchive)

    XCTAssertTrue(workspace.setArchived(false, for: [elsewhere]))
    eventually { thread("elsewhere") == "open" && elsewhere.pendingArchive == nil }
    XCTAssertFalse(workspace.archivedSessionIDs.contains(elsewhere.id))

    // Brought back in a terminal.
    try put("kept", "open")
    workspace.syncCodexDiscovery(refresh: true)
    eventually { !workspace.archivedSessionIDs.contains(row.id) }
  }

  /// One Codex row on a running reader, archived as `state` says.
  private func codexRow(_ state: String) throws -> (Workspace, AgentSession) {
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("codex"), withIntermediateDirectories: true)
    try put("native", state)
    let status = CodexAvailability.shared.status
    CodexAvailability.shared.update(.available)
    addTeardownBlock { CodexAvailability.shared.update(status) }
    let (workspace, _) = workspace()
    let process = reader()
    workspace.codexReaderProcess = { process }
    workspace.syncCodexDiscovery()
    eventually { workspace.sessions.count == 1 }
    return (workspace, try XCTUnwrap(workspace.sessions.first))
  }

  func testUndoingAnArchiveStillBeingFiledStands() throws {
    let (workspace, row) = try codexRow("open")
    defer { workspace.codexDiscovery = nil }
    let hold = root.appendingPathComponent("hold")
    try Data().write(to: hold)
    XCTAssertTrue(workspace.setArchived(true, for: [row]))
    XCTAssertTrue(workspace.setArchived(false, for: [row]))
    // A list from before the archiving lands: still open, which is not the answer to either.
    workspace.syncCodexDiscovery(refresh: true)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    XCTAssertEqual(row.pendingArchive, false)
    try FileManager.default.removeItem(at: hold)
    workspace.syncCodexDiscovery(refresh: true)
    eventually {
      (try? String(contentsOf: root.appendingPathComponent("asked"), encoding: .utf8))?
        .hasSuffix("thread/unarchive native\n") == true && row.pendingArchive == nil
    }
    XCTAssertEqual(thread("native"), "open")
    XCTAssertTrue(workspace.archivedSessionIDs.isEmpty)
  }

  func testAnArchivedThreadWaitsForTheLastOfTwoForks() throws {
    let (workspace, row) = try codexRow("archived")
    defer { workspace.codexDiscovery = nil }
    row.previousCodexThreads = [CodexThread(id: "earlier", cwd: root.path, path: nil, title: nil)]
    XCTAssertTrue(row.canChangeCodexConversation)
    func post(ended: Bool) {
      NotificationCenter.default.post(
        name: CodexSession.forkLiftChanged,
        object: CodexSession.ForkLift(threadID: "native", lifted: ended, ended: ended))
    }
    post(ended: false)
    post(ended: false)
    try put("native", "open")
    XCTAssertFalse(row.canChangeCodexConversation, "it would leave nobody to put the thread back")
    post(ended: true)
    workspace.syncCodexDiscovery(refresh: true)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    XCTAssertEqual(thread("native"), "open")
    post(ended: true)
    eventually { thread("native") == "archived" && row.pendingArchive == nil }
    XCTAssertTrue(row.canChangeCodexConversation)
  }

  func testARowGoingBackToAnotherThreadFilesItToo() throws {
    let (workspace, row) = try codexRow("archived")
    defer { workspace.codexDiscovery = nil }
    try put("earlier", "open")
    row.previousCodexThreads = [CodexThread(id: "earlier", cwd: root.path, path: nil, title: nil)]
    row.resumePreviousConversation()
    XCTAssertEqual(row.codexThread?.id, "earlier")
    eventually { thread("earlier") == "archived" && row.pendingArchive == nil }
    XCTAssertTrue(workspace.archivedSessionIDs.contains(row.id))
  }

  /// A writer that crashes lets its lock go without a file event, which only the poll sees.
  func testAnArchiveWaitsForAnotherProcesssWriterToGo() throws {
    let (workspace, row) = try codexRow("open")
    defer { workspace.codexDiscovery = nil }
    let locks = root.appendingPathComponent("codex/thread-writer-locks")
    try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    holder.arguments = [
      "-c",
      "import sys,fcntl,time; f=open(sys.argv[1],'w'); fcntl.flock(f,fcntl.LOCK_EX); time.sleep(30)",
      locks.appendingPathComponent("native.lock").path,
    ]
    try holder.run()
    defer { if holder.isRunning { holder.terminate() } }
    eventually { row.codexWriterPresent }
    XCTAssertTrue(workspace.setArchived(true, for: [row]))
    XCTAssertEqual(row.pendingArchive, true)
    XCTAssertEqual(thread("native"), "open")
    kill(holder.processIdentifier, SIGKILL)
    eventually { thread("native") == "archived" && row.pendingArchive == nil }
  }

  /// The fork's process can go at any point, and so can the window's reader; the thread it
  /// unarchived goes back all the same.
  func testAForkStoppedHalfwayLeavesItsSourceArchived() throws {
    for readerIsUp in [true, false] { try stopAForkHalfway(readerIsUp: readerIsUp) }
  }

  private func stopAForkHalfway(readerIsUp: Bool) throws {
    let (workspace, row) = try codexRow("archived")
    defer { workspace.codexDiscovery = nil }
    XCTAssertTrue(workspace.archivedSessionIDs.contains(row.id))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
      "-u", "-c",
      #"""
      import json, pathlib, sys
      f=pathlib.Path(sys.argv[1])/'threads'/'native'
      for line in sys.stdin:
          m=json.loads(line); method=m['method']
          def answer(**r): print(json.dumps(dict(id=m['id'],result=r)))
          if method=='initialize': answer(codexHome='/tmp')
          elif method=='account/read': answer(account=dict(type='apiKey'),requiresOpenaiAuth=False)
          elif method=='thread/fork' and f.read_text()=='archived':
              print(json.dumps(dict(id=m['id'],error=dict(code=-32600,message='is archived'))))
          elif method=='thread/unarchive': f.write_text('open')
      """#, root.path,
    ]
    if !readerIsUp { workspace.codexDiscovery = nil }
    let session = CodexSession(directory: root, process: process)
    try session.start(
      resume: nil, fork: CodexSession.Fork(threadID: "native", through: nil, before: nil))
    eventually { thread("native") == "open" }
    XCTAssertEqual(row.pendingArchive, true, "in the note before anything can go wrong")
    session.terminate()
    if !readerIsUp {
      eventually { row.codexForkLifts == 0 }
      XCTAssertEqual(thread("native"), "open")
      let next = reader()
      workspace.codexReaderProcess = { next }
      workspace.syncCodexDiscovery()
    }
    eventually { thread("native") == "archived" && row.pendingArchive == nil }
    XCTAssertTrue(workspace.archivedSessionIDs.contains(row.id))
  }

  /// Codex resumes no archived thread, so a start that finds one unarchives it first; a fork says
  /// so before and after, for the reader to put the thread back.
  func testAStartLiftsTheArchiveCodexRefusesOver() throws {
    var lifts: [String] = []
    let observer = NotificationCenter.default.addObserver(
      forName: CodexSession.forkLiftChanged, object: nil, queue: nil
    ) {
      if let lift = $0.object as? CodexSession.ForkLift {
        lifts.append("\(lift.threadID) \(lift.lifted) \(lift.ended)")
      }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    for fork in [false, true] {
      try put("native", "archived")
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
      process.arguments = [
        "-u", "-c",
        #"""
        import json, pathlib, sys
        f=pathlib.Path(sys.argv[1])/'threads'/'native'
        for line in sys.stdin:
            m=json.loads(line); method=m['method']; p=m.get('params',{})
            def answer(**r): print(json.dumps(dict(id=m['id'],result=r)))
            def refuse(): print(json.dumps(dict(id=m['id'],error=dict(code=-32600,message='is archived'))))
            if method=='initialize': answer(codexHome='/tmp')
            elif method=='account/read': answer(account=dict(type='apiKey'),requiresOpenaiAuth=False)
            elif method in ('thread/resume','thread/fork'):
                if f.read_text()=='archived': refuse()
                else: answer(thread=dict(id='native' if method=='thread/resume' else 'branch'),model='m')
            elif method=='thread/unarchive': f.write_text('open'); answer(thread={})
            elif 'id' in m: refuse()
        """#, root.path,
      ]
      let session = CodexSession(directory: root, process: process)
      var ready: String?
      session.onReady = { thread, _ in ready = thread.id }
      session.onFailure = { XCTFail($0) }
      let saved = CodexThread(id: "native", cwd: root.path, path: nil, title: nil)
      try session.start(
        resume: fork ? nil : saved,
        fork: fork ? CodexSession.Fork(threadID: "native", through: nil, before: nil) : nil)
      eventually { ready == (fork ? "branch" : "native") }
      XCTAssertEqual(lifts, fork ? ["native false false", "native true true"] : [])
      session.terminate()
    }
  }
}
