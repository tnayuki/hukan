import AppKit
import XCTest

@testable import Hukan

final class CodexTests: XCTestCase {
  private var directory: URL!
  private var status: CodexAvailability.Status!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    status = CodexAvailability.shared.status
    CodexAvailability.shared.update(.missing)
  }

  override func tearDownWithError() throws {
    CodexAvailability.shared.update(status)
    try FileManager.default.removeItem(at: directory)
  }

  private func workspace() -> (Workspace, Worktree) {
    let workspace = Workspace()
    let repository = Repository(id: directory.path)
    let tree = Worktree(url: directory, branch: nil, repository: repository)
    repository.worktrees = [tree]
    workspace.repositories = [repository]
    workspace.selectedWorktreeID = tree.id
    workspace.notes = SessionNotesStore(directory: directory.appendingPathComponent("notes"))
    workspace.transcriptExists = { _ in false }
    return (workspace, tree)
  }

  @MainActor
  func testMissingCodexNeverCreatesARowOrScratchOrStartsClaude() throws {
    let (workspace, tree) = workspace()
    let controller = WorkspaceWindowController(workspace: workspace)
    defer { controller.window?.close() }
    let scratch = Set(Scratch.directories())
    let session = AgentSession(worktreeID: tree.id)
    XCTAssertEqual(session.engine, .claude)
    workspace.sessions = [session]
    let file = try XCTUnwrap(
      AppDelegate.makeMainMenu().items.compactMap(\.submenu).first { $0.title == "File" })
    let item = try XCTUnwrap(file.item(withTitle: "New Codex Session"))
    let scratchItem = try XCTUnwrap(file.item(withTitle: "New Codex Scratch Session"))
    let rail = SessionRailViewController()
    for state in [CodexAvailability.Status.checking, .missing, .timedOut, .unsupported] {
      CodexAvailability.shared.update(state)
      XCTAssertFalse(controller.validateMenuItem(item))
      XCTAssertFalse(controller.validateMenuItem(scratchItem))
      XCTAssertFalse(rail.codexSessionItem("Codex", target: tree.id).isEnabled)
      XCTAssertFalse(rail.codexSessionItem("Codex", target: Scratch.railID).isEnabled)
      XCTAssertNotNil(item.toolTip)
      XCTAssertNil(controller.makeSession(in: tree, engine: .codex))
      controller.newCodexSession(nil)
      controller.newCodexScratchSession(nil)
      XCTAssertNil(
        controller.stage(SessionExchange(source: session.id, destination: nil, excerpt: "one")))
      let codex = AgentSession(worktreeID: tree.id, engine: .codex)
      XCTAssertNil(controller.forkSession(codex, at: "turn", keeping: 0))
      codex.start(at: directory)
      XCTAssertFalse(codex.hasLiveEngine)
      XCTAssertFalse(codex.canRollBack)
      guard case .error = ExternalMCP.send("test", to: codex, from: nil, reattaching: nil) else {
        return XCTFail("send reported success on a missing CLI")
      }
    }
    XCTAssertEqual(workspace.sessions.map(\.id), [session.id])
    XCTAssertEqual(Set(Scratch.directories()), scratch)
    CodexAvailability.shared.update(.available)
    XCTAssertTrue(controller.validateMenuItem(item))
    XCTAssertTrue(controller.validateMenuItem(scratchItem))
    XCTAssertTrue(rail.codexSessionItem("Codex", target: tree.id).isEnabled)
    XCTAssertNil(item.toolTip)
  }

  func testProbeSeparatesAMissingCommandFromAnUnsupportedServer() {
    func probe(_ script: String) -> CodexAvailability.Status {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", script]
      return CodexAvailability.probe(process, timeout: 0.5)
    }
    XCTAssertEqual(probe("exit 127"), .missing)
    XCTAssertEqual(probe("exit 2"), .unsupported)
    XCTAssertEqual(probe("exit 0"), .available)
    XCTAssertEqual(probe("exec /bin/sleep 10"), .timedOut)
    let process = Process()
    CodexAvailability.configure(process, in: directory, probe: true)
    XCTAssertTrue(process.arguments?.last?.hasSuffix("exec codex app-server --help") == true)
    XCTAssertEqual(process.currentDirectoryURL?.path, directory.path)
  }

  func testDiscoveryKeepsThreadAndScratchWithoutCLI() throws {
    let (first, tree) = workspace()
    let session = AgentSession(worktreeID: tree.id, engine: .codex)
    session.codexThread = CodexThread(id: "native", cwd: tree.url.path, path: nil, title: "one")
    session.model = "example-model"
    session.codexSandbox = .readOnly
    session.setTags(["review"])
    first.sessions = [session]
    first.saveNotes()
    let (restored, newTree) = workspace()
    restored.notes.prune(repository: directory.path, keeping: [], exists: { _ in false })
    restored.discoverSessions()
    let found = try XCTUnwrap(restored.session(id: session.id))
    XCTAssertEqual(found.engine, .codex)
    XCTAssertEqual(found.codexThread, session.codexThread)
    XCTAssertEqual(found.nativeID, "native")
    XCTAssertEqual(found.worktreeID, newTree.id)
    XCTAssertEqual(found.title, "one")
    XCTAssertEqual(found.tags, ["review"])
    XCTAssertEqual(found.model, "example-model")
    XCTAssertEqual(found.codexSandbox, .readOnly)
    XCTAssertFalse(found.canStart)
    restored.discoverSessions()
    XCTAssertTrue(restored.sessions.first === found)
    XCTAssertEqual(restored.sessions.count, 1)

    let scratch = try Scratch.make()
    defer {
      SessionNotesStore.shared.remove(session.id, inRepository: scratch.path)
      Scratch.remove(scratch)
    }
    SessionNotesStore.shared.update(
      [session.id: first.note(for: session)], inRepository: scratch.path)
    XCTAssertTrue(Scratch.hasTranscripts(scratch))
  }

  @MainActor
  func testClearRetainsTheOriginalThreadAcrossAnEmptyRestart() throws {
    let (first, tree) = workspace()
    let session = AgentSession(worktreeID: tree.id, engine: .codex)
    let native = CodexThread(id: "old", cwd: tree.url.path, path: nil, title: "one")
    session.codexThread = native
    session.title = "one"
    session.codexSandbox = .readOnly
    session.setTags(["review"])
    session.note("before")
    first.sessions = [session]
    session.codexWriterPresent = true
    session.clearCodexConversation()
    XCTAssertEqual(session.nativeID, native.id)
    session.codexWriterPresent = false
    session.clearCodexConversation()
    XCTAssertNil(session.nativeID)
    XCTAssertTrue(session.canResumePreviousConversation)
    XCTAssertEqual(session.transcript.length, 0)
    XCTAssertEqual(session.previousCodexThreads, [native])
    first.saveNotes()
    first.discardUnstartedCodex(session)
    XCTAssertTrue(first.sessions.first === session)
    let (restored, _) = workspace()
    restored.discoverSessions()
    let row = try XCTUnwrap(restored.session(id: session.id))
    XCTAssertNil(row.codexThread)
    XCTAssertTrue(row.canResumePreviousConversation)
    XCTAssertEqual(row.codexSandbox, .readOnly)
    XCTAssertEqual(row.tags, ["review"])
    XCTAssertFalse(
      restored.mergeCodexThreads([
        .init(thread: native, updated: Date(), instructed: nil, hasName: true)
      ]))
    XCTAssertEqual(restored.sessions.count, 1)
    let second = CodexThread(id: "second", cwd: directory.path, path: nil)
    row.codexThread = second
    row.draft = "kept"
    XCTAssertTrue(restored.previousConversationIsFree(for: row))
    row.resumePreviousConversation()
    XCTAssertEqual(row.codexThread, native)
    XCTAssertEqual(row.previousCodexThreads, [second])
    XCTAssertEqual(row.draft, "kept")
    XCTAssertEqual(row.title, "one")
    row.resumePreviousConversation()
    XCTAssertEqual(row.codexThread, second)
    XCTAssertEqual(row.previousCodexThreads, [native])
  }

  @MainActor
  func testMissingWorktreeKeepsTheOriginalReferenceAndAUsableReaderDirectory() throws {
    let (first, tree) = workspace()
    let old = directory.appendingPathComponent("gone")
    let row = UUID()
    let thread = CodexThread(id: "native", cwd: old.path)
    first.notes.update(
      [row: SessionNote(codex: .init(directory: old.path, thread: thread))],
      inRepository: tree.repositoryID)
    let (restored, main) = workspace()
    restored.discoverSessions()
    let session = try XCTUnwrap(restored.session(id: row))
    XCTAssertEqual(session.engine, .codex)
    XCTAssertEqual(session.worktreeID, main.id)
    XCTAssertEqual(restored.historyDirectory(of: session)?.path, main.url.path)
    XCTAssertEqual(restored.note(for: session).codex?.directory, old.path)
    XCTAssertEqual(session.nativeID, "native")
    XCTAssertTrue(SessionRailViewController.searchLabel(of: session).contains("codex"))
  }

  @MainActor
  func testRailShowsEachAgentIconBesideTheOriginalTitleAndSearchesByName() throws {
    let (workspace, tree) = workspace()
    let title = String(repeating: "Review the changes ", count: 8)
    workspace.sessions = SessionEngine.allCases.map { engine in
      let session = AgentSession(worktreeID: tree.id, engine: engine)
      session.title = title
      session.lastInstructedAt = Date(timeIntervalSinceNow: -120)
      return session
    }
    let rail = SessionRailViewController()
    rail.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 280, height: 400), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = rail
    defer { window.close() }
    rail.reload()
    let outline = rail.outlineViewForTesting
    func icons(_ view: NSView) -> [RailAgentIcon] {
      if let icon = view as? RailAgentIcon { return [icon] }
      return view.subviews.flatMap(icons)
    }
    func checkRows() throws -> [String] {
      rail.view.layoutSubtreeIfNeeded()
      var agents: [String] = []
      for row in 0..<outline.numberOfRows {
        let node = try XCTUnwrap(outline.item(atRow: row) as? RailNode)
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: true))
        let found = icons(cell)
        guard let session = node.session, !node.isHit else {
          XCTAssertTrue(found.isEmpty)
          continue
        }
        XCTAssertEqual(node.title, title)
        XCTAssertEqual(found.count, 1)
        let icon = try XCTUnwrap(found.first)
        let image = try XCTUnwrap(icon.image)
        XCTAssertTrue(image === NSImage(named: "rail-\(session.engine.rawValue)"))
        XCTAssertFalse(image.isTemplate)
        let label = "\(session.engine.name) · \(session.dot.label)"
        XCTAssertEqual(icon.accessibilityLabel(), label)
        XCTAssertEqual(icon.toolTip, label)
        let signal = try XCTUnwrap(icon.subviews.first as? NSImageView)
        XCTAssertEqual(signal.image?.accessibilityDescription, session.dot.label)
        XCTAssertEqual(signal.contentTintColor, session.dot.tint)
        XCTAssertEqual(icon.frame.size, RailAgentIcon.size)
        agents.append(session.engine.rawValue)
      }
      return agents.sorted()
    }
    XCTAssertEqual(try checkRows(), ["claude", "codex"])
    for query in ["Claude", "Codex"] {
      rail.applyScriptedSearch(query)
      XCTAssertEqual(try checkRows(), [query.lowercased()])
    }
  }

  @MainActor
  func testRoundTripStagesOnlyTheExcerptInTheOriginalComposers() throws {
    CodexAvailability.shared.update(.available)
    let (workspace, tree) = workspace()
    let claude = AgentSession(worktreeID: tree.id)
    let codex = AgentSession(worktreeID: tree.id, engine: .codex)
    claude.draft = "prior draft"
    codex.draft = "review"
    claude.note("private context")
    workspace.sessions = [claude, codex]
    workspace.selectedSessionID = claude.id
    let controller = WorkspaceWindowController(workspace: workspace)
    defer { controller.window?.close() }
    controller.reload()
    let forward = SessionExchange(source: claude.id, destination: codex.id, excerpt: "a\nb")
    controller.running.composerForScripting.attach(["/test/claude-only.txt"])
    XCTAssertTrue(controller.stage(forward) === codex)
    XCTAssertTrue(controller.running.composerForScripting.attachments.isEmpty)
    XCTAssertTrue(codex.draft.hasPrefix("review\n\n"))
    XCTAssertTrue(codex.draft.contains("> a\n> b"))
    XCTAssertTrue(codex.draft.contains("Claude Code"))
    XCTAssertFalse(codex.draft.contains("private context"))
    let back = SessionExchange(source: codex.id, destination: claude.id, excerpt: "findings")
    XCTAssertTrue(controller.stage(back) === claude)
    XCTAssertEqual(
      controller.running.composerForScripting.attachments.map(\.path), ["/test/claude-only.txt"])
    XCTAssertTrue(claude.draft.hasPrefix("prior draft\n\n"))
    XCTAssertTrue(claude.draft.contains("Codex"))
    XCTAssertTrue(claude.draft.contains("> findings"))
    XCTAssertFalse(claude.draft.contains("> a"))
    XCTAssertEqual(workspace.sessions.count, 2)
    XCTAssertFalse(claude.hasSent || codex.hasSent || claude.hasLiveEngine || codex.hasLiveEngine)
    codex.worktreeID = UUID()
    XCTAssertNil(controller.stage(forward))
  }

  func testHistoryAnchorsOnlyTheFirstInputOfATurnAndCountsSuccessfulPatches() throws {
    let user: [String: Any] = [
      "type": "userMessage", "id": "one", "content": [["type": "text", "text": "hello"]],
    ]
    let history = CodexHistory.snapshot(turns: [
      [
        "id": "t1", "status": "completed",
        "items": [user, ["type": "agentMessage", "text": "ok"]],
      ],
      [
        "id": "t2", "status": "completed",
        "items": [user, user, ["type": "plan", "text": "plan"]],
      ],
    ])
    XCTAssertEqual(history.records.map(\.forkAnchor), [nil, nil, "t1", nil, nil])
    XCTAssertEqual(history.lastAnswer, "ok")
    XCTAssertEqual(history.lastTurn, "t2")
    var patch: [String: Any] = [
      "type": "fileChange", "status": "completed",
      "changes": [["path": "test.swift", "diff": "--- a\n+++ b\n@@...\n-a\n+b\n+c"]],
    ]
    XCTAssertEqual(CodexHistory.record(patch)?.changes, LineChanges(added: 2, removed: 1))
    patch["status"] = "declined"
    XCTAssertNil(CodexHistory.record(patch)?.changes)
  }
}

