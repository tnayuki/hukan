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
}
