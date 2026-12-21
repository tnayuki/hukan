import XCTest

@testable import Hukan

/// What the header says the next message costs: the conversation sent again, from the cache or not.
@MainActor
final class NextMessageTests: XCTestCase {
  private let start = Date(timeIntervalSince1970: 1_800_000_000)

  private func stamp(_ seconds: TimeInterval) -> String {
    start.addingTimeInterval(seconds).ISO8601Format()
  }

  private func user(at seconds: TimeInterval) -> [String: Any] {
    ["type": "user", "timestamp": stamp(seconds), "message": ["content": "go"]]
  }

  private func response(
    _ id: String, at seconds: TimeInterval, input: Int = 0, read: Int = 0, hour: Int = 0,
    short: Int = 0, model: String = "claude-opus-5-5"
  ) -> [String: Any] {
    [
      "type": "assistant", "timestamp": stamp(seconds),
      "message": [
        "id": id, "model": model,
        "usage": [
          "input_tokens": input, "output_tokens": 10, "cache_read_input_tokens": read,
          "cache_creation": [
            "ephemeral_1h_input_tokens": hour, "ephemeral_5m_input_tokens": short,
          ],
        ] as [String: Any],
      ] as [String: Any],
    ]
  }

  private func carried(_ records: [[String: Any]]) -> CarriedPrompt? {
    // Reduced as a transcript's records are, so the stamp has to survive that.
    ClaudeSessionStore.estimate(records.compactMap(CostLedger.reduce)).carried
  }

  func testTheClockRunsFromWhenTheLastRequestWentOut() throws {
    let prompt = try XCTUnwrap(
      carried([
        user(at: 0), response("a", at: 20, hour: 100_000),
        user(at: 60), response("b", at: 90, read: 100_000, hour: 50_000),
        response("b", at: 120, read: 100_000, hour: 50_000),
      ]))
    XCTAssertEqual(prompt.tokens, 150_000)
    XCTAssertEqual(prompt.expires, start.addingTimeInterval(60 + 3600))
  }

  func testAReadKeepsTheLifetimeOfTheLastWrite() throws {
    let hour = try XCTUnwrap(
      carried([
        user(at: 0), response("a", at: 1, hour: 10), user(at: 5), response("b", at: 6, read: 10),
      ]))
    XCTAssertEqual(hour.expires, start.addingTimeInterval(5 + 3600))
    let short = try XCTUnwrap(carried([user(at: 0), response("a", at: 1, short: 10)]))
    XCTAssertEqual(short.expires, start.addingTimeInterval(300))
  }

  func testACompactionLeavesNothingToPriceUntilARequestFollows() {
    let boundary: [String: Any] = [
      "type": "system", "subtype": "compact_boundary", "timestamp": stamp(30),
    ]
    let before = [user(at: 0), response("a", at: 1, hour: 100_000), boundary]
    XCTAssertNil(carried(before))
    XCTAssertEqual(
      carried(before + [user(at: 40), response("b", at: 41, hour: 9_000)])?.tokens, 9_000)
  }

  func testARequestThatUsedNoCacheClearsTheReadingAndOneThatMeasuredNothingDoesNot() throws {
    let cached = [user(at: 0), response("a", at: 1, hour: 250_000)]
    XCTAssertNil(carried(cached + [user(at: 5), response("b", at: 6, input: 3_000)]))
    XCTAssertEqual(carried(cached + [user(at: 5), response("b", at: 6)])?.tokens, 250_000)
  }

  func testWhatWasNotCachedIsPricedAsInput() throws {
    let prompt = try XCTUnwrap(
      carried([user(at: 0), response("a", at: 1, input: 200_000, hour: 50_000)]))
    XCTAssertEqual(prompt.tokens, 250_000)
    XCTAssertEqual(
      try XCTUnwrap(prompt.usd(on: "claude-opus-5-5", cached: true)), 0.81, accuracy: 1e-9)
  }

  func testMixedLifetimesShowNothingUntilTheCacheStartsOver() {
    let mixed = [user(at: 0), response("a", at: 1, hour: 50_000, short: 200_000)]
    XCTAssertNil(carried(mixed))
    let later = [user(at: 9), response("b", at: 10, read: 250_000, hour: 10)]
    XCTAssertNil(carried(mixed + later))
    let anew = [user(at: 9000), response("c", at: 9001, read: 10_000, hour: 250_000)]
    XCTAssertNotNil(carried(mixed + later + anew))
  }

  func testAWriteLongerThanWhatItReadStillMixesWithIt() {
    XCTAssertNil(
      carried([
        user(at: 0), response("a", at: 1, hour: 100_000),
        user(at: 5), response("b", at: 6, read: 100_000, short: 150_000),
      ]))
  }

  func testEachModelKeepsTheLifetimeOfItsOwnWrites() throws {
    let prompt = try XCTUnwrap(
      carried([
        user(at: 0), response("a", at: 1, short: 10_000),
        user(at: 5), response("b", at: 6, hour: 10_000, model: "claude-sonnet-5-5"),
        user(at: 9), response("c", at: 10, read: 10_000),
      ]))
    XCTAssertEqual(prompt.lifetime, 300)
  }