extension CodexTests {
  /// A real child over the same pipes, with deterministic replies. It deliberately reuses a
  /// client request number as a server id and sends the two decisions before either is answered.
  private func fixture(_ scenario: String = "start") -> Process {
    let script = #"""
      import sys, json
      scenario = sys.argv[1]
      def emit(m):
          print(json.dumps(m), flush=True)
      def notify(method, **fields):
          emit(dict(method=method, params=dict(threadId='native', **fields)))
      def decision(id, method, **fields):
          emit(dict(id=id, method=method, params=dict(threadId='native', turnId='turn1', **fields)))
      def answer(result):
          emit(dict(id=m['id'],result=result))
      def end():
          notify('turn/completed',turn=dict(id='turn1',status='completed'))
      print('login banner',flush=True)
      count = 0
      reads = 0
      reviewer = 'auto_review' if scenario=='autoReview' else 'user'
      for line in sys.stdin:
          m=json.loads(line)
          method=m.get('method')
          p=m.get('params',{})
          if method=='initialize':
              assert p['clientInfo']['name']=='hukan'
              answer(dict(userAgent='stub'))
          elif method=='initialized': pass
          elif method=='thread/inject_items':
              assert scenario in ('refuseNotes','slowNotes')
              if scenario=='slowNotes':
                  assert 'Kept' in json.dumps(p['items']) and 'Gone' not in json.dumps(p['items'])
                  import time
                  open(sys.argv[2],'w').close()
                  time.sleep(1)
                  answer(dict())
                  continue
              emit(dict(id=m['id'],error=dict(code=-32601,message='unknown method')))
          elif method=='config/read' and not scenario.startswith('aside'):
              # The live session's read of what Default is; this fixture configures none.
              answer(dict(config=dict()))
          elif method=='config/read':
              answer(dict(config=dict(mcp_servers=dict(fixture=dict(enabled=True)))))
          elif method=='mcpServerStatus/list':
              assert scenario=='asideTools' and p['threadId']=='native'
              answer(dict(data=[dict(name='fixture',runtimeStatus='connected',tools={})]))
          elif method=='account/read':
              account = dict(type='chatgpt') if scenario in ('usage','weekly','cost') else None
              answer(dict(account=account, requiresOpenaiAuth=(scenario=='login')))
          elif method=='account/usage/read':
              assert scenario=='cost' and p==dict(threadId='native') and count>0
              cost=dict(threadId='native', estimatedUsageUsdMicros=1250000,
                        estimatedUsageCreditsMicros=7350000, groups=[])
              if count==2: cost['nativeUsageUsdMicros']=2730000
              if count==3: cost['threadId']='unrelated'
              answer(dict(threadUsage=cost))
          elif scenario=='cost' and method=='account/rateLimits/read':
              answer(dict(rateLimits={}))
          elif method=='account/rateLimits/read':
              assert scenario in ('usage','weekly','historyUsage')
              assert p['excludeResetCreditDetails'] and count == 0
              reads += 1
              week = dict(usedPercent=42,windowDurationMins=10080,resetsAt=1900000000)
              if scenario=='historyUsage':
                  assert 'threadId' not in p
                  answer(dict(rateLimits=dict(primary=week,secondary=None)))
                  continue
              assert p['threadId']=='native'
              if scenario=='weekly':
                  answer(dict(rateLimits=dict(primary=week,secondary=None)))
              elif reads==1:
                  # This account-wide update arrives before the older snapshot.
                  fresh = dict(primary=dict(usedPercent=18,windowDurationMins=300),secondary=None)
                  emit(dict(method='account/rateLimits/updated',params=dict(rateLimits=fresh)))
                  main = dict(primary=dict(usedPercent=12,windowDurationMins=300),secondary=week)
                  extra = dict(limitName='Other model',primary=dict(usedPercent=6,windowDurationMins=60))
                  answer(dict(rateLimits=main,rateLimitsByLimitId=dict(codex=main,other=extra)))
              elif reads==2:
                  emit(dict(id=m['id'],error=dict(code=-1,message='unavailable')))
                  emit(dict(method='account/rateLimits/updated',params=dict(rateLimits=dict(
                      secondary=dict(usedPercent=47,windowDurationMins=10080)))))
              elif reads==3:
                  emit(dict(method='account/updated',params=dict(authMode='apikey')))
                  answer(dict(rateLimits=dict(primary=week)))
              else: raise AssertionError(m)
          elif method=='thread/turns/list':
              assert p['threadId']=='native' and p['itemsView']=='full' and p['sortDirection']=='asc'
              if 'cursor' not in p:
                  answer(dict(data=[dict(id='turn1')], nextCursor='next'))
              else:
                  assert p['cursor']=='next'
                  answer(dict(data=[dict(id='turn2')], nextCursor=None))
          elif method in ('thread/start','thread/resume','thread/fork'):
              if scenario.startswith('aside'):
                  assert method=='thread/fork' and p['threadId']=='source'
                  assert p['ephemeral'] and p['excludeTurns'] and p['sandbox']=='read-only'
                  assert p['approvalPolicy']=='never' and not p['config']['mcp_servers']['fixture']['enabled']
                  policy=dict(type='readOnly',networkAccess=scenario=='asideNetwork')
                  answer(dict(thread=dict(id='native',ephemeral=scenario!='asidePersisted',path=None),
                              approvalPolicy='never',sandbox=policy))
                  continue
              assert p['approvalPolicy']=='on-request' and p['approvalsReviewer']==reviewer
              assert p['sandbox']=='workspace-write'
              if scenario=='effort': assert 'model' not in p
              cwd=p['cwd']
              if scenario in ('resume','effortChanged','effortUnavailable','effortLate','effortPartial'):
                  assert method=='thread/resume' and p['threadId']=='native'
              elif scenario=='fork':
                  assert method=='thread/fork' and p['threadId']=='source' and p['lastTurnId']=='cut'
              elif scenario=='busy':
                  emit(dict(id=m['id'],error=dict(code=-32600,message='already has an active writer')))
                  continue
              else: assert method=='thread/start'
              model={'cost':'gpt-6.2-sol','effortLate':'previous'}.get(scenario,'example')
              answer(dict(thread=dict(id='native',sessionId='tree',path='/test/thread.jsonl'), model=model))
          elif method=='thread/settings/update':
              assert scenario.startswith('move') and p['threadId']=='native' and p['cwd']!=cwd
              if scenario=='moveReject':
                  emit(dict(id=m['id'],error=dict(code=-32601,message='Unsupported operation')))
                  continue
              if scenario=='moveExit': break
              answer({})
              emit(dict(method='thread/settings/updated',params=dict(threadId='other',threadSettings=dict(cwd=p['cwd']))))
              notify('thread/settings/updated',threadSettings=dict(cwd=cwd))
              if scenario!='moveIgnored': cwd=p['cwd']
              if scenario=='move':
                  notify('thread/settings/updated',threadSettings=dict(cwd=cwd))
          elif method=='thread/read':
              assert scenario in ('moveQuiet','moveIgnored') and p==dict(threadId='native',includeTurns=False)
              answer(dict(thread=dict(id='native',cwd=cwd)))
          elif method=='model/list':
              if scenario=='effortUnavailable':
                  emit(dict(id=m['id'],error=dict(code=-32601,message='No roster')))
                  continue
              if scenario=='effortPartial':
                  answer(dict(data=[dict(model='example',supportedReasoningEfforts=[dict(reasoningEffort='low'),{}])]))
                  continue
              if scenario=='effortChanged':
                  answer(dict(data=[dict(model='example',supportedReasoningEfforts=[dict(reasoningEffort='low')])]))
                  continue
              if scenario=='effortLate':
                  answer(dict(data=[dict(model='previous',supportedReasoningEfforts=[dict(reasoningEffort='low')]),
                                    dict(model='example',supportedReasoningEfforts=[dict(reasoningEffort='high')])]))
                  continue
              if scenario=='sticky':
                  answer(dict(data=[dict(model='example',isDefault=True,defaultReasoningEffort='low',
                                         supportedReasoningEfforts=[dict(reasoningEffort=v) for v in ('low','medium','high')]),
                                    dict(model='other',defaultReasoningEffort='low',
                                         supportedReasoningEfforts=[dict(reasoningEffort='high')])]))
                  continue
              if scenario=='effort':
                  answer(dict(data=[dict(model='example',displayName='Sample',
                              supportedReasoningEfforts=[dict(reasoningEffort=v) for v in ('low','high')])]))
                  continue
              answer(dict(data=[dict(model='example',displayName='Sample',supportedReasoningEfforts=[dict(reasoningEffort='high')])]))
          elif method=='thread/name/set':
              assert p['threadId']=='native'
              answer({})
          elif method=='thread/sample':
              assert scenario=='suggest' and p['expectedTurnId']=='turn1' and p['disableMcp']
              assert count==1 and p['threadId']=='native'
              answer(dict(text='Suggested title\nmore',sourceTurnId='turn1'))
          elif method=='turn/start':
              count+=1
              tid='turn'+str(count)
              assert p['threadId']=='native'
              assert p['approvalsReviewer']==(reviewer if count==1 else 'user')
              if scenario=='lost': break
              if scenario=='sticky':
                  # The first turn overrides; "Default" after it must name the defaults, or
                  # Codex keeps the override for every turn after.
                  expected=('other','high') if count==1 else ('example','low')
                  assert (p.get('model'),p.get('effort'))==expected, p
                  answer(dict(turn=dict(id=tid)))
                  notify('turn/completed',turn=dict(id=tid,status='completed'))
                  continue
              notify('turn/started',turn=dict(id=tid))
              if scenario=='late' and count==1:
                  end()
                  answer(dict(turn=dict(id=tid)))
                  continue
              answer(dict(turn=dict(id=tid)))
              if scenario=='cost':
                  if count==2:
                      notify('model/rerouted',turnId=tid,fromModel='gpt-6.2-sol',toModel='gpt-6.3-astra')
                  last=dict(inputTokens=8000,cachedInputTokens=3000,cacheWriteInputTokens=1000,
                            outputTokens=1000,reasoningOutputTokens=650,totalTokens=9000)
                  for _ in range(2):
                      notify('thread/tokenUsage/updated',turnId=tid,tokenUsage=dict(
                          total=dict(totalTokens=9000*count),last=last,modelContextWindow=100000))
                  notify('turn/completed',turn=dict(id=tid,status='completed'))
                  continue
              if scenario.startswith('move'):
                  assert scenario in ('move','moveQuiet') or count==1
                  assert p['cwd']==cwd
                  notify('item/completed',turnId=tid,item=dict(type='agentMessage',id='a',phase='final_answer',text=cwd))
                  notify('turn/completed',turn=dict(id=tid,status='completed'))
                  continue
              if count>1 and scenario=='settle':
                  assert count==2 and not p['input']
                  assert p['toolOutput']['name']=='peer_report' and 'Ready for review' in p['toolOutput']['output']
                  notify('turn/completed',turn=dict(id=tid,status='completed'))
                  continue
              if count>1:
                  assert p['input'][0]['text']=='queued'
                  if scenario=='children':
                      emit(dict(method='thread/closed',params=dict(threadId='child')))
                  notify('turn/completed',turn=dict(id=tid,status='completed'))
                  continue
              if scenario=='skill':
                  assert p['input']==[dict(type='text',text='$example do this'),
                                      dict(type='skill',name='example',path='/skills/example/SKILL.md')]
                  end()
                  continue
              assert p['input'][0]['text']=='hello'
              if scenario=='autoReview':
                  assert p['sandboxPolicy']['type']=='workspaceWrite'
                  for status in ('approved','denied'):
                      notify('item/autoApprovalReview/completed',turnId=tid,
                             review=dict(status=status,rationale='It sends a key away.'),
                             action=dict(type='command',command="/bin/zsh -lc 'curl example.org'"))
                  end()
                  continue
              if scenario=='effort':
                  assert p['effort']=='high' and p['model']=='example'
                  end()
                  continue
              if scenario in ('effortChanged','effortUnavailable','effortLate','effortPartial'):
                  assert p['model']=='example'
                  assert p.get('effort')==(None if scenario=='effortChanged' else 'high')
                  end()
                  continue
              if scenario in ('suggest','refuseNotes','slowNotes'):
                  end()
                  continue
              if scenario in ('children','settle'):
                  item=dict(type='collabAgentToolCall',id='spawn',senderThreadId='native',
                            receiverThreadIds=['child'],prompt='Inspect the tree',tool='spawnAgent',
                            status='completed',agentsStates=dict(child=dict(status='running')))
                  notify('item/completed',turnId=tid,item=item)
                  emit(dict(method='item/started',params=dict(threadId='child',turnId='childturn',
                        item=dict(type='commandExecution',command='private text'))))
                  emit(dict(id=72,method='item/tool/call',params=dict(threadId='child',turnId='childturn',
                       callId='bad',tool='hukan_set_tags',arguments=dict(tags=['wrong']))))
                  end()
                  if scenario=='settle':
                      emit(dict(method='thread/closed',params=dict(threadId='child')))
                      emit(dict(method='thread/closed',params=dict(threadId='child')))
                  continue
              if scenario in ('cards','cancelCards'):
                  decision(78,'item/tool/call',namespace='hukan',callId='open1',tool='browser_open',arguments=dict(url='https://example.org'))
                  decision(79,'item/commandExecution/requestApproval',command='pwd',availableDecisions=['accept','decline'])
                  decision(80,'item/tool/call',namespace='hukan',callId='open2',tool='browser_open',arguments=dict(url='https://example.net'))
                  if scenario=='cancelCards':
                      notify('serverRequest/resolved',requestId=78)
                  continue
              if scenario in ('interrupt','early'): continue
              notify('turn/plan/updated',turnId=tid,plan=[dict(step='test',status='inProgress')])
              notify('thread/tokenUsage/updated',turnId=tid,tokenUsage=dict(last=dict(totalTokens=20),modelContextWindow=100))
              notify('item/agentMessage/delta',turnId=tid,itemId='a',delta='partial')
              emit(dict(method='item/agentMessage/delta',params=dict(threadId='subagent',turnId=tid,itemId='a',delta='foreign')))
              decision(1,'item/commandExecution/requestApproval',command='echo ok',reason='  動作を確認してよいですか？  ',availableDecisions=['accept','decline'])
              decision('1','item/tool/requestUserInput',questions=[dict(id='q',header='Choose',question='Pick one',isOther=True,options=[dict(label='A')])])
              decision(35,'item/tool/call',callId='tag',tool='hukan_set_tags',arguments=dict(tags=['review']))
          elif method=='turn/steer':
              assert p['expectedTurnId']=='turn1' and p['input'][0]['text']=='steered'
              answer(dict(turnId='turn1'))
          elif method=='turn/interrupt':
              assert p['turnId']=='turn1'
              if scenario=='early' and reads==0:
                  # The start reply can beat the turn going live on the server.
                  reads+=1
                  emit(dict(id=m['id'],error=dict(code=-32600,message='no active turn to interrupt')))
                  continue
              answer({})
              notify('turn/completed',turn=dict(id='turn1',status='interrupted'))
          elif m.get('id')==72:
              assert 'error' in m
          elif m.get('id')==78:
              assert not m['result']['success']
          elif m.get('id')==79:
              assert m['result']==dict(decision='decline')
          elif m.get('id')==80:
              assert not m['result']['success']
              if scenario=='cards': end()
          elif m.get('id')==35:
              assert m['result']['success'] and m['result']['contentItems'][0]['text']=='review'
          elif m.get('id')==1:
              assert m['result']==dict(decision='accept')
          elif m.get('id')=='1':
              assert m['result']==dict(answers=dict(q=dict(answers=['A'])))
              notify('item/completed',turnId='turn1',item=dict(type='agentMessage',id='a',phase='final_answer',text='final reply'))
              end()
          else: raise AssertionError(m)
      """#
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-u", "-c", script, scenario]
    return process
  }

  private func eventually(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) {
    let end = Date().addingTimeInterval(6)
    while !condition() && Date() < end {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  @MainActor
  func testCodexAsideWithUnsafeForkSettingsNeverSubmitsAQuestion() {
    CodexAvailability.shared.update(.available)
    for scenario in ["asidePersisted", "asideNetwork", "asideTools"] {
      let aside = AgentSession(worktreeID: UUID(), sideChatOf: UUID(), engine: .codex)
      aside.codexFork = .init(threadID: "source")
      aside.startCodex(at: directory, process: fixture(scenario))
      aside.send("question")
      eventually { aside.hasSideChatEnded }
      XCTAssertTrue(aside.transcript.string.contains("Codex could not"), aside.transcript.string)
      XCTAssertNil(aside.nativeID)
      XCTAssertNil(aside.pendingApproval)
      XCTAssertNil(aside.lastRecordUUID)
      XCTAssertNil(aside.lastAnswer)
      XCTAssertTrue(aside.queuedMessages.allSatisfy(\.requiresExplicitSend))
    }
  }

  @MainActor
  func testAutoReviewGoesWithTheTurnAndItsRefusalIsSaid() {
    CodexAvailability.shared.update(.available)
    let row = AgentSession(worktreeID: UUID(), engine: .codex)
    row.codexSandbox = .autoReview
    row.startCodex(at: directory, process: fixture("autoReview"))
    defer { row.stop() }
    row.send("hello")
    eventually { row.lastRecordUUID == "turn1" }
    XCTAssertTrue(
      row.transcript.string.contains(
        "Auto-review denied curl example.org — It sends a key away."), row.transcript.string)
    XCTAssertEqual(row.transcript.string.components(separatedBy: "Auto-review").count, 2)
    XCTAssertNil(row.pendingApproval)
    // Taken back, the next turn asks the person again.
    row.codexSandbox = .workspaceWrite
    row.send("queued")
    eventually { row.lastRecordUUID == "turn2" }
  }

  func testAReviewThatSaysLittleIsStillReadable() {
    XCTAssertEqual(
      CodexReview.refusal(["review": ["status": "denied"]]), "Auto-review denied a request")
    XCTAssertEqual(
      CodexReview.refusal([
        "review": ["status": "timedOut"], "action": ["type": "networkAccess", "host": "a.test"],
      ]), "Auto-review timed out, so this did not run: a.test")
    XCTAssertNil(CodexReview.refusal(["review": ["status": "aborted"]]))
    XCTAssertNil(CodexReview.refusal([:]))
  }

  /// The scripted turn of `interrupt` runs until it is stopped.
  @MainActor
  func testAChoiceMadeMidTurnIsHandedOnOnlyWhenItNarrows() {
    CodexAvailability.shared.update(.available)
    let row = AgentSession(worktreeID: UUID(), engine: .codex)
    row.startCodex(at: directory, process: fixture("interrupt"))
    defer { row.stop() }
    row.send("hello")
    eventually { row.isTurnActive && row.codexTurnSandbox == .workspaceWrite }
    row.codexSandbox = .autoReview
    XCTAssertEqual(row.codexInheritedSandbox, .workspaceWrite)
    row.codexSandbox = .readOnly
    XCTAssertEqual(row.codexInheritedSandbox, .readOnly)
    XCTAssertEqual(CodexSandbox.autoReview.narrower(.workspaceWrite), .workspaceWrite)
    XCTAssertEqual(CodexSandbox.autoReview.narrower(.autoReview), .autoReview)
  }

  func testNoAgentCanNameAutoReview() {
    XCTAssertNil(CodexSandbox(agentChoice: CodexSandbox.autoReview.rawValue))
    XCTAssertEqual(CodexSandbox(agentChoice: "read-only"), .readOnly)
    let offered = String(describing: CodexTools.definitions)
    XCTAssertTrue(offered.contains("workspace-write"))
    XCTAssertFalse(offered.contains(CodexSandbox.autoReview.rawValue))
  }

  @MainActor
  func testCodexSuggestionLeavesThreadAndTranscriptAlone() {
    CodexAvailability.shared.update(.available)
    let row = AgentSession(worktreeID: UUID(), engine: .codex)
    row.startCodex(at: directory, process: fixture("suggest"))
    defer { row.stop() }
    XCTAssertFalse(row.canSuggestTitle)
    row.send("hello")
    eventually { row.canSuggestTitle }
    let before = row.transcript.string
    var suggested: String?
    row.suggestTitle { suggested = $0 }
    eventually { suggested != nil }
    XCTAssertEqual(suggested, "Suggested title")
    XCTAssertEqual(row.title, "hello")
    XCTAssertEqual(row.transcript.string, before)
    XCTAssertEqual(row.lastRecordUUID, "turn1")
  }

  @MainActor
  func testCodexChildKeepsTheRailBusyButCannotActAsItsParent() {
    CodexAvailability.shared.update(.available)
    let row = AgentSession(worktreeID: UUID(), engine: .codex)
    row.startCodex(at: directory, process: fixture("children"))
    defer { row.stop() }
    row.send("hello")
    eventually { row.lastRecordUUID == "turn1" }
    XCTAssertTrue(row.isWorking)
    XCTAssertFalse(row.isTurnActive)
    XCTAssertEqual(row.state, .running)
    XCTAssertTrue(row.tags.isEmpty)
    XCTAssertFalse(row.transcript.string.contains("private text"))
    XCTAssertEqual(
      row.runningSubagents,
      [
        .init(id: "child", description: "Inspect the tree", lastTool: "Command")
      ])
    row.send("queued")
    eventually { row.lastRecordUUID == "turn2" }
    XCTAssertTrue(row.queuedMessages.isEmpty)
    XCTAssertFalse(row.isWorking)
    XCTAssertTrue(row.runningSubagents.isEmpty)
    XCTAssertEqual(row.state, .idle)
  }

  @MainActor
  func testLastCodexSubagentReleasesPendingReportsExactlyOnce() {
    CodexAvailability.shared.update(.available)
    let (workspace, tree) = workspace()
    let row = AgentSession(worktreeID: tree.id, isDetached: true, engine: .codex)
    workspace.sessions = [row]
    workspace.selectedSessionID = row.id
    let controller = WorkspaceWindowController(workspace: workspace)
    defer { controller.window?.close() }
    controller.reattachIfNeeded(row)
    row.startCodex(at: directory, process: fixture("settle"))
    defer { row.stop() }
    row.send("hello")
    row.sideNotes.append(
      SideNote(sessionID: UUID(), title: "Review", report: "Ready for review", failed: false))
    eventually { row.lastRecordUUID == "turn2" || !row.hasLiveEngine }
    XCTAssertEqual(row.lastRecordUUID, "turn2", row.transcript.string)
    XCTAssertFalse(row.turnInput.mayStartSessions)
    XCTAssertEqual(row.wakesSincePerson, 1)
    XCTAssertTrue(row.sideNotes.isEmpty)
    XCTAssertFalse(row.isWorking)
  }

  /// A note Codex refuses is kept, its placement untold, and the person's message goes regardless.
  @MainActor
  func testANoteCodexRefusesIsKeptAndTheMessageStillGoes() {
    CodexAvailability.shared.update(.available)
    let row = AgentSession(worktreeID: UUID(), isDetached: true, engine: .codex)
    row.startCodex(at: directory, process: fixture("refuseNotes"))
    defer { row.stop() }
    var carried = 0
    var turns = 0
    row.onReportsCarried = { _ in carried += 1 }
    row.onTurnEnded = { _, _ in turns += 1 }
    row.sideNotes = [
      SideNote(sessionID: UUID(), title: "Review", report: "Held", failed: false, quiet: true)
    ]
    row.send("hello")
    eventually { turns == 1 || !row.hasLiveEngine }
    XCTAssertEqual(turns, 1, row.transcript.string)
    XCTAssertEqual(carried, 0)
    XCTAssertEqual(row.sideNotes.map(\.report), ["Held"])
  }

  /// A note whose session has left before Codex could take it does not go in, and a message sent
  /// after a stop that caught the notes going in is not taken for the one that was stopped.
  @MainActor
  func testAMessageSentAfterStoppingTheNotesStillGoes() {
    CodexAvailability.shared.update(.available)
    let row = AgentSession(worktreeID: UUID(), isDetached: true, engine: .codex)
    let taking = directory.appendingPathComponent("taking-notes")
    let engine = fixture("slowNotes")
    engine.arguments?.append(taking.path)
    row.startCodex(at: directory, process: engine)
    defer { row.stop() }
    var carried: [String] = []
    row.onReportsCarried = { carried += $0.map(\.title) }
    let gone = UUID()
    row.sideNotes = [
      SideNote(sessionID: UUID(), title: "Kept", report: "", failed: false, quiet: true),
      SideNote(sessionID: gone, title: "Gone", report: "", failed: false, quiet: true),
    ]
    row.send("hello")
    row.forgetNotes(from: gone)
    eventually { FileManager.default.fileExists(atPath: taking.path) || !row.hasLiveEngine }
    XCTAssertTrue(carried.isEmpty)
    row.interrupt()
    XCTAssertFalse(row.isTurnActive)
    row.send("hello")
    eventually { row.lastTurnEnd == .done || !row.hasLiveEngine }
    XCTAssertEqual(row.lastTurnEnd, .done, row.transcript.string)
    XCTAssertEqual(carried, ["Kept"])
    XCTAssertEqual(row.queuedMessages.map(\.text), ["hello"])  // the stopped one, still held
  }

  @MainActor
  func testCodexCardsWaitForEachOtherAndRespectServerCancellation() {
    CodexAvailability.shared.update(.available)
    for scenario in ["cards", "cancelCards"] {
      let row = AgentSession(worktreeID: UUID(), engine: .codex)
      var seen: [String] = []
      row.onBrowserTool = { [weak row] call, done in
        let url = call.string("url")!
        seen.append(url)
        row?.requestGrant(tabID: UUID(), title: "Open", url: url, level: .read, opening: true) {
          done($0 == nil ? .error("Declined") : .text("OK"))
        }
      }
      row.startCodex(at: directory, process: fixture(scenario))
      defer { row.stop() }
      row.send("hello")
      if scenario == "cards" {
        eventually { row.pendingGrant != nil }
        XCTAssertNil(row.pendingApproval)
        row.resolveGrant(nil)
      }
      eventually { row.pendingApproval != nil }
      XCTAssertNil(row.pendingGrant)
      XCTAssertEqual(seen, ["https://example.org"])
      if scenario == "cards" {
        row.resolveApproval(allow: false)
        eventually { row.pendingGrant != nil }
        XCTAssertEqual(seen.last, "https://example.net")
        row.resolveGrant(nil)
        eventually { row.lastRecordUUID == "turn1" }
      } else {
        row.interrupt()
        eventually { !row.isWorking }
        XCTAssertEqual(seen.count, 1)
        XCTAssertNil(row.pendingGrant)
        XCTAssertNil(row.pendingApproval)
      }
    }
  }

  @MainActor
  func testBothAccountUsagesStayVisibleAcrossSelectionAndNeverStartATurn() throws {
    CodexAvailability.shared.update(.available)
    let (workspace, tree) = workspace()
    let codex = AgentSession(worktreeID: tree.id, isDetached: true, engine: .codex)
    let claude = AgentSession(worktreeID: tree.id, isDetached: true)
    workspace.sessions = [codex, claude]
    workspace.selectedSessionID = codex.id
    let controller = WorkspaceWindowController(workspace: workspace)
    let window = try XCTUnwrap(controller.window)
    defer { window.close() }
    window.setFrame(NSRect(x: 0, y: -4000, width: 1400, height: 800), display: true)
    window.makeKeyAndOrderFront(nil)
    controller.arrangeColumnsIfNeeded()
    controller.resumeSelectedSessionIfNeeded()
    let item = try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier == .codexUsage })
    let claudeItem = try XCTUnwrap(
      window.toolbar?.items.first { $0.itemIdentifier == .claudeUsage })
    let label = try XCTUnwrap(item.view as? NSTextField)
    let claudeLabel = try XCTUnwrap(claudeItem.view as? NSTextField)
    XCTAssertTrue(item.isHidden)
    XCTAssertTrue(claudeItem.isHidden)
    codex.startCodex(at: directory, process: fixture("usage"))
    defer { codex.stop() }
    eventually { label.stringValue.contains("42%") }
    XCTAssertEqual(label.stringValue, "\u{fffc}  42% · 5h 18%")
    XCTAssertFalse(item.isHidden)
    let tip = try XCTUnwrap(label.toolTip)
    XCTAssertTrue(tip.contains("Codex · 5h · 18% used · 82% left"))
    XCTAssertTrue(tip.contains("Week · 42% used · 58% left · resets"))
    XCTAssertTrue(tip.contains("Other model · 1h · 6% used · 94% left"))
    XCTAssertEqual(item.toolTip, tip)
    XCTAssertTrue(claudeItem.isHidden)
    XCTAssertNil(claudeLabel.toolTip)
    XCTAssertNil(codex.contextUsage)
    XCTAssertFalse(codex.hasSent)
    XCTAssertTrue(codex.transcript.string.isEmpty)

    controller.applyUsage(
      .init(
        session: .init(label: "session", percent: 23, resetsAt: nil),
        weekly: [
          .init(label: "all models", percent: 31, resetsAt: nil),
          .init(label: "Fable", percent: 21, resetsAt: nil),
        ]))
    XCTAssertFalse(claudeItem.isHidden)
    XCTAssertEqual(label.stringValue, "\u{fffc}  42% · 5h 18%")
    XCTAssertEqual(claudeLabel.stringValue, "\u{fffc}  31% · 5h 23%")
    let claudeTip = try XCTUnwrap(claudeLabel.toolTip)
    XCTAssertTrue(claudeTip.contains("Claude · Week (all models) · 31% used"))
    XCTAssertTrue(claudeTip.contains("Claude · 5h · 23% used"))
    XCTAssertTrue(claudeTip.contains("Week (Fable) · 21% used · 79% left"))
    XCTAssertFalse(claudeTip.contains("Codex"))
    XCTAssertFalse(tip.contains("Claude"))
    XCTAssertEqual(claudeItem.toolTip, claudeTip)
    XCTAssertEqual(claudeLabel.accessibilityLabel(), claudeTip)
    XCTAssertEqual(label.toolTip, tip)
    XCTAssertEqual(item.toolTip, tip)
    XCTAssertEqual(label.accessibilityLabel(), tip)
    // This fixture uses a UUID for both the repository and worktree. All three
    // hover targets must stay in the toolbar and have disjoint bounds.
    let system = try XCTUnwrap(
      window.toolbar?.items.first { $0.itemIdentifier == .systemUsage }?.view)
    let required: [NSToolbarItem.Identifier] = [.codexUsage, .claudeUsage, .systemUsage]
    eventually {
      let visible = window.toolbar?.visibleItems?.map(\.itemIdentifier) ?? []
      return required.allSatisfy { visible.contains($0) }
        && [label, claudeLabel, system].allSatisfy { $0.window != nil && $0.bounds.width > 0 }
    }
    window.contentView?.superview?.layoutSubtreeIfNeeded()
    let codexBounds = label.convert(label.bounds, to: nil)
    let claudeBounds = claudeLabel.convert(claudeLabel.bounds, to: nil)
    XCTAssertLessThanOrEqual(codexBounds.maxX, claudeBounds.minX)
    XCTAssertLessThanOrEqual(claudeBounds.maxX, system.convert(system.bounds, to: nil).minX)

    // A failed refresh followed by a sparse update lands after switching to Claude.
    controller.refreshUsage(force: true)
    workspace.selectedSessionID = claude.id
    controller.refreshUsage()
    eventually { codex.codexUsage.pools["codex"]?.secondary?.percent == 47 }
    XCTAssertFalse(item.isHidden)
    let updated = "\u{fffc}  47% · 5h 18%"
    XCTAssertEqual(label.stringValue, updated)
    XCTAssertTrue(try XCTUnwrap(item.toolTip).contains("47% used"))
    XCTAssertEqual(claudeItem.toolTip, claudeTip)
    workspace.selectedSessionID = codex.id
    controller.refreshUsage()
    XCTAssertEqual(label.stringValue, updated)
    XCTAssertTrue(label.toolTip?.contains("Other model") == true)
    XCTAssertTrue(codex.transcript.string.isEmpty)

    // A change to API-key authentication invalidates the in-flight ChatGPT reply.
    controller.refreshUsage(force: true)
    eventually { !label.stringValue.contains("47%") }
    var renamed = false
    codex.rename(to: "check") { renamed = $0 }
    eventually { renamed }
    XCTAssertTrue(codex.codexUsage.pools.isEmpty)
    XCTAssertTrue(item.isHidden)
    XCTAssertNil(label.toolTip)
    XCTAssertNil(item.toolTip)
    XCTAssertFalse(claudeItem.isHidden)
    XCTAssertEqual(claudeLabel.stringValue, "\u{fffc}  31% · 5h 23%")
    XCTAssertEqual(claudeLabel.toolTip, claudeTip)
    XCTAssertEqual(claudeItem.toolTip, claudeTip)
    XCTAssertFalse(codex.hasSent)
  }

  @MainActor
  func testCodexCanReportOnlyAWeekInThePrimaryWindow() throws {
    CodexAvailability.shared.update(.available)
    let (workspace, tree) = workspace()
    let session = AgentSession(worktreeID: tree.id, isDetached: true, engine: .codex)
    workspace.sessions = [session]
    workspace.selectedSessionID = session.id
    let controller = WorkspaceWindowController(workspace: workspace)
    defer { controller.window?.close() }
    controller.resumeSelectedSessionIfNeeded()
    session.startCodex(at: directory, process: fixture("weekly"))
    defer { session.stop() }
    eventually { !session.codexUsage.pools.isEmpty }
    let item = try XCTUnwrap(
      controller.window?.toolbar?.items.first { $0.itemIdentifier == .codexUsage })
    let claudeItem = try XCTUnwrap(
      controller.window?.toolbar?.items.first { $0.itemIdentifier == .claudeUsage })
    XCTAssertEqual((item.view as? NSTextField)?.stringValue, "\u{fffc}  42%")
    XCTAssertFalse(item.isHidden)
    XCTAssertTrue(try XCTUnwrap(item.toolTip).contains("Codex · Week · 42% used"))
    controller.applyUsage(
      .init(session: nil, weekly: [.init(label: "all models", percent: 3, resetsAt: nil)]))
    XCTAssertEqual((item.view as? NSTextField)?.stringValue, "\u{fffc}  42%")
    XCTAssertEqual((claudeItem.view as? NSTextField)?.stringValue, "\u{fffc}  3%")
    XCTAssertTrue(
      try XCTUnwrap(claudeItem.toolTip).contains("Claude · Week (all models) · 3% used"))
    XCTAssertFalse(try XCTUnwrap(claudeItem.toolTip).contains("resets"))
    let weekday = DateFormatter()
    weekday.dateFormat = "EEE"
    let reset = Date(timeIntervalSince1970: 1_900_000_000)
    XCTAssertTrue(try XCTUnwrap(item.toolTip).contains(weekday.string(from: reset)))
  }

  @MainActor
  func testHistoryUsesItsOpenConnectionForUsageWithoutLoadingAWriter() {
    let thread = CodexThread(id: "native", cwd: directory.path)
    var history: [String]?
    var usage: CodexUsage?
    CodexHistory.read(
      thread: thread, directory: directory, process: fixture("historyUsage"),
      onUsage: {
        XCTAssertEqual(history, ["turn1", "turn2"])
        usage = $0
      },
      done: { result in
        history = try? result.get().compactMap { $0["id"] as? String }
      })
    eventually { usage != nil }
    XCTAssertEqual(usage?.pools["codex"]?.primary?.percent, 42)
  }

  @MainActor
  func testRestoredCodexDefaultShowsEffortBeforeConnectingAndSendsOnlyTheOverride() throws {
    CodexAvailability.shared.update(.available)
    let (first, tree) = workspace()
    let row = AgentSession(worktreeID: tree.id, engine: .codex)
    first.sessions = [row]
    first.selectedSessionID = row.id
    row.startCodex(at: directory, process: fixture())
    defer { row.stop() }
    eventually { row.codexEffortChoices == ["high"] }
    row.setEffort("high")
    row.draft = "unsent"
    first.saveNotes()
    let archive = NSKeyedArchiver(requiringSecureCoding: true)
    first.encodeState(to: archive)
    archive.finishEncoding()
    row.stop()
    eventually { !row.hasLiveEngine }

    let (restored, _) = workspace()
    restored.decodeState(from: try NSKeyedUnarchiver(forReadingFrom: archive.encodedData))
    defer { restored.closeRepository(tree.repositoryID) }
    let revived = try XCTUnwrap(restored.selectedSession)
    XCTAssertEqual(revived.id, row.id)
    XCTAssertEqual(revived.model, "default")
    XCTAssertEqual(revived.currentModel, "example")
    XCTAssertEqual(revived.effort, "high")
    XCTAssertEqual(revived.codexEffortChoices, ["high"])
    XCTAssertNil(restored.note(for: revived).model)
    let column = RunningColumnViewController()
    column.workspace = restored
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 500), styleMask: .borderless,
      backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = column.view
    defer { window.close() }
    column.reload()
    func pickers(_ view: NSView) -> [HeaderPicker] {
      (view as? HeaderPicker).map { [$0] } ?? view.subviews.flatMap(pickers)
    }
    let picker = try XCTUnwrap(pickers(column.view).first { $0.title == "High" })
    XCTAssertFalse(picker.isHidden)
    XCTAssertTrue(picker.isEnabled)
    let composer = column.composerForScripting
    composer.typeForScripting("/eff")
    XCTAssertTrue(composer.completionReportForScripting.contains("/effort"))
    XCTAssertFalse(revived.hasLiveEngine)

    revived.startCodex(at: directory, process: fixture("effort"))
    defer { revived.stop() }
    revived.send("hello")
    eventually {
      revived.lastRecordUUID == "turn1" && revived.codexEffortChoices == ["low", "high"]
    }
    XCTAssertEqual(revived.effort, "high")
    XCTAssertEqual(revived.model, "default")
  }

  @MainActor
  func testFirstResumedCodexTurnChecksEffortForTheSelectedModel() {
    CodexAvailability.shared.update(.available)
    for scenario in ["effortChanged", "effortUnavailable", "effortLate", "effortPartial"] {
      let row = AgentSession(worktreeID: UUID(), isDetached: true, engine: .codex)
      row.codexThread = CodexThread(id: "native", cwd: directory.path)
      row.seedModels([
        AgentModel(
          value: "example", displayName: "Sample", resolvedModel: "example",
          supportedEfforts: ["low", "high"])
      ])
      row.setModel("example")
      row.setEffort("high")
      row.startCodex(at: directory, process: fixture(scenario))
      defer { row.stop() }
      row.send("hello")
      eventually { row.lastRecordUUID == "turn1" && !row.isTurnActive }
      XCTAssertEqual(row.currentModel, "example")
      XCTAssertEqual(row.effort, scenario == "effortChanged" ? "default" : "high")
      switch scenario {
      case "effortChanged": XCTAssertEqual(row.codexEffortChoices, ["low"])
      case "effortLate", "effortPartial": XCTAssertEqual(row.codexEffortChoices, ["high"])
      default: XCTAssertEqual(row.codexEffortChoices, ["low", "high"])
      }
      XCTAssertTrue(row.queuedMessages.isEmpty)
    }
  }

  @MainActor
  func testComposerOffersOnlyRunnableCodexActionsAndSendsTheSkillPath() throws {
    CodexAvailability.shared.update(.available)
    let (workspace, tree) = workspace()
    let row = AgentSession(worktreeID: tree.id, engine: .codex)
    workspace.sessions = [row]
    workspace.selectedSessionID = row.id
    let column = RunningColumnViewController()
    column.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 500), styleMask: .borderless,
      backing: .buffered, defer: true)
    window.contentView = column.view
    defer { window.contentView = nil }
    column.reload()
    let composer = column.composerForScripting
    let editor = try XCTUnwrap(composer.focusTarget as? ComposerTextView)
    composer.typeForScripting("/")
    let names = composer.completionReportForScripting
    for name in ["model", "status", "permissions", "new", "login", "logout"] {
      XCTAssertTrue(names.contains("/" + name), names)
    }
    XCTAssertFalse(names.contains("/btw"))
    XCTAssertFalse(names.contains("/fork"))
    composer.typeForScripting("/sta")
    XCTAssertTrue(composer.completionKeyForScripting(.complete))
    XCTAssertEqual(composer.stringValue, "/status")
    column.reload()
    XCTAssertEqual(composer.completionReportForScripting, "closed")
    editor.onSend?()
    XCTAssertTrue(row.transcript.string.contains("Workspace write"))
    XCTAssertFalse(row.hasLiveEngine)
    XCTAssertTrue(row.queuedMessages.isEmpty)

    column.onNewCodexSession = {
      XCTAssertEqual(row.draft, "")
      composer.stringValue = "another draft"
    }
    composer.typeForScripting("/new")
    editor.onSend?()
    XCTAssertEqual(composer.stringValue, "another draft")
    composer.typeForScripting("/exa")
    row.codexSkills = [
      CodexSkill(name: "example", path: "/skills/example/SKILL.md", description: "Example")
    ]
    column.reload()
    XCTAssertTrue(composer.completionReportForScripting.contains("$example"))
    composer.typeForScripting("/skills")
    editor.onSend?()
    XCTAssertEqual(composer.stringValue, "$")
    XCTAssertFalse(composer.completionReportForScripting.contains("/model"))
    XCTAssertTrue(composer.completionKeyForScripting(.accept))
    XCTAssertEqual(composer.stringValue, "$example ")
    XCTAssertEqual(
      CodexSession.input("$example2", attachments: [], skills: row.codexSkills).count, 1)
    XCTAssertEqual(
      CodexSession.input("literal $example", attachments: [], skills: row.codexSkills).count, 1)
    row.startCodex(at: directory, process: fixture("skill"))
    defer { row.stop() }
    composer.typeForScripting("$example do this")
    editor.onSend?()
    eventually { row.lastRecordUUID == "turn1" && row.availableModels.count == 1 }
    column.reload()
    composer.typeForScripting("/")
    for name in ["/fork", "/btw", "/compact", "/clear", "/rename", "/effort", "$example"] {
      XCTAssertTrue(composer.completionReportForScripting.contains(name), name)
    }
    var aside: String?
    row.onSideChatRequested = {
      aside = $0
      XCTAssertTrue($1.isEmpty)
    }
    composer.typeForScripting("/btw what did you check?")
    editor.onSend?()
    XCTAssertEqual(aside, "what did you check?")
    XCTAssertFalse(row.transcript.string.contains("what did you check?"))
    composer.typeForScripting("/rename New name")
    editor.onSend?()
    eventually { row.title == "New name" }
    var forked = false
    column.onForkSession = { source, cut, prefix in
      XCTAssertTrue(source === row)
      XCTAssertEqual(cut, "turn1")
      XCTAssertEqual(prefix.location, source.transcript.length)
      forked = true
    }
    composer.typeForScripting("/fork")
    editor.onSend?()
    XCTAssertTrue(forked)
    composer.typeForScripting("/clear")
    editor.onSend?()
    eventually { row.nativeID == nil && !row.hasLiveEngine }
    XCTAssertTrue(row.canResumePreviousConversation)
    XCTAssertEqual(row.previousCodexThreads.last?.id, "native")
    XCTAssertEqual(row.transcript.length, 0)
  }

  @MainActor
  func testConversationHeaderSwitchesCostAndTooltipWithTheSelection() throws {
    let (workspace, tree) = workspace()
    let codex = AgentSession(worktreeID: tree.id, engine: .codex)
    let claude = AgentSession(worktreeID: tree.id)
    workspace.sessions = [codex, claude]
    workspace.selectedSessionID = codex.id
    codex.setModel("gpt-6.3-astra")
    codex.applyCodex(
      "thread/tokenUsage/updated",
      [
        "tokenUsage": [
          "last": ["inputTokens": 25_000, "outputTokens": 1000, "totalTokens": 26_000],
          "total": ["totalTokens": 26_000], "modelContextWindow": 260_000,
        ] as [String: Any]
      ])
    let column = RunningColumnViewController()
    column.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 500), styleMask: .borderless,
      backing: .buffered, defer: true)
    window.contentView = column.view
    defer { window.contentView = nil }
    column.reload()
    column.view.layoutSubtreeIfNeeded()
    func labels(_ view: NSView) -> [NSTextField] {
      (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(labels)
    }
    let label = try XCTUnwrap(labels(column.view).first { $0.stringValue == "$0.24" })
    XCTAssertFalse(label.isHiddenOrHasHiddenAncestor)
    XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width - 1)
    XCTAssertTrue(label.toolTip?.contains("gpt-6.3-astra") == true)
    workspace.selectedSessionID = claude.id
    column.reload()
    XCTAssertTrue(label.stringValue.isEmpty)
    XCTAssertNil(label.toolTip)
    workspace.selectedSessionID = codex.id
    column.reload()
    XCTAssertEqual(label.stringValue, "$0.24")
    workspace.selectedWorktreeID = nil
    column.reload()
    XCTAssertTrue(label.stringValue.isEmpty)
    XCTAssertNil(label.toolTip)
  }

  @MainActor
  func testLiveThreadCostPrefersCodexAndFallsBackAfterAnUnrelatedReply() throws {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.startCodex(at: directory, process: fixture("cost"))
    defer { session.stop() }
    session.send("one")
    eventually { session.costUSD == 1.25 }
    let first = RunningColumnViewController.costDisplay(session)
    XCTAssertEqual(first.label, "$1.25")
    XCTAssertTrue(first.tooltip?.contains("7.35 credits") == true)
    XCTAssertEqual(session.cost.usd ?? 0, 0.0208, accuracy: 1e-10)
    XCTAssertEqual(session.contextUsage?.spent.map(\.tokens), [4000, 3000, 1000, 650, 350])
    session.send("next")
    eventually { session.costUSD == 2.73 }
    XCTAssertEqual(RunningColumnViewController.costDisplay(session).label, "$2.73")
    XCTAssertEqual(session.cost.byModel["gpt-6.3-astra"]?.output, 1000)
    session.send("last")
    eventually { session.lastRecordUUID == "turn3" }
    var confirmed = false
    session.rename(to: "confirmed") { confirmed = $0 }
    eventually { confirmed }
    XCTAssertNil(session.codexCostReport)
    XCTAssertEqual(session.cost.tokens.output, 3000)
    XCTAssertEqual(session.costUSD ?? 0, 0.0208 * 6, accuracy: 1e-10)
    XCTAssertEqual(RunningColumnViewController.costDisplay(session).label, "$0.12")
    session.clearCodexConversation()
    eventually { session.codexThread == nil }
    XCTAssertNil(session.costUSD)
    XCTAssertEqual(session.cost, CostEstimate())
  }

  @MainActor
  func testProtocolRoundTripAndTwoIndependentDecisions() throws {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.startCodex(at: directory, process: fixture())
    defer { session.stop() }
    session.send("hello")
    session.send("queued")
    // The tag request follows both decisions on the wire. Wait for the second request
    // to arrive before checking that it stays behind the first card.
    eventually { session.pendingApproval != nil && session.tags == ["review"] }
    XCTAssertEqual(session.nativeID, "native")
    XCTAssertEqual(session.pendingApproval?.title, "動作を確認してよいですか？")
    XCTAssertEqual(session.pendingApproval?.detail, "echo ok")
    let source = AgentSession(worktreeID: session.worktreeID)
    XCTAssertFalse(SessionExchange.accepts(session, from: source))
    XCTAssertEqual(session.state, .needsAttention)
    XCTAssertNil(session.pendingQuestion)
    XCTAssertEqual(session.queuedMessages.map(\.text), ["queued"])
    XCTAssertEqual(session.listedTasks.first?.subject, "test")
    XCTAssertEqual(session.contextUsage?.percentage, 20)
    session.resolveApproval(allow: true)
    XCTAssertEqual(session.pendingQuestion?.current.question, "Pick one")
    XCTAssertFalse(SessionExchange.accepts(session, from: source))
    XCTAssertEqual(session.state, .needsAttention)
    session.answerQuestion(["A"])
    eventually { session.lastRecordUUID == "turn2" }
    XCTAssertEqual(session.state, .idle)
    XCTAssertFalse(session.isTurnActive)
    XCTAssertTrue(session.queuedMessages.isEmpty)
    XCTAssertEqual(session.lastAnswer, "final reply")
    XCTAssertTrue(SessionExchange.accepts(session, from: source))
    XCTAssertTrue(session.transcript.string.contains("final reply"))
    XCTAssertFalse(session.transcript.string.contains("partial"))
    XCTAssertFalse(session.transcript.string.contains("foreign"))
    XCTAssertEqual(session.availableModels.first?.displayName, "Sample")
    XCTAssertEqual(session.availableModels.first?.supportedEfforts, ["high"])
    var renamed = false
    session.rename(to: "renamed") { renamed = $0 }
    eventually { renamed }
    XCTAssertEqual(session.codexThread?.title, "renamed")
    session.stop()
    eventually { !session.hasLiveEngine }
    XCTAssertTrue(session.resumable)
    session.startCodex(at: directory, process: fixture("resume"))
    eventually { session.reportedModel == "example" && session.hasLiveEngine }
    session.stop()
    eventually { !session.hasLiveEngine }
  }

  @MainActor
  func testLateStartReplyCannotReopenThePreviousTurn() {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.startCodex(at: directory, process: fixture("late"))
    defer { session.stop() }
    session.send("hello")
    session.send("queued")
    eventually { session.lastRecordUUID == "turn2" }
    XCTAssertFalse(session.isTurnActive)
    XCTAssertTrue(session.queuedMessages.isEmpty)
  }

  @MainActor
  func testUnconfirmedInputSurvivesExitAndNeedsAnExplicitRetry() {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    let file = Attachment(path: "/test/notes", isImage: false)
    session.startCodex(at: directory, process: fixture("lost"))
    session.send("hello", attachments: [file])
    XCTAssertFalse(session.canDelete)
    session.send("queued")
    session.send("steered")
    session.sendLastQueuedNow()
    eventually { !session.hasLiveEngine }
    XCTAssertNil(session.nativeID)
    XCTAssertTrue(session.canDelete)
    XCTAssertEqual(session.queuedMessages.map(\.text), ["hello", "steered", "queued"])
    XCTAssertTrue(session.queuedMessages.first?.requiresExplicitSend == true)
    XCTAssertEqual(session.queuedMessages.first?.attachments, [file])
    session.startCodex(at: directory, process: fixture("late"))
    defer { session.stop() }
    session.send("a different request")
    eventually { session.lastRecordUUID == "turn1" }
    XCTAssertFalse(session.isTurnActive)
    XCTAssertEqual(session.queuedMessages.map(\.text), ["hello", "steered", "queued"])
  }

  @MainActor
  func testInterruptKeepsQueueWhileSteeringUsesTheActiveTurn() {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.startCodex(at: directory, process: fixture("interrupt"))
    defer { session.stop() }
    session.send("hello")
    session.send("queued")
    session.send("steered")
    session.sendLastQueuedNow()
    eventually { session.nativeID != nil }
    session.interrupt()
    eventually { !session.isTurnActive }
    XCTAssertEqual(session.queuedMessages.map(\.text), ["queued"])
    XCTAssertTrue(session.transcript.string.contains("Interrupted"))
    XCTAssertTrue(session.isRunning)
  }

  @MainActor
  func testAnInterruptSentBeforeTheTurnIsLiveIsAskedAgain() {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.startCodex(at: directory, process: fixture("early"))
    defer { session.stop() }
    session.send("hello")
    eventually { session.nativeID != nil && session.isTurnActive }
    session.interrupt()
    eventually { !session.isTurnActive }
    XCTAssertTrue(session.transcript.string.contains("Interrupted"))
    XCTAssertTrue(session.isRunning)
  }

  /// Codex keeps a turn's model and effort for the turns after it, so "Default" after an override
  /// is named rather than left out — here off the catalog, since the thread opened overridden.
  @MainActor
  func testDefaultAfterAnOverrideNamesTheThreadsDefaults() {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.seedModels([
      AgentModel(
        value: "example", displayName: "Example", resolvedModel: "example",
        supportedEfforts: ["low", "medium", "high"]),
      AgentModel(
        value: "other", displayName: "Other", resolvedModel: "other", supportedEfforts: ["high"]),
    ])
    session.setModel("other")
    session.setEffort("high")
    session.startCodex(at: directory, process: fixture("sticky"))
    defer { session.stop() }
    session.send("hello")
    eventually { session.lastRecordUUID == "turn1" && !session.isTurnActive }
    session.setModel("default")
    session.setEffort("default")
    session.send("next")
    eventually { session.lastRecordUUID == "turn2" && !session.isTurnActive }
    XCTAssertTrue(session.isRunning)
  }

  @MainActor
  func testAccountFailureAndWriterConflictNeverChangeEnginesOrDiscardThePrompt() {
    CodexAvailability.shared.update(.available)
    for scenario in ["login", "busy"] {
      let session = AgentSession(worktreeID: UUID(), engine: .codex)
      session.startCodex(at: directory, process: fixture(scenario))
      session.send("hello")
      session.send("next")
      eventually { !session.hasLiveEngine }
      XCTAssertEqual(session.engine, .codex)
      XCTAssertEqual(session.queuedMessages.map(\.text), ["hello", "next"])
      XCTAssertTrue(
        session.transcript.string.contains(scenario == "login" ? "/login" : "active writer"))
      if scenario == "login" {
        XCTAssertEqual(session.state, .signedOut)
        session.send("later")
        XCTAssertEqual(session.queuedMessages.map(\.text), ["hello", "next", "later"])
        XCTAssertTrue(session.queuedMessages.allSatisfy(\.requiresExplicitSend))
      }
    }
  }

  @MainActor
  func testForkUsesNativeThreadAndHistoryIsPagedWithoutResuming() {
    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.codexFork = CodexSession.Fork(threadID: "source", through: "cut")
    session.startCodex(at: directory, process: fixture("fork"))
    defer { session.stop() }
    eventually { session.codexThread?.id == "native" }
    guard let thread = session.codexThread else { return }
    var ids: [String]?
    CodexHistory.read(thread: thread, directory: directory, process: fixture()) { result in
      ids = try? result.get().compactMap { $0["id"] as? String }
    }
    eventually { ids != nil }
    XCTAssertEqual(ids, ["turn1", "turn2"])
  }
}

extension CodexTests {

  @MainActor
  private final class SessionDrag: NSObject, NSDraggingInfo {
    let source: NSOutlineView
    init(source: NSOutlineView) { self.source = source }
    var draggingDestinationWindow: NSWindow? { source.window }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSource: Any? { source }
    let draggingSequenceNumber = 1
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(
      options: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
      searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
      using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
  }

  @MainActor
  func testDragMovesTheLiveCodexThreadAndRestoresOnlyTheNewNote() throws {
    CodexAvailability.shared.update(.available)
    let (space, from) = workspace()
    let target = directory.appendingPathComponent("other")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let to = space.addWorktree(target)
    let session = AgentSession(worktreeID: from.id, engine: .codex)
    space.sessions = [session]
    space.selectedSessionID = session.id
    let controller = WorkspaceWindowController(workspace: space)
    let window = try XCTUnwrap(controller.window)
    defer { window.close() }
    let rail = controller.railForTesting
    XCTAssertEqual(rail.moveRefusal?(session), "Start the session to move it.")
    session.startCodex(at: directory, process: fixture("move"))
    defer { session.stop() }
    XCTAssertNotNil(controller.moveRefusal(session))
    session.send("first")
    XCTAssertNotNil(controller.moveRefusal(session))
    eventually { session.lastRecordUUID == "turn1" }
    XCTAssertEqual(session.lastAnswer, from.url.path)
    XCTAssertTrue(session.setTags(["kept"]))
    session.codexSandbox = .readOnly
    session.codexSkills = [CodexSkill(name: "old", path: "/old/SKILL.md", description: "old")]
    space.saveNotes()
    let thread = try XCTUnwrap(session.codexThread)
    let pid = session.enginePID
    XCTAssertNil(controller.moveRefusal(session))
    XCTAssertTrue(
      controller.moveDestinations(for: session).contains {
        $0.checkouts.contains { $0.url.path == target.path }
      })
    rail.reload()
    let outline = rail.outlineViewForTesting
    let nodes = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? RailNode }
    let row = try XCTUnwrap(nodes.first { $0.session === session })
    let heading = try XCTUnwrap(
      nodes.first { $0.isRepositoryHeading && $0.repositoryID == to.repositoryID })
    let drag = SessionDrag(source: outline)
    defer { drag.draggingPasteboard.releaseGlobally() }
    let writer = try XCTUnwrap(rail.outlineView(outline, pasteboardWriterForItem: row))
    XCTAssertTrue(drag.draggingPasteboard.writeObjects([writer]))
    let on = NSOutlineViewDropOnItemIndex
    XCTAssertEqual(
      rail.outlineView(outline, validateDrop: drag, proposedItem: heading, proposedChildIndex: on),
      .move)
    XCTAssertTrue(rail.outlineView(outline, acceptDrop: drag, item: heading, childIndex: on))
    XCTAssertEqual(session.worktreeID, from.id)
    XCTAssertNotNil(controller.moveRefusal(session))
    session.send("after the drop")
    eventually { session.lastRecordUUID == "turn2" }
    XCTAssertEqual(session.lastAnswer, target.path)
    XCTAssertEqual(session.enginePID, pid)
    XCTAssertEqual(session.nativeID, thread.id)
    XCTAssertEqual(session.codexThread?.path, thread.path)
    XCTAssertEqual(session.codexThread?.cwd, target.path)
    XCTAssertEqual(session.lastKnownWorktree?.path, target.path)
    XCTAssertEqual(session.worktreeID, to.id)
    XCTAssertEqual(space.selectedSessionID, session.id)
    XCTAssertTrue(session.codexSkills.isEmpty)
    XCTAssertNil(space.notes.note(for: session.id, inRepository: from.repositoryID))
    let note = try XCTUnwrap(space.notes.note(for: session.id, inRepository: to.repositoryID))
    XCTAssertEqual(note.codex?.directory, target.path)
    XCTAssertEqual(note.codex?.thread, session.codexThread)
    XCTAssertEqual(note.tags, ["kept"])
    session.stop()
    eventually { !session.hasLiveEngine }
    let (restored, _) = workspace()
    let checkout = restored.addWorktree(target)
    restored.discoverSessions()
    let matches = restored.sessions.filter { $0.nativeID == thread.id }
    XCTAssertEqual(matches.map(\.id), [session.id])
    XCTAssertEqual(matches.first?.worktreeID, checkout.id)
    XCTAssertEqual(matches.first?.codexSandbox, .readOnly)
  }

  @MainActor
  func testCodexMoveBeforeFirstSendUsesTheDestinationAndChecksTheSavedCWD() throws {
    CodexAvailability.shared.update(.available)
    let (space, from) = workspace()
    let target = directory.appendingPathComponent("destination")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let to = space.addWorktree(target)
    let session = AgentSession(worktreeID: from.id, engine: .codex)
    space.sessions = [session]
    let controller = WorkspaceWindowController(workspace: space)
    let window = try XCTUnwrap(controller.window)
    defer { window.close() }
    session.startCodex(at: directory, process: fixture("moveQuiet"))
    defer { session.stop() }
    eventually { session.engineReadyToMove }
    controller.railForTesting.onMoveSession?(session, target)
    eventually { session.worktreeID == to.id }
    XCTAssertNil(session.nativeID)
    XCTAssertNil(space.note(for: session).codex)
    session.send("first at destination")
    eventually { session.lastRecordUUID == "turn1" }
    XCTAssertEqual(session.nativeID, "native")
    XCTAssertEqual(session.codexThread?.cwd, target.path)
    XCTAssertEqual(session.lastAnswer, target.path)
  }

  @MainActor
  func testCodexScratchRoundTripAndMissingDestination() throws {
    CodexAvailability.shared.update(.available)
    let (space, project) = workspace()
    let session = AgentSession(worktreeID: project.id, engine: .codex)
    space.sessions = [session]
    let controller = WorkspaceWindowController(workspace: space)
    let window = try XCTUnwrap(controller.window)
    defer { window.close() }
    session.startCodex(at: directory, process: fixture("move"))
    defer { session.stop() }
    session.send("first")
    eventually { session.lastRecordUUID == "turn1" }
    let thread = try XCTUnwrap(session.codexThread)
    let missing = directory.appendingPathComponent("gone")
    var failure: WorkingDirectoryChange?
    session.moveFolder(to: missing.path) { failure = $0 }
    guard case .rejected("not_found", _) = failure else {
      return XCTFail("A missing directory must never be sent to Codex.")
    }
    XCTAssertEqual(session.codexThread, thread)
    controller.moveToScratch(session)
    let scratch = try XCTUnwrap(space.worktrees.first { $0.repository.isScratch })
    defer { try? FileManager.default.removeItem(at: scratch.url) }
    eventually { session.worktreeID == scratch.id }
    XCTAssertEqual(session.codexThread?.cwd, scratch.url.path)
    XCTAssertEqual(session.nativeID, thread.id)
    controller.moveFolder(session, to: project.url)
    eventually { session.worktreeID == project.id }
    XCTAssertEqual(session.codexThread, thread)
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.url.path))
    XCTAssertFalse(space.repositories.contains { $0.isScratch })
  }

  @MainActor
  func testCodexMoveAcrossWindowsCannotBeDuplicatedByDiscovery() throws {
    CodexAvailability.shared.update(.available)
    let (space, from) = workspace()
    let receiving = Workspace()
    receiving.notes = space.notes
    let target = directory.appendingPathComponent("another window")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let to = receiving.addWorktree(target)
    let session = AgentSession(worktreeID: from.id, engine: .codex)
    space.sessions = [session]
    let source = WorkspaceWindowController(workspace: space)
    let sourceWindow = try XCTUnwrap(source.window)
    defer { sourceWindow.close() }
    let holder = WorkspaceWindowController(workspace: receiving)
    let holderWindow = try XCTUnwrap(holder.window)
    defer { holderWindow.close() }
    session.startCodex(at: directory, process: fixture("move"))
    defer { session.stop() }
    session.send("first")
    eventually { session.lastRecordUUID == "turn1" }
    space.saveNotes()
    var thread = try XCTUnwrap(session.codexThread)
    thread.cwd = target.path
    let page = [
      CodexCatalog.Entry(thread: thread, updated: Date(), instructed: nil, hasName: false)
    ]
    source.railForTesting.onMoveSession?(session, target)
    XCTAssertFalse(receiving.mergeCodexThreads(page))
    XCTAssertTrue(receiving.sessions.isEmpty)
    eventually { receiving.session(id: session.id) === session }
    XCTAssertFalse(receiving.mergeCodexThreads(page))
    XCTAssertTrue(space.sessions.isEmpty)
    XCTAssertTrue(receiving.incomingCodexThreads.isEmpty)
    XCTAssertEqual(receiving.sessions.count, 1)
    XCTAssertEqual(session.worktreeID, to.id)
    XCTAssertEqual(session.codexThread, thread)
    XCTAssertNil(space.notes.note(for: session.id, inRepository: from.repositoryID))
    XCTAssertEqual(receiving.note(for: session).codex?.thread, thread)
  }

  @MainActor
  func testCodexFailedMovesLeaveTheThreadAndInputAtTheSource() throws {
    CodexAvailability.shared.update(.available)
    for scenario in ["moveReject", "moveIgnored", "moveExit"] {
      let (space, from) = workspace()
      let target = directory.appendingPathComponent(scenario)
      try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
      space.addWorktree(target)
      let session = AgentSession(worktreeID: from.id, engine: .codex)
      space.sessions = [session]
      let controller = WorkspaceWindowController(workspace: space)
      let window = try XCTUnwrap(controller.window)
      defer { window.close() }
      session.startCodex(at: directory, process: fixture(scenario))
      defer { session.stop() }
      session.send("first")
      eventually { session.lastRecordUUID == "turn1" }
      let thread = try XCTUnwrap(session.codexThread)
      space.saveNotes()
      controller.moveFolder(session, to: target)
      session.send("only in the destination")
      eventually { session.transcript.string.contains("The session was not moved") }
      XCTAssertEqual(session.codexThread, thread, scenario)
      XCTAssertEqual(session.worktreeID, from.id, scenario)
      XCTAssertEqual(session.queuedMessages.map(\.text), ["only in the destination"], scenario)
      XCTAssertTrue(session.queuedMessages.allSatisfy(\.requiresExplicitSend))
      XCTAssertEqual(space.note(for: session).codex?.directory, from.url.path)
      XCTAssertNil(space.notes.note(for: session.id, inRepository: target.path))
      XCTAssertTrue(space.incomingCodexThreads.isEmpty)
      if scenario != "moveExit" {
        XCTAssertTrue(session.isRunning)
        XCTAssertNil(controller.moveRefusal(session))
      }
    }
  }

  @MainActor
  func testNativeDeleteFailureDoesNotDiscardNotesOrRow() throws {
    let (workspace, tree) = workspace()
    let session = AgentSession(worktreeID: tree.id, engine: .codex)
    session.codexThread = CodexThread(id: "native", cwd: directory.path)
    workspace.sessions = [session]
    workspace.saveNotes()
    XCTAssertFalse(workspace.deleteSession(session))
    CodexAvailability.shared.update(.available)
    var complete: ((Bool) -> Void)?
    workspace.deleteCodexThread = { thread, url, done in
      XCTAssertEqual(thread.id, "native")
      XCTAssertEqual(url.path, self.directory.path)
      complete = done
    }
    XCTAssertTrue(workspace.deleteSession(session))
    XCTAssertFalse(session.canStart)
    XCTAssertFalse(session.canRestart)
    guard case .error = ExternalMCP.send("test", to: session, from: nil, reattaching: nil)
    else { return XCTFail("A session pending deletion accepted an external message.") }
    XCTAssertFalse(workspace.deleteSession(session))
    XCTAssertTrue(workspace.sessions.contains { $0 === session })
    complete?(false)
    XCTAssertTrue(session.canStart)
    XCTAssertEqual(workspace.notes.codexSessions(inRepository: tree.repositoryID).count, 1)
    XCTAssertTrue(workspace.deleteSession(session))
    complete?(true)
    complete = nil
    XCTAssertTrue(workspace.sessions.isEmpty)
    XCTAssertTrue(workspace.notes.codexSessions(inRepository: tree.repositoryID).isEmpty)
  }

  @MainActor
  func testLocalPreviewReadsOnlyVisibleMessagesOfTheKnownThread() throws {
    let path = directory.appendingPathComponent("rollout.jsonl")
    let log = #"""
      {"type":"session_meta","payload":{"id":"native"}}
      {"type":"event_msg","payload":{"type":"task_started","turn_id":"turn","started_at":1000}}
      {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"injected"}]}}
      {"type":"event_msg","payload":{"type":"item_completed","turn_id":"turn","item":{"type":"UserMessage","content":[{"type":"text","text":"written"}]}}}
      {"type":"event_msg","payload":{"type":"item_completed","turn_id":"turn","item":{"type":"ImageView","id":"v","path":"/tmp/example.png"}}}
      {"type":"event_msg","payload":{"type":"item_completed","turn_id":"turn","item":{"type":"AgentMessage","content":[{"type":"Text","text":"answer"}]}}}
      {"type":"event_msg","payload":{"type":"task_complete"}}
      """#
    try log.write(to: path, atomically: true, encoding: .utf8)
    let native = CodexThread(id: "native", cwd: directory.path, path: path.path)
    let other = CodexThread(id: "other", cwd: directory.path, path: path.path)
    XCTAssertNil(CodexHistory.localTurns(other))
    let history = CodexHistory.snapshot(turns: try XCTUnwrap(CodexHistory.localTurns(native)))
    XCTAssertEqual(history.records.count, 2)
    let preview = try XCTUnwrap(CodexHistory.localTurns(native, includeImageViews: true))
    let viewed = CodexHistory.snapshot(turns: preview).records.compactMap(\.viewedImage)
    XCTAssertEqual(viewed.map(\.path), ["/tmp/example.png"])
    XCTAssertEqual(history.lastAnswer, "answer")
    XCTAssertEqual(PromptHistory.read(worktrees: [], codexThreads: [native]), ["written"])
    XCTAssertFalse(SessionRailViewController.gateText(history.records).contains("injected"))
    let session = AgentSession(worktreeID: UUID(), isDetached: true, engine: .codex)
    session.codexThread = native
    session.note("External message")
    session.loadHistoryIfNeeded(at: directory)
    eventually { session.lastAnswer == "answer" }
    let rendered = session.transcript.string
    XCTAssertTrue(rendered.contains("written"))
    XCTAssertTrue(rendered.contains("View image"))
    XCTAssertTrue(rendered.contains("External message"))
    XCTAssertTrue(rendered.contains("Offline preview"))
    XCTAssertFalse(rendered.contains("injected"))
    XCTAssertFalse(session.hasLiveEngine)
  }

  func testApprovalUsesTheQuestionOnceAndKeepsCommandAndScope() throws {
    let method = "item/commandExecution/requestApproval"
    let request = try XCTUnwrap(
      CodexDecision(
        id: "one", method: method,
        params: [
          "reason": " \nビルドを実行しますか？\n", "command": "make test", "cwd": "/tmp/example",
          "additionalPermissions": ["network": ["enabled": true]],
        ]))
    XCTAssertEqual(request.title, "ビルドを実行しますか？")
    XCTAssertFalse(request.detail.contains(request.title))
    XCTAssertTrue(request.detail.hasPrefix("/tmp/example\nmake test\n"))
    XCTAssertTrue(request.detail.contains("network"))
  }

  /// Worded as Claude Code's retry note, and said once a turn however many attempts follow.
  func testARetryIsNotedOnceATurnAsClaudeCodesIs() {
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.applyCodex("turn/started", ["turnId": "t1"])
    for _ in 0..<3 {
      session.applyCodex("error", ["error": ["message": "stream disconnected"], "willRetry": true])
    }
    let text = session.transcript.string
    XCTAssertEqual(text.components(separatedBy: "— retrying…").count - 1, 1)
    XCTAssertTrue(text.contains("The request failed (stream disconnected) — retrying…"))
    session.applyCodex("turn/completed", ["turn": ["id": "t1", "status": "completed"]])
    session.applyCodex("turn/started", ["turnId": "t2"])
    session.applyCodex("error", ["error": ["message": "again"], "willRetry": true])
    XCTAssertTrue(session.transcript.string.contains("The request failed (again) — retrying…"))
  }

  func testLimitsOnDecisionsAndOnHostTools() throws {
    for reason in [NSNull(), "  \n"] as [Any] {
      let command = try XCTUnwrap(
        CodexDecision(
          id: 2, method: "item/commandExecution/requestApproval",
          params: ["reason": reason, "command": "pwd"]))
      XCTAssertEqual(command.title, "Allow this Codex command?")
      XCTAssertEqual(command.toolName, "Command")
      XCTAssertEqual(command.detail, "pwd")
      XCTAssertEqual(command.reply(allow: true)["decision"] as? String, "accept")
      XCTAssertEqual(command.reply(allow: false)["decision"] as? String, "decline")
    }
    let network = try XCTUnwrap(
      CodexDecision(
        id: "network", method: "item/commandExecution/requestApproval",
        params: ["networkApprovalContext": ["host": "example.com"]]))
    XCTAssertEqual(network.title, "Allow Codex network access?")
    XCTAssertEqual(network.toolName, "Network access")
    XCTAssertTrue(network.detail.contains("example.com"))
    let unavailable = CodexDecision(
      id: 1, method: "item/commandExecution/requestApproval",
      params: ["command": "echo", "availableDecisions": ["acceptForSession", "cancel"]])
    XCTAssertNil(unavailable)
    let secret = CodexDecision(
      id: "id", method: "item/tool/requestUserInput",
      params: ["questions": [["id": "one", "question": "secret", "isSecret": true]]])
    XCTAssertNil(secret)
    let request = try XCTUnwrap(
      CodexDecision(
        id: "id", method: "item/permissions/requestApproval",
        params: ["permissions": ["network": ["enabled": true], "fileSystem": NSNull()]]))
    XCTAssertEqual(request.toolName, "Permissions")
    XCTAssertEqual(request.reply(allow: true)["scope"] as? String, "turn")
    XCTAssertEqual((request.reply(allow: true)["permissions"] as? [String: Any])?.count, 1)
    XCTAssertEqual((request.reply(allow: false)["permissions"] as? [String: Any])?.count, 0)
    XCTAssertNil(
      CodexTools.call(["callId": "call", "tool": "hukan_delete_sessions", "arguments": [:]]))
    XCTAssertNil(
      CodexTools.call([
        "callId": "call", "namespace": "other", "tool": "hukan_set_tags", "arguments": [:],
      ]))
    let name = "hukan_set_tags"
    let tags = CodexTools.call(["callId": "call", "tool": name, "arguments": ["tags": ["review"]]])
    XCTAssertEqual(tags?.name, HukanMCP.setTagsTool)
  }

  /// A reader has no way to start a thread in this fixture. Only the index, skills
  /// and paged history are available. One lock survives its writer's exit.
  @MainActor
  func testFirstOpenDuringAnExternalTurnKeepsTheCompletedPrefix() throws {
    CodexAvailability.shared.update(.available)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
      "-u", "-c",
      #"""
      import json,sys
      def turn(id,text,done=True):
          args=dict(scope='first_task',items=[dict(content=str(i),status='pending') for i in range(4)]) if id=='a' else dict(advance=True)
          return dict(id=id,status='completed' if done else 'inProgress',
                      items=[dict(type='dynamicToolCall',tool='hukan_update_plan',id='plan'+id,
                                  arguments=args,success=True),dict(type='agentMessage',text=text)])
      count=0
      for line in sys.stdin:
          m=json.loads(line)
          if m['method']=='initialized': continue
          result={}
          if m['method']=='thread/turns/list':
              count+=1
              if count==1:
                  assert m['params']['sortDirection']=='asc'
                  result=dict(data=[turn('a','earlier'),turn('b','writing',False)])
              elif count==2:
                  assert m['params']['sortDirection']=='desc'
                  result=dict(data=[turn('c','working',False),turn('b','saved'),turn('a','earlier')])
              else:
                  assert m['params']['sortDirection']=='desc'
                  result=dict(data=[turn('c','finished'),turn('b','saved')])
          elif m['method']=='account/usage/read':
              assert m['params']==dict(threadId='busy') and count==3
              result=dict(threadUsage=dict(threadId='busy',estimatedUsageCreditsMicros=2300000,
                          groups=[dict(model='test',totalTokens=50),dict(model='test',totalTokens=40)]))
          else: assert m['method']=='initialize'
          print(json.dumps(dict(id=m['id'],result=result)))
      """#,
    ]
    let reader = CodexServer(directory: directory, process: process)
    var ready = false
    try reader.start { result in ready = (try? result.get()) != nil }
    defer { reader.terminate() }
    eventually { ready }
    let row = AgentSession(worktreeID: UUID(), isDetached: true, engine: .codex)
    row.codexThread = CodexThread(id: "busy", cwd: directory.path)
    row.codexReader = reader
    row.codexWriterPresent = true
    var reloads = 0
    var replacements = 0
    row.onReload = { reloads += 1 }
    row.onReplace = { _, _ in replacements += 1 }
    row.loadHistoryIfNeeded(at: directory)
    eventually { row.transcript.string.contains("writing") }
    XCTAssertNil(row.lastRecordUUID)
    XCTAssertEqual(row.listedTasks.map(\.status), [.inProgress, .pending, .pending, .pending])
    row.codexHistoryChanged()
    eventually { row.transcript.string.contains("working") }
    XCTAssertFalse(row.transcript.string.contains("writing"))
    XCTAssertEqual(row.listedTasks.map(\.status), [.completed, .inProgress, .pending, .pending])
    row.codexHistoryChanged()
    eventually { row.lastRecordUUID == "c" && row.codexCostReport != nil }
    XCTAssertNil(row.costUSD)
    XCTAssertEqual(RunningColumnViewController.costDisplay(row).label, "2.30 cr")
    XCTAssertTrue(
      RunningColumnViewController.costDisplay(row).tooltip?.contains("test · 90 tokens") == true)
    XCTAssertEqual(row.listedTasks.map(\.status), [.completed, .completed, .pending, .pending])
    XCTAssertFalse(row.transcript.string.contains("working"))
    for part in ["earlier", "saved", "finished"] {
      XCTAssertEqual(row.transcript.string.components(separatedBy: part).count, 2)
    }
    XCTAssertEqual(reloads, 1)
    XCTAssertEqual(replacements, 2)
    XCTAssertFalse(row.hasLiveEngine)
  }

  @MainActor
  func testExternalCodexRowsFollowHistoryWithoutTakingTheWriter() throws {
    let (workspace, tree) = workspace()
    let local = AgentSession(worktreeID: tree.id, engine: .codex)
    local.draft = "keep this"
    local.title = "Existing title"
    local.codexThread = CodexThread(id: "local", cwd: directory.path)
    // A pre-upgrade window has names but no supported effort levels.
    local.seedModels([AgentModel(value: "example", displayName: "Sample", resolvedModel: "example")]
    )
    local.effort = "high"
    workspace.sessions = [local]
    let home = directory.appendingPathComponent(".codex")
    let log = home.appendingPathComponent("sessions/external.jsonl")
    let locks = home.appendingPathComponent("thread-writer-locks")
    try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
    let file = locks.appendingPathComponent("external.lock")
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    holder.arguments = [
      "-c",
      "import sys, fcntl, time; f=open(sys.argv[1],'w'); fcntl.flock(f,fcntl.LOCK_EX); time.sleep(30)",
      file.path,
    ]
    try holder.run()
    defer { if holder.isRunning { holder.terminate() } }
    eventually { CodexCatalog.hasWriter(file) }
    let reader = Process()
    reader.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    reader.arguments = [
      "-u", "-c",
      #"""
      import json, pathlib, sys
      root = sys.argv[1]
      home = pathlib.Path(root) / '.codex'
      log = home / 'sessions' / 'external.jsonl'
      changed = False
      def answer(**params): print(json.dumps(dict(id=m['id'],result=params)))
      def entry(id, **kw):
          item=dict(id=id, cwd=root, sessionId='family', source='cli',
                    preview='preview', updatedAt=1900000000)
          item.update(kw)
          return item
      def turn(id, text, status='completed'):
          return dict(id=id, status=status, items=[
              dict(type='userMessage',content=[dict(type='text',text='question '+id)]),
              dict(type='agentMessage',phase='final_answer',text=text)])
      for line in sys.stdin:
          m=json.loads(line)
          method=m['method']
          p=m.get('params',{})
          if method=='initialize': answer(codexHome=str(home))
          elif method=='initialized': pass
          elif method=='account/rateLimits/read':
              assert 'threadId' not in p
              answer(rateLimits=dict(primary=dict(usedPercent=18,windowDurationMins=10080)))
          elif method=='account/usage/read':
              assert p==dict(threadId='external')
              answer(threadUsage=dict(threadId='external',estimatedUsageUsdMicros=500000 if changed else 250000))
          elif method=='model/list':
              assert p['modelProvider']=='provider-for-local'
              if 'cursor' not in p:
                  answer(data=[dict(model='hidden',hidden=True)],nextCursor='levels')
              else:
                  assert p['cursor']=='levels'
                  answer(data=[dict(model='example',displayName='Sample',
                               supportedReasoningEfforts=[dict(reasoningEffort=v) for v in ('medium','high')])])
          elif method=='skills/list':
              assert p['cwds']==[root]
              assert p['forceReload']==changed
              skills=[dict(name='hidden',enabled=False,path='/hidden'),
                      dict(name='new' if changed else 'example',enabled=True,path='/skill',description='Example'),
                      dict(name='new' if changed else 'example',enabled=True,path='/duplicate')]
              answer(data=[dict(cwd='/other',skills=[]),dict(cwd=root,skills=skills)])
          elif method=='thread/list':
              assert set(p['cwd'])=={root,str(pathlib.Path(root).resolve())}
              assert p['currentAccountOnly']
              assert 'vscode' in p['sourceKinds'] and p['useStateDbOnly']
              if p['archived']:
                  answer(data=[])
              elif 'cursor' not in p:
                  answer(data=[entry('local',model='example',modelProvider='provider-for-local'),
                               entry('other',cwd=root+'/nested'),
                               entry('agent',source='subAgent'),entry('child',parentThreadId='local'),
                               entry('run',source='exec'),entry('aside',threadSource='tui_side_chat'),
                               entry('temporary',ephemeral=True)],nextCursor='next')
              else:
                  assert p['cursor']=='next'
                  answer(data=[entry('external',name='Named',source='vscode',originator='codex-tui',
                                     recencyAt=1899999990,status=dict(type='notLoaded'),
                                     cwd=str(pathlib.Path(root).resolve()),path=str(log)),entry('external')])
          elif method=='thread/turns/list':
              assert p['threadId']=='external'
              state=log.read_text() if log.exists() else ''
              first=turn('first','saved')
              if not state:
                  answer(data=[first])
                  continue
              assert p['sortDirection']=='desc'
              if state=='inProgress':
                  answer(data=[turn('second','partial',state),first])
              elif state=='completed':
                  if not changed:
                      changed=True
                      print(json.dumps(dict(method='skills/changed',params={})))
                  if 'cursor' in p: answer(data=[first])
                  else: answer(data=[turn('second','final')],nextCursor='old')
              elif state=='rewritten':
                  answer(data=[turn('third','replacement')])
          else: raise AssertionError(m)
      """#, directory.path,
    ]
    CodexAvailability.shared.update(.available)
    workspace.codexReaderProcess = { reader }
    var usage: CodexUsage?
    workspace.onCodexAccountUsage = { usage = $0 }
    workspace.syncCodexDiscovery()
    defer { workspace.codexDiscovery = nil }
    eventually { workspace.sessions.count == 2 && local.codexSkills.count == 1 && usage != nil }
    XCTAssertEqual(usage?.pools["codex"]?.primary?.percent, 18)
    XCTAssertTrue(workspace.selectedSession === local)
    XCTAssertEqual(local.draft, "keep this")
    XCTAssertEqual(local.title, "Existing title")
    eventually { local.codexEffortChoices == ["medium", "high"] }
    XCTAssertEqual(local.availableModels.map(\.value), ["example"])
    XCTAssertEqual(local.model, "default")
    XCTAssertEqual(local.currentModel, "example")
    XCTAssertEqual(local.effort, "high")
    XCTAssertFalse(local.hasLiveEngine)
    let row = try XCTUnwrap(workspace.sessions.first { $0.nativeID == "external" })
    XCTAssertEqual(row.title, "Named")
    XCTAssertEqual(row.lastInstructedAt, Date(timeIntervalSince1970: 1_899_999_990))
    XCTAssertTrue(row.isHeldElsewhere)
    XCTAssertNil(row.heldByPID)
    XCTAssertFalse(row.canStart)
    XCTAssertFalse(row.canRestart)
    XCTAssertFalse(workspace.deleteSession(row))
    XCTAssertEqual(local.codexSkills.map(\.name), ["example"])
    var started = false
    row.onNeedsStart = { started = true }
    row.send("must not be sent")
    XCTAssertFalse(started)
    XCTAssertFalse(row.hasLiveEngine)
    XCTAssertTrue(row.transcript.string.isEmpty)
    workspace.selectedSessionID = row.id
    let discovery = try XCTUnwrap(workspace.codexDiscovery)
    discovery.prepare(row)
    row.onReload = {}
    row.loadHistoryIfNeeded(at: directory)
    eventually { row.lastRecordUUID == "first" && row.costUSD == 0.25 }
    func update(_ state: String) throws {
      try state.write(to: log, atomically: true, encoding: .utf8)
      discovery.changed([log.path])
    }
    try update("inProgress")
    eventually { row.transcript.string.contains("partial") }
    try update("completed")
    eventually { row.lastRecordUUID == "second" && row.codexSkills.first?.name == "new" }
    eventually { row.costUSD == 0.50 }
    XCTAssertFalse(row.transcript.string.contains("partial"))
    XCTAssertEqual(row.transcript.string.components(separatedBy: "question first").count, 2)
    XCTAssertEqual(row.transcript.string.components(separatedBy: "question second").count, 2)
    XCTAssertEqual(row.lastAnswer, "final")
    row.onReload = nil
    try update("rewritten")
    XCTAssertEqual(row.lastRecordUUID, "second")
    row.onReload = {}
    row.loadHistoryIfNeeded(at: directory)
    eventually { row.lastRecordUUID == "third" }
    XCTAssertEqual(row.lastAnswer, "replacement")
    XCTAssertFalse(row.transcript.string.contains("question first"))
    holder.terminate()
    eventually { !row.isHeldElsewhere }
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    XCTAssertTrue(row.canStart)
    XCTAssertTrue(row.canDelete)
    XCTAssertFalse(row.hasLiveEngine)
    workspace.saveNotes()
    let restored = workspace.notes.codexSessions(inRepository: tree.repositoryID)
    XCTAssertEqual(restored[row.id]?.thread?.id, "external")
  }

  /// Optional real protocol smoke test. Both the CLI's home and the Responses endpoint are
  /// disposable. No user account, user transcript or model service participates.
  @MainActor
  func testInstalledCodexAgainstLocalResponses() throws {
    guard let executable = ProcessInfo.processInfo.environment["HUKAN_TEST_CODEX"] else {
      throw XCTSkip(
        "Set TEST_RUNNER_HUKAN_TEST_CODEX to a Codex executable to run the CLI smoke test.")
    }
    let stub = Process()
    stub.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    stub.arguments = [
      "-u", "-c",
      #"""
      import http.server, json, uuid
      class Stub(http.server.BaseHTTPRequestHandler):
          calls = [
              ('hukan_set_tags',dict(tags=['live'])),
              ('hukan_update_plan',dict(scope='first_task',items=[
                  dict(content='Read',status='in_progress'),dict(content='Review',status='pending')])),
              ('get_usage',{}),
              ('hukan_wrap_up',dict(recap='Ready for review. Checked locally.')),
          ]
          asked_aside = False
          requested_pwd = False
          def log_message(self,*args): pass
          def do_POST(self):
              request=json.loads(self.rfile.read(int(self.headers.get('Content-Length','0'))))
              rid='resp_'+uuid.uuid4().hex
              events=[dict(type='response.created', response=dict(id=rid))]
              aside=any(part.get('text')=='temporary question' for msg in request['input'] if msg.get('role')=='user'
                        for part in msg.get('content',[]) if isinstance(part,dict))
              if Stub.calls or (aside and not Stub.asked_aside):
                  if aside:
                      Stub.asked_aside=True
                      name,arguments='hukan_set_tags',dict(tags=['should not work'])
                  else:
                      name,arguments=Stub.calls.pop(0)
                  key=uuid.uuid4().hex
                  item=dict(type='function_call',id='fc_'+key,call_id='call_'+key,status='completed',
                            name=name,arguments=json.dumps(arguments))
                  if name=='get_usage':
                      # A deferred tool may be callable by name but invisible to the model.
                      offered={t['name'] for group in request.get('tools',[]) if group.get('name')=='hukan'
                               for t in group.get('tools',[])}
                      if {'get_usage','list_sessions','browser_open','vm_list','get_window_layout'} <= offered:
                          item['namespace']='hukan'
                  events.append(dict(type='response.output_item.added',output_index=0,
                                     item=dict(item,status='in_progress',arguments='')))
              elif not Stub.requested_pwd and any(
                  part.get('text')=='three' for msg in request['input'] if msg.get('role')=='user'
                  for part in msg.get('content',[]) if isinstance(part,dict)):
                  Stub.requested_pwd=True
                  item=dict(type='function_call',id='fc_pwd',call_id='call_pwd',status='completed',
                            name='exec_command',arguments=json.dumps(dict(cmd='/bin/pwd',login=False)))
                  events.append(dict(type='response.output_item.added',output_index=0,
                                     item=dict(item,status='in_progress',arguments='')))
              else:
                  text=next((str(msg.get('output')) for msg in request['input']
                             if msg.get('type')=='function_call_output' and msg.get('call_id')=='call_pwd'),
                            'Local answer')
                  if any(msg.get('type')=='function_call_output' and msg.get('name')=='peer_report'
                         and msg.get('output')=='Test side report' for msg in request['input']):
                      text='Received a report'
                  if any('Held side report' in str(part.get('text')) for msg in request['input']
                         if msg.get('role')=='user' for part in msg.get('content',[])
                         if isinstance(part,dict)):
                      text='Read a held report'
                  mid='msg_'+uuid.uuid4().hex
                  item=dict(id=mid,type='message',role='assistant',phase='final_answer',status='completed',
                            content=[dict(type='output_text',text=text,annotations=[])])
                  events.extend([
                      dict(type='response.output_item.added',output_index=0,item=dict(item,status='in_progress',content=[])),
                      dict(type='response.output_text.delta',output_index=0,content_index=0,item_id=mid,delta=text)])
              events.extend([
                  dict(type='response.output_item.done', output_index=0, item=item),
                  dict(type='response.completed', response=dict(id=rid,status='completed',output=[item],
                       usage=dict(input_tokens=10,output_tokens=2,total_tokens=12)))])
              raw=''.join('event: '+e['type']+'\ndata: '+json.dumps(e)+'\n\n' for e in events).encode()
              self.send_response(200)
              self.send_header('Content-Type','text/event-stream')
              self.send_header('Content-Length',str(len(raw)))
              self.end_headers()
              self.wfile.write(raw)
      server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Stub)
      print(server.server_port)
      server.serve_forever()
      """#,
    ]
    let output = Pipe()
    stub.standardOutput = output
    try stub.run()
    defer { if stub.isRunning { stub.terminate() } }
    let port = try XCTUnwrap(
      Int(
        String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
          .trimmingCharacters(in: .whitespacesAndNewlines)))
    let home = directory.appendingPathComponent(".codex")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let skill = home.appendingPathComponent("skills/hukan-smoke")
    try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
    try "---\nname: hukan-smoke\ndescription: A test skill\n---\nSay hello.\n"
      .write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    try """
    cli_auth_credentials_store = "file"
    model = "gpt-5.4"
    model_provider = "local_test"
    check_for_update_on_startup = false
    web_search = "disabled"
    [features]
    plugins = false
    [analytics]
    enabled = false
    [model_providers.local_test]
    name = "local_test"
    base_url = "http://127.0.0.1:\(port)/v1"
    wire_api = "responses"
    request_max_retries = 0
    stream_max_retries = 0
    requires_openai_auth = false
    """.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    var processes: [Process] = []
    defer { eventually { !processes.contains(where: \.isRunning) } }
    func cli() -> Process {
      let process = Process()
      processes.append(process)
      process.executableURL = URL(fileURLWithPath: executable)
      process.arguments = ["app-server"]
      process.environment = [
        "HOME": directory.path, "CODEX_HOME": home.path, "TMPDIR": directory.path,
        "SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
        "USER": "test", "LANG": "en_US.UTF-8",
      ]
      process.currentDirectoryURL = directory
      return process
    }

    CodexAvailability.shared.update(.available)
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    defer { session.stop() }
    var turns = 0
    session.onTurnEnded = { _, _ in turns += 1 }
    var receivedUsage = false
    session.onBrowserTool = { call, done in
      receivedUsage = call.server == SessionManagementMCP.serverName && call.name == "get_usage"
      done(.text("OK"))
    }
    session.startCodex(at: directory, process: cli())
    session.codexSandbox = .readOnly
    session.send("one")
    eventually { turns == 1 || !session.hasLiveEngine }
    XCTAssertEqual(session.tags, ["live"], session.transcript.string)
    XCTAssertTrue(receivedUsage, session.transcript.string)
    XCTAssertEqual(session.listedTasks.map(\.status), [.completed, .completed])
    XCTAssertEqual(session.turnWrapUp?.status, "Ready for review.")
    XCTAssertEqual(session.lastAnswer, "Local answer", session.transcript.string)
    let thread = try XCTUnwrap(session.codexThread)
    let first = try XCTUnwrap(session.lastRecordUUID)
    eventually { CodexHistory.preview(thread)?.wrapUp.shown?.status == "Ready for review." }
    let firstCost = try XCTUnwrap(session.costUSD)
    XCTAssertGreaterThan(firstCost, 0)
    XCTAssertEqual(session.cost, CodexHistory.usage(thread)?.cost)
    var suggestion: String?
    session.suggestTitle { suggestion = $0 }
    eventually { suggestion != nil }
    XCTAssertEqual(suggestion, "Local answer")
    XCTAssertEqual(session.lastRecordUUID, first)
    let aside = AgentSession(worktreeID: session.worktreeID, sideChatOf: session.id, engine: .codex)
    defer { aside.stop() }
    aside.codexSandbox = .readOnly
    aside.codexFork = .init(threadID: thread.id)
    aside.startCodex(at: directory, process: cli())
    aside.send("temporary question")
    eventually { aside.lastRecordUUID != nil || !aside.hasLiveEngine }
    XCTAssertEqual(aside.lastAnswer, "Local answer", aside.transcript.string)
    XCTAssertLessThan(try XCTUnwrap(aside.costUSD), firstCost)
    XCTAssertEqual(session.costUSD, firstCost)
    XCTAssertTrue(aside.tags.isEmpty)
    XCTAssertNil(aside.nativeID)
    XCTAssertNil(aside.pendingApproval)
    XCTAssertEqual(session.lastRecordUUID, first)
    aside.stop()
    eventually { !aside.hasLiveEngine }
    let (browser, _) = workspace()
    browser.codexReaderProcess = { cli() }
    browser.syncCodexDiscovery()
    defer { browser.codexDiscovery = nil }
    eventually { browser.selectedSession?.nativeID == thread.id }
    let external = try XCTUnwrap(browser.selectedSession)
    XCTAssertTrue(external.isHeldElsewhere)
    XCTAssertFalse(external.canStart)
    browser.codexDiscovery?.prepare(external)
    external.onReload = {}
    external.loadHistoryIfNeeded(at: directory)
    eventually {
      external.lastRecordUUID == first && external.codexSkills.contains { $0.name == "hukan-smoke" }
    }
    XCTAssertEqual(external.lastAnswer, "Local answer")
    XCTAssertEqual(external.cost, session.cost)
    XCTAssertEqual(external.listedTasks.map(\.status), [.completed, .completed])
    XCTAssertEqual(external.turnWrapUp?.status, "Ready for review.")
    XCTAssertFalse(external.hasLiveEngine)
    session.stop()
    eventually { !session.hasLiveEngine && !external.isHeldElsewhere }
    session.startCodex(at: directory, process: cli())
    session.codexSandbox = .workspaceWrite
    session.send("two")
    eventually { turns == 2 || !session.hasLiveEngine }
    XCTAssertEqual(session.nativeID, thread.id)
    eventually { external.lastRecordUUID == session.lastRecordUUID && external.isHeldElsewhere }
    XCTAssertGreaterThan(try XCTUnwrap(session.costUSD), firstCost)
    eventually { external.cost == session.cost }
    XCTAssertEqual(external.transcript.string.components(separatedBy: "Local answer").count, 3)
    XCTAssertEqual(browser.sessions.count, 1)
    session.stop()
    eventually { !session.hasLiveEngine && external.canStart }
    var saved: CodexHistory.Snapshot?
    CodexHistory.read(thread: thread, directory: directory, process: cli()) { result in
      switch result {
      case .failure(let failure): XCTFail(failure.message)
      case .success(let history): saved = CodexHistory.snapshot(turns: history)
      }
    }
    eventually { saved != nil }
    XCTAssertEqual(saved?.records.count, 6, session.transcript.string)
    XCTAssertEqual(saved?.lastAnswer, "Local answer")
    XCTAssertNotNil(CodexHistory.localTurns(thread))

    let branch = AgentSession(worktreeID: session.worktreeID, engine: .codex)
    defer { branch.stop() }
    branch.codexFork = CodexSession.Fork(threadID: thread.id, through: first)
    branch.seedForkedConversation(NSAttributedString(string: "first"), anchor: first)
    branch.startCodex(at: directory, process: cli())
    eventually { branch.nativeID != nil || !branch.hasLiveEngine }
    let fork = try XCTUnwrap(branch.codexThread, branch.transcript.string)
    eventually { branch.turnWrapUp?.status == "Ready for review." }
    XCTAssertEqual(branch.listedTasks.map(\.status), [.completed, .completed])
    XCTAssertNotEqual(fork.id, thread.id)
    branch.stop()
    eventually { !branch.hasLiveEngine }
    var inherited: [String]?
    CodexHistory.read(thread: fork, directory: directory, process: cli()) { result in
      switch result {
      case .failure(let failure): XCTFail(failure.message)
      case .success(let history): inherited = history.compactMap { $0["id"] as? String }
      }
    }
    eventually { inherited != nil }
    XCTAssertEqual(inherited, [first])
    branch.startCodex(at: directory, process: cli())
    branch.deliverReports("Test side report", shown: "Review finished")
    eventually { !branch.isTurnActive }
    XCTAssertEqual(branch.lastAnswer, "Received a report", branch.transcript.string)
    XCTAssertLessThan(try XCTUnwrap(branch.costUSD), firstCost)
    eventually { CodexHistory.usage(fork)?.cost == branch.cost }
    XCTAssertFalse(branch.turnInput.mayStartSessions)
    // A note kept for the person's next message is in the thread when that message is answered,
    // and opened no turn of its own.
    var branchTurns = 0
    branch.onTurnEnded = { _, _ in branchTurns += 1 }
    branch.sideNotes = [
      SideNote(
        sessionID: UUID(), title: "Review", report: "Held side report", failed: false, quiet: true)
    ]
    branch.send("what now")
    eventually { branchTurns == 1 || !branch.hasLiveEngine }
    XCTAssertEqual(branch.lastAnswer, "Read a held report", branch.transcript.string)
    XCTAssertTrue(branch.sideNotes.isEmpty)
    XCTAssertTrue(branch.turnInput.mayStartSessions)
    branch.stop()
    eventually { !branch.hasLiveEngine }

    // External automation can send to a restored row before the reader has
    // ever selected it. Include both of the fork's own turns exactly once.
    let cold = AgentSession(worktreeID: session.worktreeID, engine: .codex)
    cold.codexThread = fork
    cold.startCodex(at: directory, process: cli())
    defer { cold.stop() }
    cold.send("another question")
    eventually { cold.lastRecordUUID != nil }
    eventually {
      cold.cost.tokens.output > branch.cost.tokens.output
        && cold.cost == CodexHistory.usage(fork)?.cost
    }
    cold.stop()
    eventually { !cold.hasLiveEngine }

    // Move the original with the writer still attached. A fresh server must agree
    // on the destination without a cwd override from hukan.
    browser.codexDiscovery = nil
    let target = directory.appendingPathComponent("moved")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    session.startCodex(at: directory, process: cli())
    eventually { session.engineReadyToMove }
    let pid = session.enginePID
    var moved: WorkingDirectoryChange?
    session.moveFolder(to: target.path) { moved = $0 }
    eventually { moved != nil }
    XCTAssertEqual(moved, .moved(path: target.path, changed: true, transcriptRelocated: true))
    XCTAssertEqual(session.enginePID, pid)
    XCTAssertEqual(session.nativeID, thread.id)
    session.send("three")
    eventually { turns == 3 || !session.hasLiveEngine }
    XCTAssertEqual(session.lastTurnEnd, .done)
    XCTAssertTrue(session.lastAnswer?.contains(target.path) == true, session.transcript.string)
    XCTAssertTrue(session.canCompactCodex)
    session.compactCodex()
    XCTAssertFalse(session.canCompactCodex)
    eventually { turns == 4 || !session.hasLiveEngine }
    XCTAssertEqual(session.lastTurnEnd, .done, session.transcript.string)
    XCTAssertTrue(session.transcript.string.contains("Compact context"))
    session.stop()
    eventually { !session.hasLiveEngine }
    let (reopened, _) = workspace()
    let checkout = reopened.addWorktree(target)
    reopened.codexReaderProcess = { cli() }
    reopened.syncCodexDiscovery()
    defer { reopened.codexDiscovery = nil }
    eventually { reopened.sessions.contains { $0.nativeID == thread.id } }
    let listed = reopened.sessions.filter { $0.nativeID == thread.id }
    XCTAssertEqual(listed.map(\.worktreeID), [checkout.id])

    let reader = CodexServer(directory: directory, process: cli())
    defer { reader.terminate() }
    var resumed: CodexServer.Reply?
    try reader.start { _ in
      reader.request("thread/resume", ["threadId": thread.id, "excludeTurns": true]) {
        resumed = $0
      }
    }
    eventually { resumed != nil }
    let result = try XCTUnwrap(resumed).get()
    XCTAssertEqual(result["cwd"] as? String, target.path)
    XCTAssertEqual(result["runtimeWorkspaceRoots"] as? [String], [target.path])
    XCTAssertEqual((result["thread"] as? CodexServer.Object)?["id"] as? String, thread.id)
    reader.terminate()
    eventually { !reader.isRunning }
    let history = CodexServer(directory: directory, process: cli())
    defer { history.terminate() }
    var ready = false
    try history.start { _ in ready = true }
    eventually { ready }
    session.codexReader = history
    let original = session.id
    session.rollBackCodex(to: "missing-turn", process: cli())
    eventually { !session.changingCodexConversation }
    XCTAssertEqual(session.nativeID, thread.id)
    XCTAssertTrue(session.previousCodexThreads.isEmpty)
    session.rollBackCodex(to: first, process: cli())
    eventually { !session.changingCodexConversation && session.lastRecordUUID == first }
    XCTAssertNotEqual(session.nativeID, thread.id, session.transcript.string)
    XCTAssertEqual(session.id, original)
    XCTAssertEqual(session.previousCodexThreads.map(\.id), [thread.id])
    XCTAssertFalse(session.transcript.string.contains("three"))
    XCTAssertNil(session.costUSD)
    session.resumePreviousConversation()
    eventually { session.nativeID == thread.id && session.transcript.string.contains("three") }
    XCTAssertEqual(session.id, original)
    XCTAssertGreaterThan(try XCTUnwrap(session.costUSD), firstCost)
  }
}

extension CodexTests {
  @MainActor
  func testCLILeavingAfterProbeDiscardsOnlyAnEmptyCreation() throws {
    for text in ["", "keep my draft"] {
      CodexAvailability.shared.update(.available)
      let workspace = Workspace()
      let tree = try workspace.makeScratch()
      defer { Scratch.remove(tree.url) }
      let session = AgentSession(worktreeID: tree.id, engine: .codex)
      workspace.sessions = [session]
      session.draft = text
      session.onCodexMissing = { [weak session] in
        if let session { workspace.discardUnstartedCodex(session) }
      }
      let unavailable = Process()
      unavailable.executableURL = URL(fileURLWithPath: "/bin/sh")
      unavailable.arguments = ["-c", "exit 127"]
      session.startCodex(at: tree.url, process: unavailable)
      eventually { !session.hasLiveEngine }
      XCTAssertEqual(CodexAvailability.shared.status, .missing)
      XCTAssertEqual(workspace.sessions.isEmpty, text.isEmpty)
      XCTAssertEqual(FileManager.default.fileExists(atPath: tree.url.path), !text.isEmpty)
      XCTAssertEqual(session.draft, text)
    }
  }

  func testOnlyOmittingTheEngineSelectsTheDefault() {
    XCTAssertEqual(SessionEngine.requested(nil), .claude)
    XCTAssertEqual(SessionEngine.requested("claude"), .claude)
    XCTAssertEqual(SessionEngine.requested("codex"), .codex)
    XCTAssertNil(SessionEngine.requested("other"))
    XCTAssertNil(SessionEngine.requested(""))
    XCTAssertNil(SessionEngine.requested(false))
  }
}
