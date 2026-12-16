import XCTest

@testable import Hukan

/// The `get_usage` reply, read the way the toolbar reads it. The payloads here are captured from
/// a real engine, trimmed to the fields the parser looks at plus enough of their neighbours to
/// prove it picks the right ones.
final class ClaudeUsageTests: XCTestCase {
  private func payload(_ json: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
    return try XCTUnwrap(object as? [String: Any])
  }

  /// A Max account: the rolling session window, the "all models" week, and one model-scoped week.
  /// The scoped bar keeps its model name for the tooltip.
  func testReadsTheNormalizedLimits() throws {
    let snapshot = try XCTUnwrap(
      ClaudeUsage.parse(
        payload(
          """
          {
            "subscription_type": "max",
            "rate_limits_available": true,
            "rate_limits": {
              "five_hour": { "utilization": 35, "resets_at": "2026-08-26T22:19:59.898770+00:00" },
              "limits": [
                { "kind": "session", "group": "session", "percent": 35,
                  "resets_at": "2026-08-26T22:19:59.898770+00:00", "scope": null },
                { "kind": "weekly_all", "group": "weekly", "percent": 31,
                  "resets_at": "2026-09-01T07:59:59.898790+00:00", "scope": null },
                { "kind": "weekly_scoped", "group": "weekly", "percent": 21,
                  "resets_at": "2026-09-01T07:59:59.899038+00:00",
                  "scope": { "model": { "display_name": "Fable", "id": null } } }
              ]
            }
          }
          """)))

    XCTAssertEqual(snapshot.session?.percent, 35)
    XCTAssertEqual(snapshot.session?.label, "session")
    XCTAssertEqual(snapshot.weekly.map(\.label), ["all models", "Fable"])
    XCTAssertEqual(snapshot.weekly.map(\.percent), [31, 21])
  }

  func testMissingFiveHourWindowDoesNotDependOnTheSubscriptionName() throws {
    let snapshot = try XCTUnwrap(
      ClaudeUsage.parse(
        payload(
          """
          {
            "subscription_type": "max",
            "rate_limits_available": true,
            "rate_limits": {
              "five_hour": null,
              "seven_day": { "utilization": 3, "resets_at": "2026-12-22T08:00:00.083504+00:00" }
            }
          }
          """)))
    XCTAssertNil(snapshot.session)
    XCTAssertEqual(snapshot.weekly.map(\.percent), [3])
    XCTAssertEqual(snapshot.weekly.first?.label, "all models")
    XCTAssertNotNil(snapshot.weekly.first?.resetsAt)
  }

  func testRawWindowsFillGapsWithoutReplacingOrDuplicatingNormalizedLimits() throws {
    let snapshot = try XCTUnwrap(
      ClaudeUsage.parse(
        payload(
          """
          {
            "rate_limits": {
              "five_hour": { "utilization": 0 },
              "seven_day": { "utilization": 80 },
              "limits": [
                { "group": "weekly", "kind": "weekly_all", "percent": 31 },
                { "group": "weekly", "kind": "weekly_scoped", "percent": 19,
                  "scope": { "model": { "display_name": "Fable" } } }
              ]
            }
          }
          """)))
    XCTAssertEqual(snapshot.session?.percent, 0)
    XCTAssertEqual(snapshot.weekly.map(\.percent), [31, 19])
    XCTAssertNil(
      ClaudeUsage.parse(
        try payload(#"{"rate_limits":{"five_hour":{"utilization":false},"seven_day":null}}"#)))
    XCTAssertNil(
      ClaudeUsage.parse(
        try payload(
          #"{"rate_limits_available":false,"rate_limits":{"seven_day":{"utilization":7}}}"#)))
  }

  @MainActor
  func testFiveHoursAloneKeepsItsDurationAndScopedWeeksKeepTheirNames() throws {
    let snapshot = try XCTUnwrap(
      ClaudeUsage.parse(
        payload(#"{"rate_limits":{"five_hour":{"utilization":0},"seven_day":null}}"#)))
    let usage = PlanUsage(claude: snapshot)
    XCTAssertEqual(usage.headline.string, "\u{fffc}  5h 0%")
    XCTAssertTrue(try XCTUnwrap(usage.tooltip).contains("Claude · 5h · 0% used · 100% left"))
    let bar = ClaudeUsage.Limit(label: "Fable", percent: 21, resetsAt: nil)
    let scoped = PlanUsage(claude: .init(session: nil, weekly: [bar]))
    XCTAssertEqual(scoped.headline.string, "\u{fffc}  Fable 21%")
    let week = ClaudeUsage.Limit(label: "all models", percent: 8, resetsAt: nil)
    let all = PlanUsage(claude: .init(session: nil, weekly: [bar, week]))
    XCTAssertEqual(all.headline.string, "\u{fffc}  8%")
    XCTAssertTrue(try XCTUnwrap(all.tooltip).contains("Week (Fable) · 21% used"))
  }

  /// `resets_at` carries fractional seconds, which `ISO8601DateFormatter` refuses by default —
  /// the whole reading would come back with no reset times at all.
  func testParsesFractionalSecondTimestamps() throws {
    let withFraction = try XCTUnwrap(
      ClaudeUsage.date(fromISO8601: "2026-08-26T22:19:59.898770+00:00"))
    let without = try XCTUnwrap(ClaudeUsage.date(fromISO8601: "2026-08-26T22:19:59+00:00"))
    XCTAssertEqual(withFraction.timeIntervalSince1970, without.timeIntervalSince1970, accuracy: 1)
  }

  /// An API-key, Bedrock or Vertex session: the responses carry no rate-limit headers, so there
  /// are no plan limits to show and the toolbar item must stay hidden rather than read zero.
  func testNoPlanLimitsReadsAsNothing() throws {
    XCTAssertNil(
      ClaudeUsage.parse(
        try payload(#"{ "rate_limits_available": false, "rate_limits": { "limits": [] } }"#)))
    XCTAssertNil(ClaudeUsage.parse(try payload(#"{ "session": { "total_cost_usd": 0 } }"#)))
  }

  /// A window the parser does not know about is skipped rather than mislabelled — the engine
  /// tracks several that come and go, and a new `group` must not land in the weekly row.
  func testUnknownGroupsAreSkipped() throws {
    let snapshot = try XCTUnwrap(
      ClaudeUsage.parse(
        payload(
          """
          {
            "rate_limits_available": true,
            "rate_limits": { "limits": [
              { "kind": "session", "group": "session", "percent": 4, "resets_at": null },
              { "kind": "something_new", "group": "monthly", "percent": 99, "resets_at": null }
            ] }
          }
          """)))
    XCTAssertEqual(snapshot.session?.percent, 4)
    XCTAssertNil(snapshot.session?.resetsAt)
    XCTAssertTrue(snapshot.weekly.isEmpty)
  }
}