  func testARollbackOnDiskDropsTheAbandonedPrompt() {
    func linked(_ record: [String: Any], _ uuid: String, _ parent: String) -> [String: Any] {
      record.merging(["uuid": uuid, "parentUuid": parent]) { $1 }
    }
    let straight = [
      linked(user(at: 0), "u1", "none"), linked(response("a", at: 1, hour: 10_000), "a1", "u1"),
      linked(user(at: 5), "u2", "a1"),
      linked(response("b", at: 6, read: 10_000, hour: 240_000), "a2", "u2"),
    ]
    XCTAssertEqual(carried(straight + [linked(user(at: 9), "u3", "a2")])?.tokens, 250_000)
    let cut = straight + [linked(user(at: 9), "u3", "a1")]
    XCTAssertNil(carried(cut))
    XCTAssertEqual(
      carried(cut + [linked(response("c", at: 10, read: 10_000, hour: 50), "a3", "u3")])?.tokens,
      10_050)
    // A suffix the abandoned branch cached for five minutes is not in the prompt gone back to.
    let short = [
      linked(user(at: 0), "u1", "none"), linked(response("a", at: 1, hour: 10_000), "a1", "u1"),
      linked(user(at: 5), "u2", "a1"),
      linked(response("b", at: 6, read: 10_000, short: 500), "a2", "u2"),
      linked(user(at: 9), "u3", "a1"),
      linked(response("c", at: 10, read: 10_000, hour: 900), "a3", "u3"),
    ]
    XCTAssertEqual(carried(short)?.lifetime, 3600)
  }

  func testARollbackHidesThePriceUntilTheModelIsAskedAgain() {
    let session = AgentSession(worktreeID: UUID())
    session.rollBack(to: "a1", keeping: 0)
    XCTAssertTrue(session.carriedWasCut)
    func turn(answeredBy model: String) {
      session.apply(ClaudeEvent(type: "system", subtype: "init", payload: [:]))
      let message: [String: Any] = [
        "model": model, "content": [["type": "text", "text": "done"]],
      ]
      session.apply(ClaudeEvent(type: "assistant", subtype: nil, payload: ["message": message]))
      session.apply(ClaudeEvent(type: "result", subtype: "success", payload: [:]))
    }
    turn(answeredBy: "<synthetic>")
    XCTAssertTrue(session.carriedWasCut, "a local command is a turn and no request")
    turn(answeredBy: "claude-opus-5-5")
    XCTAssertFalse(session.carriedWasCut)
  }

  func testARollbackIsForgottenWithItsConversation() {
    let session = AgentSession(worktreeID: UUID())
    session.previousConversationIDs = [UUID()]
    session.rollBack(to: "a1", keeping: 0)
    session.resumePreviousConversation()
    XCTAssertFalse(session.carriedWasCut)
  }

  func testAPickedDefaultIsAChoiceAndAnUntouchedOneIsNot() throws {
    let session = AgentSession(worktreeID: UUID())
    XCTAssertNil(session.pickedModel)
    session.setModel("default")
    XCTAssertEqual(session.pickedModel, "default")
    session.reportedModel = "claude-opus-5-5"
    XCTAssertNil(session.pickedModel)
  }

  private func display(_ left: TimeInterval, model: String = "claude-opus-5-5[1m]")
    -> RunningColumnViewController.NextMessageDisplay?
  {
    let prompt = CarriedPrompt(
      model: "claude-opus-5-5", tokens: 250_000, lifetime: 3600,
      expires: start.addingTimeInterval(left))
    return RunningColumnViewController.nextMessageDisplay(prompt, model: model, now: start)
  }

  func testTheLabelCountsDownAndThenShowsThePriceWithoutTheCache() throws {
    let warm = try XCTUnwrap(display(41.5 * 60))
    XCTAssertEqual(warm.label, "next $0.05 · 42m")
    XCTAssertFalse(warm.expiring)
    XCTAssertEqual(try XCTUnwrap(warm.refresh), 30.05, accuracy: 0.001)
    XCTAssertTrue(warm.tooltip.contains("After that, cached anew: $2.00"))

    XCTAssertEqual(display(5 * 60)?.expiring, true)

    let cold = try XCTUnwrap(display(0))
    XCTAssertEqual(cold.label, "next $2.00 · uncached")
    XCTAssertNil(cold.refresh)
  }

  func testAnotherModelHasNoCacheOfTheConversation() throws {
    let other = try XCTUnwrap(display(3000, model: "claude-sonnet-5-5"))
    XCTAssertEqual(other.label, "next $1.00 · uncached")
    XCTAssertTrue(other.tooltip.contains("Not cached for the chosen model"))
    XCTAssertNil(display(3000, model: "unlisted"))
  }
}
