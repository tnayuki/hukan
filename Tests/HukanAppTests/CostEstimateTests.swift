import XCTest

@testable import Hukan

/// The engine writes one API response as one transcript record per content block, each carrying
/// the whole response's `usage` under the same `message.id`. Summed per record, the header read
/// two to three times what a session spent.
final class CostEstimateTests: XCTestCase {
  private func assistant(
    id: String?, model: String = "claude-opus-4-8", input: Int = 0, output: Int = 0,
    cacheRead: Int = 0
  ) -> [String: Any] {
    var message: [String: Any] = [
      "model": model,
      "usage": [
        "input_tokens": input, "output_tokens": output, "cache_read_input_tokens": cacheRead,
      ],
    ]
    if let id { message["id"] = id }
    return ["type": "assistant", "message": message]
  }

  func testOneResponseSplitIntoBlocksCountsOnce() {
    let blocks = (0..<4).map { _ in assistant(id: "msg_a", input: 1_000_000, output: 1_000_000) }
    let estimate = ClaudeSessionStore.estimate(blocks)
    XCTAssertEqual(estimate.usd ?? 0, 30, accuracy: 1e-9)  // 5 + 25 on Opus 4.8, once
    XCTAssertEqual(estimate.tokens.input, 1_000_000)
    XCTAssertEqual(estimate.tokens.output, 1_000_000)
    XCTAssertEqual(estimate.byModel["claude-opus-4-8"]?.output, 1_000_000)
  }

  func testDistinctResponsesAndRecordsWithoutAnIdEachCount() {
    let records = [
      assistant(id: "msg_a", output: 100),
      assistant(id: "msg_a", output: 100),
      assistant(id: "msg_b", output: 200),
      assistant(id: nil, output: 300),
      assistant(id: nil, output: 400),
      ["type": "user", "message": ["usage": ["output_tokens": 999]]],
    ]
    XCTAssertEqual(ClaudeSessionStore.estimate(records).tokens.output, 1_000)
  }

  func testTheLastRecordOfAResponseWins() {
    let records = [assistant(id: "msg_a", output: 10), assistant(id: "msg_a", output: 250)]
    XCTAssertEqual(ClaudeSessionStore.estimate(records).tokens.output, 250)
  }

  func testAnUnknownModelMarksTheTotalApproximate() {
    let estimate = ClaudeSessionStore.estimate([
      assistant(id: "msg_a", output: 100),
      assistant(id: "msg_b", model: "claude-unknown-9", output: 100),
    ])
    XCTAssertTrue(estimate.approximate)
    XCTAssertEqual(estimate.tokens.output, 200)
  }

  func testBothEnginesBreakDownTheSameUsageAndPriceTheirOwnCacheWrites() throws {
    let claude = ClaudeSessionStore.estimate([
      [
        "type": "assistant",
        "message": [
          "model": "claude-opus-5-5",
          "usage": [
            "input_tokens": 4000, "output_tokens": 1000, "cache_read_input_tokens": 3000,
            "cache_creation": ["ephemeral_5m_input_tokens": 800, "ephemeral_1h_input_tokens": 200],
          ] as [String: Any],
        ] as [String: Any],
      ]
    ])
    let response = try XCTUnwrap(
      CodexTokens([
        "total": ["totalTokens": 9000],
        "last": [
          "inputTokens": 8000, "cachedInputTokens": 3000, "cacheWriteInputTokens": 1000,
          "outputTokens": 1000, "reasoningOutputTokens": 650,
        ],
      ]))
    var codex = CostEstimate()
    var cumulative: Int?
    response.record(in: &codex, model: "gpt-6.2-sol", runningTotal: &cumulative)
    XCTAssertEqual(codex.tokens, claude.tokens)
    XCTAssertEqual(
      codex.tokens, TokenTotals(input: 4000, output: 1000, cacheRead: 3000, cacheWrite: 1000))
    XCTAssertEqual(try XCTUnwrap(codex.usd), 0.0208, accuracy: 1e-10)
    XCTAssertEqual(try XCTUnwrap(claude.usd), 0.0422, accuracy: 1e-10)
  }

