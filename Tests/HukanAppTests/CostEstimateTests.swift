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

    let history = try XCTUnwrap(ClaudeSessionStore.history(at: url))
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
