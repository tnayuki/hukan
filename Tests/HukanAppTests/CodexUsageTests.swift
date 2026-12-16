import XCTest

@testable import Hukan

final class CodexUsageTests: XCTestCase {
  private func usage(_ json: String) throws -> CodexUsage {
    let value = try JSONSerialization.jsonObject(with: Data(json.utf8))
    return CodexUsage(try XCTUnwrap(value as? [String: Any]))
  }

  func testAccountReadPrefersTheNamedPoolsAndUsesUnixSeconds() throws {
    let reading = try usage(
      """
      {
        "rateLimits": { "primary": { "usedPercent": 90 } },
        "rateLimitsByLimitId": {
          "codex": {
            "primary": { "usedPercent": 0, "windowDurationMins": 300, "resetsAt": 1730947200 },
            "secondary": { "usedPercent": 59, "windowDurationMins": 10080, "resetsAt": null }
          },
          "other": { "limitName": "Other model", "primary": { "usedPercent": 100 } }
        }
      }
      """)
    XCTAssertEqual(reading.pools.count, 2)
    let pool = try XCTUnwrap(reading.pools["codex"])
    XCTAssertEqual(pool.primary?.percent, 0)
    XCTAssertEqual(pool.primary?.minutes, 300)
    XCTAssertEqual(pool.primary?.resetsAt, Date(timeIntervalSince1970: 1_730_947_200))
    XCTAssertEqual(pool.secondary?.minutes, 10_080)
    XCTAssertEqual(pool.secondary?.percent, 59)
    XCTAssertNil(pool.secondary?.resetsAt)
    XCTAssertEqual(reading.pools["other"]?.name, "Other model")
    XCTAssertEqual(reading.pools["other"]?.primary?.percent, 100)
  }

  func testRollingNotificationsUpdateOnlyTheirOwnWindows() throws {
    var current = try usage(
      """
      {"rateLimits": {
        "limitName": "My plan",
        "primary": {"usedPercent": 6, "windowDurationMins": 300},
        "secondary": {"usedPercent": 24, "windowDurationMins": 10080}
      }}
      """)
    current.merge(
      try usage(
        #"{"rateLimits":{"limitId":"other","primary":{"usedPercent":72}}}"#))
    current.merge(
      try usage(
        """
        {"rateLimits":{"limitId":"codex","limitName":null,
          "primary":{"usedPercent":10,"windowDurationMins":300},"secondary":null}}
        """))
    let pool = try XCTUnwrap(current.pools["codex"])
    XCTAssertEqual(pool.name, "My plan")
    XCTAssertEqual(pool.primary?.percent, 10)
    XCTAssertEqual(pool.secondary?.percent, 24)
    XCTAssertEqual(current.pools["other"]?.primary?.percent, 72)
  }

  func testPercentOnlyUpdatesKeepTheWeekUntilItsDurationOrAllowanceChanges() throws {
    var current = try usage(
      """
      {"rateLimits":{"primary":{"usedPercent":74,"windowDurationMins":10080,"resetsAt":1797653263}}}
      """)
    current.merge(try usage(#"{"rateLimits":{"primary":{"usedPercent":75}}}"#))
    XCTAssertEqual(current.pools["codex"]?.primary?.minutes, 10_080)
    XCTAssertEqual(
      current.pools["codex"]?.primary?.resetsAt, Date(timeIntervalSince1970: 1_797_653_263))
    current.merge(try usage(#"{"rateLimits":{"primary":{"usedPercent":0}}}"#))
    XCTAssertNil(current.pools["codex"]?.primary?.resetsAt)
    current.merge(try usage(#"{"rateLimits":{"primary":{"usedPercent":2,"resetsAt":1797979084}}}"#))
    XCTAssertEqual(
      current.pools["codex"]?.primary?.resetsAt, Date(timeIntervalSince1970: 1_797_979_084))
    current.merge(
      try usage(#"{"rateLimits":{"primary":{"usedPercent":3,"windowDurationMins":300}}}"#))
    XCTAssertEqual(current.pools["codex"]?.primary?.minutes, 300)
    XCTAssertNil(current.pools["codex"]?.primary?.resetsAt)
  }

  func testMissingAndInvalidWindowsDoNotBecomeZero() throws {
    for raw in ["null", "true", "-1", "101", "9.5", "\"25\""] {
      let result = try usage(
        """
        {"rateLimits":{"primary":{"usedPercent":\(raw)},"secondary":null}}
        """)
      XCTAssertTrue(result.pools.isEmpty, raw)
    }
    XCTAssertTrue(try usage(#"{"rateLimits":{"credits":{"hasCredits":true}}}"#).pools.isEmpty)
    XCTAssertTrue(try usage(#"{"tokenUsage":{"last":{"totalTokens":1500}}}"#).pools.isEmpty)
  }
}