  func testUnknownModelWithOnlyCacheWritesIsStillUnpriced() {
    let estimate = ClaudeSessionStore.estimate([
      [
        "type": "assistant",
        "message": [
          "model": "unlisted", "usage": ["cache_creation": ["ephemeral_1h_input_tokens": 20]],
        ] as [String: Any],
      ]
    ])
    XCTAssertTrue(estimate.approximate)
    XCTAssertEqual(estimate.tokens.cacheWrite, 20)
    XCTAssertNil(estimate.usd)
  }

  /// A compaction starts the live branch over at its boundary (`parentUuid: null`), so pricing
  /// the branch on load dropped everything before it — the figure fell on reopen and came back
  /// only when the next turn's end re-read the whole file.
  func testALoadedTranscriptCountsWhatCameBeforeACompaction() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-cost-\(UUID().uuidString).jsonl")
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    let lines = [
      #"{"parentUuid":null,"type":"user","message":{"role":"user","content":"go"},"uuid":"u1"}"#,
      #"{"parentUuid":"u1","type":"assistant","message":{"id":"msg_a","model":"claude-opus-5-5","role":"assistant","content":[{"type":"text","text":"a"}],"usage":{"output_tokens":100}},"uuid":"a1"}"#,
      #"{"parentUuid":null,"logicalParentUuid":"a1","type":"system","subtype":"compact_boundary","content":"Conversation compacted","uuid":"b1"}"#,
      #"{"parentUuid":"b1","type":"user","isCompactSummary":true,"message":{"role":"user","content":"summary"},"uuid":"u2"}"#,
      #"{"parentUuid":"u2","type":"assistant","message":{"id":"msg_b","model":"claude-opus-5-5","role":"assistant","content":[{"type":"text","text":"b"}],"usage":{"output_tokens":200}},"uuid":"a2"}"#,
      #"{"parentUuid":"a2","isSidechain":true,"type":"assistant","message":{"id":"msg_c","model":"claude-opus-5-5","role":"assistant","content":[],"usage":{"output_tokens":400}},"uuid":"s1"}"#,
    ]
    try lines.joined(separator: "\n").appending("\n").write(
      to: url, atomically: true, encoding: .utf8)

    let history = try XCTUnwrap(ClaudeSessionStore.history(at: url, pricing: true))
    // Both sides of the boundary, and not the subagent's record.
    XCTAssertEqual(history.cost.tokens.output, 300)
    XCTAssertEqual(ClaudeSessionStore.cost(at: url), history.cost)
  }

  func testSharedLineReaderHandlesLargeRecordsAndAWriterMidLine() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    let large = String(repeating: "q", count: 1_100_000)
    let complete = "one\n\n" + large + "\n"
    try (complete + "part").write(to: url, atomically: true, encoding: .utf8)
    let file = try FileHandle(forUpdating: url)
    defer { try? file.close() }
    var rows: [Int] = []
    let consumed = try TranscriptLines.read(file, to: file.seekToEnd()) { rows.append($0.count) }
    XCTAssertEqual(rows, [3, large.count])
    XCTAssertEqual(consumed, UInt64(complete.utf8.count))
    try file.write(contentsOf: Data(" two\nfinal".utf8))
    var next: [String] = []
    try TranscriptLines.read(file, from: consumed, to: file.seekToEnd(), includeFinalLine: true) {
      next.append(String(decoding: $0, as: UTF8.self))
    }
    XCTAssertEqual(next, ["part two", "final"])
  }
}

/// Prices differ between point releases now, and so does the cache-hit multiplier — a family
/// match priced Opus 5.5 as Opus 4.8 and its cache reads at twice the rate.
final class PricingTests: XCTestCase {
  private let million = 1_000_000

  private func cost(_ model: String, _ usage: [String: Any]) -> Double? {
    Pricing.cost(model: model, usage: usage)
  }

