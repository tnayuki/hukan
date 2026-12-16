import AppKit
import XCTest

@testable import Hukan

final class CodexParityTests: XCTestCase {
  typealias Object = CodexServer.Object
  private var directory: URL!
  private var thread: CodexThread!
  private var status: CodexAvailability.Status!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    thread = CodexThread(
      id: "native", cwd: directory.path,
      path: directory.appendingPathComponent("rollout.jsonl").path)
    status = CodexAvailability.shared.status
    CodexAvailability.shared.update(.missing)
  }

  override func tearDownWithError() throws {
    CodexAvailability.shared.update(status)
    try FileManager.default.removeItem(at: directory)
  }

  private func eventually(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) {
    let end = Date().addingTimeInterval(4)
    while !condition() && Date() < end {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  private let header = #"{"type":"session_meta","payload":{"id":"native"}}"#
  private let start = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"t"}}"#
  private let plan =
    #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"native","turn_id":"t","item":{"type":"DynamicToolCall","tool":"hukan_update_plan","id":"p","arguments":{"scope":"first_task","items":[{"content":"Inspect","status":"in_progress"},{"content":"Test","status":"pending"}]},"success":true}}}"#
  private let wrap =
    #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"native","turn_id":"t","item":{"type":"DynamicToolCall","tool":"hukan_wrap_up","id":"w","arguments":{"recap":"Review ready. Tests passed.","ask":"Ship?","actions":[{"label":"Review"}]},"success":true}}}"#
  private let tokens =
    #"{"type":"event_msg","payload":{"type":"token_count","info":{"model_context_window":200,"last_token_usage":{"input_tokens":80,"cached_input_tokens":60,"output_tokens":20,"reasoning_output_tokens":13,"total_tokens":100},"total_token_usage":{"total_tokens":420}}}}"#
  private let end = #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t"}}"#

  private func write(_ lines: [String]) throws {
    try (lines.joined(separator: "\n") + "\n").write(
      toFile: thread.path!, atomically: true, encoding: .utf8)
  }

  func testPreviewTrustsOnlyCompletedCallsForTheLatestTurnAndThread() throws {
    try write([header, start, String(repeating: "x", count: 640_000), wrap, end])
    XCTAssertEqual(CodexHistory.preview(thread)?.wrapUp.shown?.status, "Review ready.")
    let other = CodexThread(id: "other", cwd: directory.path, path: thread.path)
    XCTAssertNil(CodexHistory.preview(other))
    for lines in [
      [wrap], [wrap, end, start],
      [wrap, end, #"{"type":"event_msg","payload":{"type":"thread_rolled_back"}}"#],
      [wrap, #"{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t"}}"#, end],
      [wrap.replacingOccurrences(of: "true", with: "false"), end],
      [wrap.replacingOccurrences(of: "native", with: "child"), end],
      [wrap.replacingOccurrences(of: "event_msg", with: "response_item"), end],
      [wrap, end.replacingOccurrences(of: #""t""#, with: #""other""#)],
    ] {
      try write([header, start] + lines)
      XCTAssertNil(CodexHistory.preview(thread)?.wrapUp.shown)
    }
  }

  @MainActor
  func testDiscoveryRestoresAnUnopenedRowAndFollowsNewExternalTurns() throws {
    let workspace = Workspace()
    let repository = Repository(id: directory.path)
    let tree = Worktree(url: directory, branch: nil, repository: repository)
    repository.worktrees = [tree]
    workspace.repositories = [repository]
    workspace.notes = SessionNotesStore(directory: nil)
    try write([header, start, plan, wrap, tokens, end])
    let now = Date()
    _ = workspace.mergeCodexThreads([
      .init(thread: thread, updated: now, instructed: now, hasName: false)
    ])
    let row = try XCTUnwrap(workspace.sessions.first)
    eventually { row.turnWrapUp?.ask == "Ship?" }
    XCTAssertEqual(row.transcript.length, 0)
    XCTAssertFalse(row.hasLiveEngine)
    try write([header, start, plan, wrap, tokens, end, start])
    let later = now.addingTimeInterval(2)
    _ = workspace.mergeCodexThreads([
      .init(thread: thread, updated: later, instructed: later, hasName: false)
    ])
    eventually { row.turnWrapUp == nil }
    XCTAssertEqual(workspace.sessions.count, 1)
    XCTAssertFalse(row.hasLiveEngine)
  }

  @MainActor
  func testOfflineReplayAndLiveUsageHaveTheSameBreakdown() throws {
    let model = #"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#
    try write([header, start, model, plan, wrap, tokens, end])
    let row = AgentSession(worktreeID: UUID(), isDetached: true, engine: .codex)
    row.codexThread = thread
    row.loadHistoryIfNeeded(at: directory)
    eventually { row.lastRecordUUID == "t" }
    XCTAssertEqual(row.listedTasks.map(\.subject), ["Inspect", "Test"])
    XCTAssertEqual(row.listedTasks.map(\.status), [.completed, .completed])
    XCTAssertEqual(row.turnWrapUp?.ask, "Ship?")
    XCTAssertEqual(row.contextUsage?.percentage, 50)
    XCTAssertEqual(row.contextUsage?.spent.map(\.tokens), [60, 20, 13, 7])
    XCTAssertEqual(row.codexTotalTokens, 420)
    XCTAssertEqual(try XCTUnwrap(row.costUSD), 0.000365, accuracy: 1e-10)
    XCTAssertEqual(RunningColumnViewController.costDisplay(row).label, "<$0.01")
    row.setModel("gpt-6.2-sol")
    XCTAssertFalse(row.transcript.string.contains("hukan_update_plan"))
    row.applyCodex(
      "thread/tokenUsage/updated",
      [
        "tokenUsage": [
          "modelContextWindow": 1000, "total": ["totalTokens": 850],
          "last": [
            "inputTokens": 80, "cachedInputTokens": 60, "outputTokens": 20,
            "reasoningOutputTokens": 13, "totalTokens": 100,
          ],
        ]
      ])
    XCTAssertEqual(row.contextUsage?.percentage, 10)
    XCTAssertEqual(row.contextUsage?.spent.map(\.tokens), [60, 20, 13, 7])
    XCTAssertEqual(row.codexTotalTokens, 850)
    XCTAssertEqual(try XCTUnwrap(row.costUSD), 0.000611, accuracy: 1e-10)
    XCTAssertEqual(row.cost.byModel["gpt-5.4"]?.cacheRead, 60)
    XCTAssertEqual(row.cost.byModel["gpt-6.2-sol"]?.cacheRead, 60)
    let tip = try XCTUnwrap(RunningColumnViewController.costDisplay(row).tooltip)
    XCTAssertTrue(tip.contains("standard OpenAI API"))
    XCTAssertTrue(tip.contains("Total\n  Input 40\n  Output 40\n  Cache read 120"))
    XCTAssertNil(CodexTokens(["last": ["totalTokens": true], "modelContextWindow": 4]))
    XCTAssertNil(CodexTokens(["last": ["totalTokens": 1], "modelContextWindow": 0]))
    XCTAssertNil(CodexTokens(["last": ["totalTokens": Int.max], "modelContextWindow": 1]))
  }

  func testUsageCursorAcceptsCompleteLinesOnlyAndRebuildsOnReplacement() throws {
    let model = #"{"type":"turn_context","payload":{"model":"gpt-6.1-terra"}}"#
    let reroute =
      #"{"type":"event_msg","payload":{"type":"model_reroute","to_model":"gpt-6.2-sol"}}"#
    let next = tokens.replacingOccurrences(of: "420", with: "520")
    let foreign = next.replacingOccurrences(of: #""info""#, with: #""thread_id":"child","info""#)
    try write([header, model, tokens, tokens, foreign, reroute])
    let other = CodexThread(id: "other", cwd: directory.path, path: thread.path)
    XCTAssertNil(CodexHistory.usage(other))
    let first = try XCTUnwrap(CodexHistory.usage(thread))
    XCTAssertEqual(first.cost.tokens.output, 20)
    XCTAssertEqual(try XCTUnwrap(first.cost.usd), 0.000123, accuracy: 1e-10)
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: thread.path!))
    try file.seekToEnd()
    try file.write(contentsOf: Data(next.dropLast(4).utf8))
    let incomplete = try XCTUnwrap(CodexHistory.usage(thread, after: first))
    XCTAssertEqual(incomplete.cost, first.cost)
    try file.write(contentsOf: Data((next.suffix(4) + "\n").utf8))
    try file.close()
    let complete = try XCTUnwrap(CodexHistory.usage(thread, after: incomplete))
    XCTAssertEqual(complete.cost.tokens.output, 40)
    XCTAssertEqual(try XCTUnwrap(complete.cost.usd), 0.000369, accuracy: 1e-10)
    XCTAssertEqual(complete.cost, CodexHistory.usage(thread)?.cost)
    try write([header, model, String(repeating: "x", count: 8192), tokens])
    XCTAssertEqual(CodexHistory.usage(thread, after: complete)?.cost, first.cost)
  }

  func testReportAcceptsOnlyValidAmountsFromTheRequestedThread() throws {
    func read(_ fields: Object) -> CodexCostReport? {
      CodexCostReport(["threadUsage": fields], threadID: "native")
    }
    XCTAssertNil(CodexCostReport(["summary": ["lifetimeTokens": 9000]], threadID: "native"))
    XCTAssertNil(read(["threadId": "other", "nativeUsageUsdMicros": 99]))
    for invalid: Any in [true, -20, 1.5, "100", NSNull()] {
      XCTAssertNil(read(["threadId": "native", "nativeUsageUsdMicros": invalid]))
    }
    let zero = try XCTUnwrap(
      read([
        "threadId": "native", "nativeUsageUsdMicros": 0, "estimatedUsageUsdMicros": 9000,
      ]))
    XCTAssertTrue(zero.native)
    XCTAssertEqual(zero.usd, 0)
    let credits = try XCTUnwrap(
      read([
        "threadId": "native", "estimatedUsageCreditsMicros": 1_234_567,
        "estimatedUsageUsdMicros": NSNull(),
      ]))
    XCTAssertNil(credits.usd)
    XCTAssertEqual(credits.credits, 1.234567)
  }

  func testAPIPricesArePerRequestAndUnknownModelsRemainUnpriced() throws {
    let rate = try XCTUnwrap(ModelPricing.codex("gpt-6.3-astra-2026-12-01"))
    let short = TokenTotals(input: 200_000, output: 1000, cacheRead: 70_000, cacheWrite: 2000)
    var long = short
    long.cacheRead += 1
    XCTAssertEqual(rate.cost(short), 1.688, accuracy: 1e-10)
    XCTAssertEqual(rate.cost(long), 3.3560008, accuracy: 1e-10)
    XCTAssertNil(ModelPricing.codex("gpt-6.3-astra-special"))
    XCTAssertNil(ModelPricing.codex("gpt-reserve"))
    var cost = CostEstimate()
    var total: Int?
    func update(_ latest: Int, _ model: String) throws {
      let event = try XCTUnwrap(
        CodexTokens([
          "last": ["inputTokens": 200_000, "outputTokens": 0],
          "total": ["totalTokens": latest],
        ]))
      event.record(in: &cost, model: model, runningTotal: &total)
    }
    try update(200_000, "unknown")
    XCTAssertNil(cost.usd)
    try update(400_000, "gpt-6.3-astra")
    try update(600_000, "gpt-6.3-astra")
    try update(400_000, "gpt-6.3-astra")
    try update(600_000, "gpt-6.3-astra")
    XCTAssertEqual(cost.tokens.input, 600_000)
    XCTAssertTrue(cost.approximate)
    XCTAssertEqual(cost.usd, 3.2)
    XCTAssertNil(
      CodexTokens([
        "last": ["inputTokens": 100, "outputTokens": 3, "cachedInputTokens": 101],
        "total": ["totalTokens": 103],
      ]))
  }

  func testRegisteredToolsHaveUniqueRoutesAndRespectTheSandbox() throws {
    let definitions = CodexTools.definitions
    XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: definitions))
    var names = Set<String>()
    for group in definitions {
      let namespace = group["type"] as? String == "namespace" ? group["name"] as? String : nil
      for definition in group["tools"] as? [Object] ?? [group] {
        let name = try XCTUnwrap(definition["name"] as? String)
        var args: Object = ["callId": "test", "tool": name, "arguments": Object()]
        args["namespace"] = namespace
        let call = try XCTUnwrap(CodexTools.call(args))
        XCTAssertTrue(names.insert(call.name).inserted)
        XCTAssertTrue(CodexTools.allowed(call, sandbox: .workspaceWrite))
        XCTAssertNil(definition["deferLoading"])
        args["namespace"] = "other"
        XCTAssertNil(CodexTools.call(args))
        if [
          "browser_open", "start_session", "guest_exec", "delete_session",
          "set_session_permission_mode",
        ].contains(call.name) {
          XCTAssertFalse(CodexTools.allowed(call, sandbox: .readOnly))
        }
      }
    }
    let supported =
      HukanMCP.tools + SessionManagementMCP.tools + WindowMCP.tools
      + TurnPlanMCP.tools + PullRequestMCP.tools
    let schema = String(
      decoding: try JSONSerialization.data(withJSONObject: definitions), as: UTF8.self)
    XCTAssertFalse(schema.contains("bypassPermissions"))
    XCTAssertFalse(schema.contains("Claude Code"))
    XCTAssertEqual(
      names, Set(supported.map(\.name)).subtracting([SessionManagementMCP.setRemoteControlTool]))
    let image = CodexTools.result(.image(Data([1, 2, 3]), mimeType: "image/png"))
    let block = try XCTUnwrap((image["contentItems"] as? [Object])?.first)
    XCTAssertEqual(block["type"] as? String, "inputImage")
    XCTAssertEqual(block["imageUrl"] as? String, "data:image/png;base64,AQID")
    let record = try XCTUnwrap(
      CodexHistory.record([
        "type": "dynamicToolCall", "namespace": "hukan", "tool": "browser_screenshot",
        "contentItems": [block], "success": true,
      ]))
    XCTAssertEqual(record.result?.images, [Data([1, 2, 3])])
    let failed = try XCTUnwrap(
      CodexHistory.record([
        "type": "dynamicToolCall", "namespace": "hukan", "tool": "browser_open",
        "contentItems": [["type": "inputText", "text": "declined"]], "success": false,
      ]))
    XCTAssertTrue(failed.result?.isError == true)
  }

  func testSubagentActivityDeduplicatesAndRetiresOnlyTheRightChild() {
    var children = CodexSubagents()
    func activity(_ id: String, _ kind: String, _ turn: String? = "t") {
      children.observe(
        "item/completed",
        [
          "threadId": "parent", "turnId": "t",
          "item": [
            "type": "subAgentActivity", "agentThreadId": id, "kind": kind,
            "agentPath": "/root/\(id)",
          ],
        ],
        parent: "parent", turn: turn)
    }
    activity("a", "started")
    activity("a", "interacted")
    activity("b", "started")
    activity("stale", "started", "new")
    activity("a", "completed", "new")
    XCTAssertEqual(children.running.map(\.id), ["a", "b"])
    activity("a", "completed", nil)
    XCTAssertEqual(children.running.map(\.id), ["b"])
    children.observe(
      "thread/status/changed", ["threadId": "b", "status": ["type": "idle"]],
      parent: "parent", turn: nil)
    XCTAssertTrue(children.running.isEmpty)
  }
}
