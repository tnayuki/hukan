import Foundation

/// Per-model token prices, used only to turn a transcript's recorded `usage` into an *estimated*
/// dollar figure. On a subscription (Max/Pro) no dollars are actually billed — this is the
/// "if it were API-metered" number, the same thing Claude Code's own `total_cost_usd` reports.
///
/// Rates are pinned here because Claude Code does not write a price into the transcript (only
/// token counts), and copied from Anthropic's pricing page (platform.claude.com/docs/en/about-
/// claude/pricing). They drift as models ship and prices change, so a model not in the table
/// yields no estimate rather than a wrong one.
struct ModelPricing {
  /// USD per 1M input tokens.
  let input: Double
  /// USD per 1M output tokens.
  let output: Double
  /// A cache hit's price as a fraction of `input`. 0.1 on most models; the newer ones charge less.
  var cacheRead = 0.1
  /// Higher input and output rates for a request whose prompt is over `threshold` tokens — input,
  /// cache reads and cache writes together. Each request is priced on its own; the cache
  /// multipliers apply to the higher input rate.
  var longPrompt: (threshold: Int, input: Double, output: Double)?
}

enum Pricing {
  /// Cache writes cost the same multiple of the input rate on every model.
  private static let cacheWrite5m = 1.25
  private static let cacheWrite1h = 2.0

  /// Rates by model id, as the transcript records it (`message.model`).
  private static let table: [String: ModelPricing] = [
    "claude-fable-5-2": ModelPricing(input: 8, output: 40, cacheRead: 0.025),
    "claude-mythos-5-2": ModelPricing(input: 8, output: 40, cacheRead: 0.025),
    "claude-fable-5-1": ModelPricing(input: 10, output: 50, cacheRead: 0.025),
    "claude-mythos-5-1": ModelPricing(input: 10, output: 50, cacheRead: 0.025),
    "claude-fable-5": ModelPricing(input: 10, output: 50),
    "claude-mythos-5": ModelPricing(input: 10, output: 50),
    "claude-opus-5-5": ModelPricing(input: 4, output: 20, cacheRead: 0.05),
    "claude-opus-5": ModelPricing(input: 5, output: 25),
    "claude-opus-4-8": ModelPricing(input: 5, output: 25),
    "claude-opus-4-7": ModelPricing(input: 5, output: 25),
    "claude-opus-4-6": ModelPricing(input: 5, output: 25),
    "claude-opus-4-5": ModelPricing(input: 5, output: 25),
    "claude-opus-4-1": ModelPricing(input: 15, output: 75),
    "claude-opus-4": ModelPricing(input: 15, output: 75),
    "claude-sonnet-5-5": ModelPricing(input: 2, output: 10, cacheRead: 0.05),
    "claude-sonnet-5": ModelPricing(input: 2, output: 10),
    "claude-sonnet-4-6": ModelPricing(input: 3, output: 15),
    "claude-sonnet-4-5": ModelPricing(input: 3, output: 15),
    "claude-sonnet-4": ModelPricing(input: 3, output: 15),
    "claude-haiku-5-5": ModelPricing(
      input: 0.1, output: 0.5,
      longPrompt: (threshold: 100_000, input: 0.5, output: 2.5)),
    "claude-haiku-4-5": ModelPricing(input: 1, output: 5),
  ]

  /// Resolve a model id to its rate. The id may carry a context suffix (`[1m]`) or a snapshot
  /// date (`claude-haiku-4-5-20251001`); anything else not in the table → nil (no estimate).
  /// Matching is exact rather than by family, since prices now differ between point releases.
  static func rate(forModel id: String) -> ModelPricing? {
    var m = id.lowercased()
    if let bracket = m.firstIndex(of: "[") { m = String(m[..<bracket]) }
    if let rate = table[m] { return rate }
    // A dated snapshot: the id, a dash, and eight digits.
    let parts = m.split(separator: "-")
    guard let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber) else { return nil }
    return table[parts.dropLast().joined(separator: "-")]
  }

  /// Estimated USD for one assistant message's `usage` object, or nil if the model is unknown.
  /// `usage` is the raw dictionary as recorded in the transcript / streamed by the engine.
  static func cost(model: String, usage: [String: Any]) -> Double? {
    guard var rate = rate(forModel: model) else { return nil }
    let input = (usage["input_tokens"] as? NSNumber)?.doubleValue ?? 0
    let output = (usage["output_tokens"] as? NSNumber)?.doubleValue ?? 0
    let read = (usage["cache_read_input_tokens"] as? NSNumber)?.doubleValue ?? 0

    // Cache writes: the newer breakdown splits 5m vs 1h (priced differently); the older flat
    // `cache_creation_input_tokens` is billed at the 5m rate.
    var write5m = 0.0
    var write1h = 0.0
    if let creation = usage["cache_creation"] as? [String: Any] {
      write5m = (creation["ephemeral_5m_input_tokens"] as? NSNumber)?.doubleValue ?? 0
      write1h = (creation["ephemeral_1h_input_tokens"] as? NSNumber)?.doubleValue ?? 0
    } else {
      write5m = (usage["cache_creation_input_tokens"] as? NSNumber)?.doubleValue ?? 0
    }

    if let long = rate.longPrompt, input + read + write5m + write1h > Double(long.threshold) {
      rate = ModelPricing(input: long.input, output: long.output, cacheRead: rate.cacheRead)
    }

    let tokens =
      input * rate.input
      + output * rate.output
      + read * rate.input * rate.cacheRead
      + write5m * rate.input * cacheWrite5m
      + write1h * rate.input * cacheWrite1h
    return tokens / 1_000_000
  }
}