  func testPointReleasesHaveTheirOwnRates() {
    let usage: [String: Any] = ["input_tokens": million, "output_tokens": million]
    XCTAssertEqual(cost("claude-opus-5-6", usage) ?? 0, 24, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-sonnet-5-6", usage) ?? 0, 12, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-opus-5-5", usage) ?? 0, 24, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-opus-5", usage) ?? 0, 30, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-fable-5-2", usage) ?? 0, 48, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-sonnet-5-5", usage) ?? 0, 12, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-sonnet-4-6", usage) ?? 0, 18, accuracy: 1e-9)
  }

  func testCacheHitsUseEachModelsMultiplier() {
    let usage: [String: Any] = ["cache_read_input_tokens": million]
    XCTAssertEqual(cost("claude-opus-5-5", usage) ?? 0, 0.20, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-fable-5-1", usage) ?? 0, 0.25, accuracy: 1e-9)
    XCTAssertEqual(cost("claude-opus-4-8", usage) ?? 0, 0.50, accuracy: 1e-9)
  }

  func testCacheWritesSplitByTTL() {
    let usage: [String: Any] = [
      "cache_creation": [
        "ephemeral_5m_input_tokens": million, "ephemeral_1h_input_tokens": million,
      ]
    ]
    XCTAssertEqual(cost("claude-opus-5-5", usage) ?? 0, 5 + 8, accuracy: 1e-9)
  }

  func testHaikuPricesALongPromptHigher() {
    let short: [String: Any] = ["input_tokens": 50_000, "output_tokens": million]
    XCTAssertEqual(cost("claude-haiku-5-5", short) ?? 0, 0.005 + 0.5, accuracy: 1e-9)
    // Cache reads count toward the prompt's length and are charged at the higher rate too.
    let long: [String: Any] = [
      "input_tokens": 1_000, "cache_read_input_tokens": 100_000, "output_tokens": million,
    ]
    XCTAssertEqual(
      cost("claude-haiku-5-5", long) ?? 0, 0.0005 + 0.005 + 2.5, accuracy: 1e-9)
  }

  func testIdsWithSuffixesResolveAndUnknownOnesDoNot() {
    XCTAssertNotNil(Pricing.rate(forModel: "claude-opus-5-5[1m]"))
    XCTAssertNotNil(Pricing.rate(forModel: "claude-haiku-4-5-20251001"))
    XCTAssertNil(Pricing.rate(forModel: "claude-opus-6"))
    XCTAssertNil(Pricing.rate(forModel: "<synthetic>"))
  }
}

/// What each tool's results and calls account for, read off the growth of the prompt between
/// requests (`CostLedger`).
final class CostLedgerTests: XCTestCase {
  private func response(
    _ id: String, input: Int = 0, cacheRead: Int = 0, write: Int = 0, output: Int = 0,
    calls: [(id: String, name: String, input: [String: Any])] = []
  ) -> [String: Any] {
    [
      "type": "assistant",
      "message": [
        "id": id, "model": "claude-opus-4-8",
        "usage": [
          "input_tokens": input, "cache_read_input_tokens": cacheRead,
          "cache_creation_input_tokens": write, "output_tokens": output,
        ],
        "content": calls.map {
          ["type": "tool_use", "id": $0.id, "name": $0.name, "input": $0.input]
        },
      ] as [String: Any],
    ]
  }

  private func linked(_ record: [String: Any], _ uuid: String, _ parent: String?) -> [String: Any] {
    var record = record
    record["uuid"] = uuid
    if let parent { record["parentUuid"] = parent }
    return record
  }

  private func result(_ id: String, text: String, extra: [String: Any] = [:]) -> [String: Any] {
    var record: [String: Any] = [
      "type": "user",
      "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": text]]],
    ]
    record.merge(extra) { $1 }
    return record
  }

  func testAResultIsChargedForItsArrivalAndEveryLaterRead() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, calls: [("t1", "Read", ["file_path": "x"])]),
      result("t1", text: String(repeating: "x", count: 2_400)),
      response("b", cacheRead: 1_000, write: 1_000),
      response("c", cacheRead: 2_000),
    ])
    let read = spent.byTool["Read"]
    XCTAssertEqual(read?.calls, 1)
    XCTAssertEqual(read?.input ?? 0, 1_000, accuracy: 1e-9)
    // Written into the cache at $6.25 per MTok on Opus 4.8, then read once more at $0.50.
    XCTAssertEqual(read?.usd ?? 0, 1_000 * (6.25 + 0.5) / 1_000_000, accuracy: 1e-12)
  }

  func testACompactionEndsAResultsStay() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, calls: [("t1", "Bash", [:])]),
      result("t1", text: "output"),
      response("b", cacheRead: 1_000, write: 1_000),
      response("c", input: 300),  // the prompt fell by more than 40%: compacted
      response("d", cacheRead: 300, write: 50),
    ])
    XCTAssertEqual(spent.byTool["Bash"]?.usd ?? 0, 1_000 * 6.25 / 1_000_000, accuracy: 1e-12)
  }

  func testWhatAResponseWroteIsSharedAmongItsCallsAndCappedByItsOutput() {
    let long = String(repeating: "y", count: 4_200)
    let spent = CostLedger.attribute([
      response(
        "a", input: 10, output: 1_000,
        calls: [("w", "Write", ["content": long]), ("e", "Edit", ["old": long])])
    ])
    let written = (spent.byTool["Write"]?.output ?? 0) + (spent.byTool["Edit"]?.output ?? 0)
    XCTAssertEqual(written, 1_000, accuracy: 1e-9)
    XCTAssertEqual(spent.byTool["Write"]?.usd ?? 0, 500 * 25 / 1_000_000, accuracy: 1e-5)
  }

  func testAResponseWithNoUsageLeavesItsResultsToTheNextOne() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, calls: [("t1", "Read", [:])]),
      result("t1", text: "contents"),
      response("cut"),
      response("b", cacheRead: 1_000, write: 500),
    ])
    XCTAssertEqual(spent.byTool["Read"]?.input ?? 0, 500, accuracy: 1e-9)
  }

  func testWebSearchesAreCountedAndBilledPerSearch() {
    let records = [
      response("a", input: 1_000, calls: [("s", "WebSearch", ["query": "q"])]),
      result("s", text: "hits", extra: ["toolUseResult": ["searchCount": 3]]),
      response("b", cacheRead: 1_000, write: 100),
    ]
    XCTAssertEqual(CostLedger.attribute(records).webSearches, 3)
    let estimate = ClaudeSessionStore.estimate(records)
    let tokensOnly = ClaudeSessionStore.estimate(records.filter { $0["type"] as? String != "user" })
    XCTAssertEqual((estimate.usd ?? 0) - (tokensOnly.usd ?? 0), 0.03, accuracy: 1e-9)
  }

  func testNoRequestIsAttributedMoreThanItCost() {
    let big = String(repeating: "z", count: 42_000)
    let records: [[String: Any]] = [
      response("a", input: 5_000, calls: [("r1", "Read", [:])]),
      result("r1", text: big),
      response("b", cacheRead: 5_000, write: 20_000, calls: [("r2", "Read", [:])]),
      result("r2", text: big),
      response("c", cacheRead: 25_000, write: 20_000, calls: [("r3", "Read", [:])]),
      result("r3", text: big),
      response("d", cacheRead: 45_000, write: 20_000),
    ]
    let estimate = ClaudeSessionStore.estimate(records)
    let read = estimate.breakdown?.byTool["Read"]?.usd ?? 0
    XCTAssertGreaterThan(read, 0)
    XCTAssertLessThanOrEqual(read, estimate.usd ?? 0)
  }

  func testTheOpeningMessageIsTakenAtItsEstimatedSize() {
    let records: [[String: Any]] = [
      ["type": "user", "message": ["content": String(repeating: "h", count: 2_400)]],
      response("a", input: 5_000),
    ]
    let spent = CostLedger.attribute(records)
    XCTAssertEqual(spent.messages.input, 1_000, accuracy: 1e-9)
    XCTAssertEqual(spent.messages.usd, 1_000 * 5 / 1_000_000, accuracy: 1e-12)
  }

  func testAMarkedCompactionEndsAResultsStayEvenWhenThePromptBarelyShrinks() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, calls: [("t1", "Bash", [:])]),
      result("t1", text: "output"),
      response("b", cacheRead: 1_000, write: 1_000),
      ["type": "system", "subtype": "compact_boundary"],
      response("c", input: 1_990),
    ])
    XCTAssertEqual(spent.byTool["Bash"]?.usd ?? 0, 1_000 * 6.25 / 1_000_000, accuracy: 1e-12)
  }

  func testWhatTheEngineAddedIsNotThePersonsMessage() {
    let spent = CostLedger.attribute([
      ["type": "user", "message": ["content": "fix the build"]],
      [
        "type": "user", "isMeta": true,
        "message": ["content": [["type": "text", "text": "a message from another session"]]],
      ],
      ["type": "user", "message": ["content": "<system-reminder>be brief</system-reminder>"]],
      response("a", input: 5_000),
    ])
    XCTAssertEqual(spent.messages.input, 13 / CostLedger.bytesPerToken, accuracy: 1e-9)
    XCTAssertGreaterThan(spent.context.input, spent.messages.input)
  }

  func testACallIsCountedEvenWhenNoResponseFollowedItsResult() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, output: 10, calls: [("t1", "Bash", ["command": "ls"])]),
      result("t1", text: "interrupted"),
    ])
    XCTAssertEqual(spent.byTool["Bash"]?.calls, 1)
  }

  func testAWritesFileIsChargedForEveryPromptThatCarriesIt() {
    let file = String(repeating: "w", count: 24_000)  // 10,000 tokens
    let spent = CostLedger.attribute([
      response("a", input: 1_000, output: 10_000, calls: [("w", "Write", ["content": file])]),
      result("w", text: "ok"),
      response("b", cacheRead: 1_000, write: 10_001),
      response("c", cacheRead: 11_001),
    ])
    let write = spent.byTool["Write"]
    XCTAssertEqual(write?.output ?? 0, 10_000, accuracy: 1)
    // Its output, then its stay: written into the cache in b, read again in c.
    let output = 10_000 * 25 / 1_000_000.0
    XCTAssertGreaterThan(write?.usd ?? 0, output + 10_000 * 0.5 / 1_000_000)
  }

  func testAShrinkingPromptCannotOverpayWhatItCarries() {
    let records: [[String: Any]] = [
      ["type": "user", "message": ["content": String(repeating: "m", count: 240_000)]],
      response("a", input: 100_000, output: 100),
      response("b", cacheRead: 100_000, output: 100),
      response("c", cacheRead: 96_000, output: 100),
    ]
    let estimate = ClaudeSessionStore.estimate(records)
    XCTAssertLessThanOrEqual(estimate.breakdown?.messages.usd ?? 0, estimate.usd ?? 0)
  }

  func testWhatACompactionReplacedIsNotCarriedPastIt() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, calls: [("t1", "Read", [:])]),
      result("t1", text: String(repeating: "r", count: 24_000)),
      ["type": "system", "subtype": "compact_boundary"],
      ["type": "user", "isCompactSummary": true, "message": ["content": "summary"]],
      response("b", input: 2_000),
      response("c", cacheRead: 2_000),
    ])
    XCTAssertEqual(spent.byTool["Read"]?.input ?? 0, 0)
    XCTAssertGreaterThan(spent.context.input, 0)
  }

  func testAMessageShownOnlyInTheTranscriptIsNotPriced() {
    let spent = CostLedger.attribute([
      [
        "type": "user", "isVisibleInTranscriptOnly": true,
        "message": ["content": String(repeating: "v", count: 24_000)],
      ],
      ["type": "user", "message": ["content": "go"]],
      response("a", input: 5_000),
    ])
    XCTAssertEqual(spent.messages.input, 2 / CostLedger.bytesPerToken, accuracy: 1e-9)
  }

  func testASideSessionsReportIsAddedContext() {
    let report =
      "Session \u{201C}Fix\u{201D} (session_id: x) ended its turn.\n<side-sessions-event>…"
    let spent = CostLedger.attribute([
      ["type": "user", "message": ["content": report]],
      response("a", input: 5_000),
    ])
    XCTAssertEqual(spent.messages.input, 0)
    XCTAssertGreaterThan(spent.context.input, 0)
  }

  func testARollbackStopsCarryingTheAbandonedBranch() {
    let spent = CostLedger.attribute([
      linked(["type": "user", "message": ["content": "start"]], "u1", nil),
      linked(response("a", input: 1_000, calls: [("t1", "Bash", [:])]), "a1", "u1"),
      linked(result("t1", text: "output"), "r1", "a1"),
      linked(response("b", cacheRead: 1_000, write: 1_000), "b1", "r1"),
      // Rolled back to the opening message: the next prompt hangs off it, not off b1.
      linked(["type": "user", "message": ["content": "again"]], "u2", "u1"),
      linked(response("c", cacheRead: 1_000, write: 990), "c1", "u2"),
    ])
    XCTAssertEqual(spent.byTool["Bash"]?.usd ?? 0, 1_000 * 6.25 / 1_000_000, accuracy: 1e-12)
  }

  func testARollbackKeepsChargingWhatCameBeforeItsPoint() {
    let spent = CostLedger.attribute([
      linked(["type": "user", "message": ["content": "start"]], "u1", nil),
      linked(response("a", input: 1_000, calls: [("t1", "Read", [:])]), "a1", "u1"),
      linked(result("t1", text: "file"), "r1", "a1"),
      linked(response("b", cacheRead: 1_000, write: 1_000), "b1", "r1"),
      linked(["type": "user", "message": ["content": "turn two"]], "u2", "b1"),
      linked(response("c", cacheRead: 2_000, write: 500), "c1", "u2"),
      // Turn two rolled back: the next message hangs off b1, whose prompt still held the Read.
      linked(["type": "user", "message": ["content": "instead"]], "u3", "b1"),
      linked(response("d", cacheRead: 2_000, write: 400), "d1", "u3"),
    ])
    // Arrived in b, carried by c on the abandoned branch and by d on the kept one.
    XCTAssertEqual(
      spent.byTool["Read"]?.usd ?? 0, 1_000 * (6.25 + 0.5 + 0.5) / 1_000_000, accuracy: 1e-9)
  }

  func testACompactionHoldsThroughAResponseWithNoUsage() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, calls: [("t1", "Read", [:])]),
      result("t1", text: "file"),
      response("b", cacheRead: 1_000, write: 1_000),
      ["type": "system", "subtype": "compact_boundary"],
      response("cut"),
      response("c", input: 1_990),
      response("d", cacheRead: 1_990),
    ])
    XCTAssertEqual(spent.byTool["Read"]?.usd ?? 0, 1_000 * 6.25 / 1_000_000, accuracy: 1e-12)
  }

  func testAShareCarriedOnAModelWithNoPriceSaysSo() {
    var unknown = response("c", cacheRead: 2_000)
    var message = unknown["message"] as? [String: Any] ?? [:]
    message["model"] = "claude-unknown-9"
    unknown["message"] = message
    let spent = CostLedger.attribute([
      response("a", input: 1_000, calls: [("t1", "Read", [:])]),
      result("t1", text: "file"),
      response("b", cacheRead: 1_000, write: 1_000),
      unknown,
    ])
    XCTAssertEqual(spent.byTool["Read"]?.unpriced, true)
  }

  func testWhatACallWroteIsPricedWithoutAPromptMeasurement() {
    let spent = CostLedger.attribute([
      response(
        "a", output: 10_000,
        calls: [("w", "Write", ["content": String(repeating: "w", count: 24_000)])])
    ])
    XCTAssertEqual(spent.byTool["Write"]?.usd ?? 0, 0.25, accuracy: 1e-9)
  }

  func testALongContextModelIdKeepsItsImageTier() {
    XCTAssertEqual(
      CostLedger.visualTokens(size: [3840, 2160], model: "claude-opus-4-8[1m]"), 4_784)
  }

  func testALoadAndARefreshPriceTheSameFile() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-ledger-\(UUID().uuidString).jsonl")
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    let lines = [
      #"{"parentUuid":null,"type":"user","message":{"role":"user","content":"go"},"uuid":"u1"}"#,
      #"{"parentUuid":"u1","type":"assistant","message":{"id":"m1","model":"claude-opus-4-8","content":[{"type":"tool_use","id":"t1","name":"Read","input":{}}],"usage":{"input_tokens":1000}},"uuid":"a1"}"#,
      #"{"parentUuid":"a1","type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"file"}]},"uuid":"r1"}"#,
      #"{"parentUuid":"r1","type":"assistant","message":{"id":"m2","model":"claude-opus-4-8","content":[],"usage":{"cache_read_input_tokens":1000,"cache_creation_input_tokens":1000}},"uuid":"a2"}"#,
      #"{"type":"content-replacement","uuid":"x1","parentUuid":"a2"}"#,
      #"{"parentUuid":"a2","type":"user","message":{"role":"user","content":"more"},"uuid":"u2"}"#,
      #"{"parentUuid":"u2","type":"assistant","message":{"id":"m3","model":"claude-opus-4-8","content":[],"usage":{"cache_read_input_tokens":2000,"cache_creation_input_tokens":10}},"uuid":"a3"}"#,
    ]
    try lines.joined(separator: "\n").appending("\n").write(
      to: url, atomically: true, encoding: .utf8)
    let loaded = try XCTUnwrap(ClaudeSessionStore.history(at: url, pricing: true)).cost
    XCTAssertEqual(ClaudeSessionStore.cost(at: url), loaded)
    // A record outside the conversation is not a rollback: the Read is still carried by m3.
    XCTAssertEqual(
      loaded.breakdown?.byTool["Read"]?.usd ?? 0, 1_000 * (6.25 + 0.5) / 1_000_000, accuracy: 1e-9)
  }

  func testImagesCostTheirSquaresOnEachModelsTier() {
    XCTAssertEqual(CostLedger.visualTokens(size: [1000, 1000], model: "claude-opus-5-5"), 1_296)
    XCTAssertEqual(CostLedger.visualTokens(size: [1920, 1080], model: "claude-opus-5-5"), 2_691)
    XCTAssertEqual(CostLedger.visualTokens(size: [3840, 2160], model: "claude-opus-4-7"), 4_784)
    XCTAssertEqual(CostLedger.visualTokens(size: [1920, 1080], model: "claude-sonnet-4-6"), 1_560)
    XCTAssertEqual(CostLedger.visualTokens(size: [1075, 1520], model: "claude-haiku-4-5"), 1_551)
  }

  func testAnImagesSizeIsReadFromItsHeader() {
    var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]
    png += Array("IHDR".utf8) + [0, 0, 0x07, 0x80, 0, 0, 0x04, 0x38] + [8, 6, 0, 0, 0]
    let block: [String: Any] = [
      "type": "image", "source": ["type": "base64", "data": Data(png).base64EncodedString()],
    ]
    XCTAssertEqual(CostLedger.imageSize(of: block), [1920, 1080])
  }

  func testASubagentIsAddedIntoTheSessionsFigures() {
    var session = ClaudeSessionStore.estimate([response("a", input: 1_000_000)])
    let subagent = ClaudeSessionStore.estimate([response("b", output: 1_000_000)])
    session.add(subagent: subagent)
    XCTAssertEqual(session.usd ?? 0, 5 + 25, accuracy: 1e-9)
    XCTAssertEqual(session.breakdown?.subagents, 1)
    XCTAssertEqual(session.breakdown?.subagentsUSD ?? 0, 25, accuracy: 1e-9)
    XCTAssertEqual(session.byModel["claude-opus-4-8"]?.output, 1_000_000)
  }

  func testASubagentWithNoUsageYetIsNotUnpriced() {
    var session = ClaudeSessionStore.estimate([response("a", input: 1_000)])
    session.add(subagent: ClaudeSessionStore.estimate([]))
    XCTAssertEqual(session.breakdown?.subagents, 1)
    XCTAssertEqual(session.breakdown?.subagentsApproximate, false)
  }

  func testARollbackOntoARecordAfterARequestKeepsWhatArrivedBetween() {
    let reminder = "<reminder>" + String(repeating: "r", count: 2_390)
    let spent = CostLedger.attribute([
      linked(["type": "user", "message": ["content": "start"]], "u1", nil),
      linked(response("a", input: 1_000), "a1", "u1"),
      linked(["type": "user", "isMeta": true, "message": ["content": reminder]], "m1", "a1"),
      linked(["type": "user", "message": ["content": "q"]], "u2", "m1"),
      linked(response("b", cacheRead: 1_000, write: 1_000), "b1", "u2"),
      // Rolled back onto the reminder: the next prompt still holds it.
      linked(["type": "user", "message": ["content": "instead"]], "u3", "m1"),
      linked(response("c", cacheRead: 1_000, write: 1_000), "c1", "u3"),
    ])
    XCTAssertGreaterThan(spent.context.input, 1_900)
  }

  func testARollbackStartingWithAnAttachmentStopsCarryingTheAbandonedBranch() {
    let spent = CostLedger.attribute([
      linked(["type": "user", "message": ["content": "start"]], "u1", nil),
      linked(response("a", input: 1_000, calls: [("t1", "Bash", [:])]), "a1", "u1"),
      linked(result("t1", text: "output"), "r1", "a1"),
      linked(response("b", cacheRead: 1_000, write: 1_000), "b1", "r1"),
      linked(["type": "attachment"], "x1", "u1"),
      linked(["type": "user", "message": ["content": "again"]], "u2", "x1"),
      linked(response("c", cacheRead: 1_000, write: 990), "c1", "u2"),
    ])
    XCTAssertEqual(spent.byTool["Bash"]?.usd ?? 0, 1_000 * 6.25 / 1_000_000, accuracy: 1e-12)
  }

  func testThinkingLeftOutOfTheNextPromptDoesNotEraseWhatArrived() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000, output: 5_000),
      ["type": "user", "message": ["content": String(repeating: "q", count: 2_400)]],
      response("b", cacheRead: 1_000, write: 1_000),
    ])
    XCTAssertEqual(spent.messages.input, 1_000, accuracy: 1e-9)
  }

  func testWhatAnUnmeasuredResponsesCallsWroteIsCarriedIntoTheNextPrompt() {
    let spent = CostLedger.attribute([
      response("a", input: 1_000),
      response(
        "cut", output: 1_000,
        calls: [("w", "Write", ["content": String(repeating: "y", count: 2_400)])]),
      result("w", text: "ok"),
      response("b", cacheRead: 1_000, write: 1_010),
    ])
    // The growth is the file the call wrote, not the two-byte result.
    XCTAssertLessThan(spent.byTool["Write"]?.input ?? 0, 10)
    XCTAssertGreaterThan(spent.byTool["Write"]?.usd ?? 0, (1_000 * 25 + 1_000 * 6.25) / 1_000_000)
  }

  func testAResultArrivingAsThePromptShrankALittleStillCounts() {
    let spent = CostLedger.attribute([
      response("a", input: 100_000, calls: [("t1", "Read", [:])]),
      result("t1", text: String(repeating: "x", count: 2_400)),
      response("b", cacheRead: 98_000, write: 1_000),
    ])
    XCTAssertEqual(spent.byTool["Read"]?.input ?? 0, 1_000, accuracy: 1e-9)
  }

  func testCallsOfAResponseWithNoUsageAreCarriedAtTheirLength() {
    var cut = response(
      "cut", calls: [("w", "Write", ["content": String(repeating: "y", count: 2_400)])])
    var message = cut["message"] as? [String: Any] ?? [:]
    message["usage"] = nil
    cut["message"] = message
    let spent = CostLedger.attribute([
      response("a", input: 1_000), cut, result("w", text: "ok"),
      response("b", cacheRead: 1_000, write: 1_010),
    ])
    XCTAssertLessThan(spent.byTool["Write"]?.input ?? 0, 10)
    XCTAssertEqual(spent.byTool["Write"]?.output, 0)
  }

  func testGIFAndWebPSizesAreRead() {
    func block(_ bytes: [UInt8]) -> [String: Any] {
      ["source": ["data": Data(bytes + Array(repeating: 0, count: 32)).base64EncodedString()]]
    }
    let gif = Array("GIF89a".utf8) + [0x40, 0x01, 0xF0, 0x00]
    XCTAssertEqual(CostLedger.imageSize(of: block(gif)), [320, 240])
    let header = Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBP".utf8)
    let lossless =
      header + Array("VP8L".utf8) + [0, 0, 0, 0, 0x2F]
      + [0x3F, 0xC1, 0x3B, 0x00]  // 320 × 240, less one each, in 14-bit fields
    XCTAssertEqual(CostLedger.imageSize(of: block(lossless)), [320, 240])
    let extended =
      header + Array("VP8X".utf8) + [0, 0, 0, 0] + [0, 0, 0, 0] + [
        0x3F, 0x01, 0x00, 0xEF, 0x00, 0x00,
      ]
    XCTAssertEqual(CostLedger.imageSize(of: block(extended)), [320, 240])
  }
}
