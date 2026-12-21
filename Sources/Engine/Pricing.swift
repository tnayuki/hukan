import Foundation

/// Disjoint token counts for the session header. Both cache-write lifetimes
/// share one row. Reasoning is included in output.
struct TokenTotals: Equatable {
  var input = 0
  var output = 0
  var cacheRead = 0
  var cacheWrite = 0

  var total: Int { input + output + cacheRead + cacheWrite }
  var isEmpty: Bool { input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 }

  mutating func add(_ other: TokenTotals) {
    input += other.input
    output += other.output
    cacheRead += other.cacheRead
    cacheWrite += other.cacheWrite
  }
}

/// Each engine identifies a distinct response and decodes its token categories.
/// Once counted, the same responses feed the dollar figure and both tooltip totals.
struct CostEstimate: Equatable {
  var usd: Double?
  var approximate = false
  private(set) var tokens = TokenTotals()
  private(set) var byModel: [String: TokenTotals] = [:]

  /// Where a Claude Code session's spending went (`CostLedger`); nil on Codex, whose rollout
  /// does not say which tool a response's prompt grew by.
  var breakdown: CostBreakdown?

  /// What the next message sends again (`ClaudeSessionStore.carriedPrompt`); nil on Codex, whose
  /// rollout does not say how long its cache is kept.
  var carried: CarriedPrompt?

  mutating func add(_ counts: TokenTotals, model: String?, cost: Double?) {
    guard !counts.isEmpty else { return }
    tokens.add(counts)
    byModel[model ?? "", default: TokenTotals()].add(counts)
    if let cost {
      usd = (usd ?? 0) + cost
    } else {
      approximate = true
    }
  }

  /// Add a subagent's estimate in: a subagent is the conversation's spending too, made by one of
  /// its tool calls, and Claude Code writes it to a file of its own. Usage it could not price
  /// leaves the total short, which is what `approximate` says.
  mutating func add(subagent other: CostEstimate) {
    tokens.add(other.tokens)
    byModel.merge(other.byModel) { mine, theirs in
      var sum = mine
      sum.add(theirs)
      return sum
    }
    if let spent = other.usd { usd = (usd ?? 0) + spent }
    approximate = approximate || other.approximate
    var mine = breakdown ?? CostBreakdown()
    mine.add(subagent: other)
    breakdown = mine
  }
}

/// The conversation as its last request sent it, which is what the next one sends again: read
/// from the cache while that is kept, written to it anew afterwards — forty times the price on
/// the current models with the one-hour cache. The next message's own words and the last answer
/// come on top.
struct CarriedPrompt: Equatable {
  let model: String
  let tokens: Int
  /// The part of `tokens` the last request neither read from the cache nor wrote to it.
  var uncached = 0
  /// How long the engine asked for the cache to be kept: an hour, or five minutes.
  let lifetime: TimeInterval
  /// When the cache goes. Every request that reads it starts the lifetime over.
  let expires: Date

  /// What sending it on `model` costs, from the cache or without it. Nil for a model with no price.
  func usd(on model: String, cached: Bool) -> Double? {
    guard let rate = Pricing.rate(forModel: model) else { return nil }
    if cached { return rate.cost(TokenTotals(input: uncached, cacheRead: tokens - uncached)) }
    // One-hour writes cost twice the input rate in place of the default multiple.
    let extra = lifetime > 300 ? Double(tokens) * (2 - rate.cacheWrite) : 0
    return rate.cost(TokenTotals(cacheWrite: tokens), extraWriteUnits: extra)
  }
}

/// API prices for a single response. Longer prompts can have different rates
/// even inside one turn. Cache reads and writes use the applicable input rate.
struct ModelPricing {
  /// USD per 1M input tokens.
  let input: Double
  /// USD per 1M output tokens.
  let output: Double
  /// A cache hit's price as a fraction of `input`. 0.1 on most models; the newer ones charge less.
  var cacheRead = 0.1
  var cacheWrite = 1.25
  /// Higher input and output rates for a request whose prompt is over `threshold` tokens — input,
  /// cache reads and cache writes together. Each request is priced on its own; the cache
  /// multipliers apply to the higher input rate.
  var longPrompt: (threshold: Int, input: Double, output: Double)?

  func cost(_ tokens: TokenTotals, extraWriteUnits: Double = 0) -> Double {
    let rates = rates(prompt: Double(tokens.input + tokens.cacheRead + tokens.cacheWrite))
    let units =
      Double(tokens.input) + Double(tokens.cacheRead) * cacheRead
      + Double(tokens.cacheWrite) * cacheWrite + extraWriteUnits
    return (units * rates.input + Double(tokens.output) * rates.output) / 1_000_000
  }

  /// The input and output rates a response is billed at when its prompt holds `prompt` tokens.
  func rates(prompt: Double) -> (input: Double, output: Double) {
    guard let long = longPrompt, prompt > Double(long.threshold) else { return (input, output) }
    return (long.input, long.output)
  }
}

/// USD per million tokens from platform.claude.com/docs/en/about-claude/pricing.
enum Pricing {
  /// Rates by model id, as the transcript records it (`message.model`).
  private static let table: [String: ModelPricing] = [
    "claude-fable-5-2": ModelPricing(input: 8, output: 40, cacheRead: 0.025),
    "claude-mythos-5-2": ModelPricing(input: 8, output: 40, cacheRead: 0.025),
    "claude-fable-5-1": ModelPricing(input: 10, output: 50, cacheRead: 0.025),
    "claude-mythos-5-1": ModelPricing(input: 10, output: 50, cacheRead: 0.025),
    "claude-fable-5": ModelPricing(input: 10, output: 50),
    "claude-mythos-5": ModelPricing(input: 10, output: 50),
    "claude-opus-5-6": ModelPricing(input: 4, output: 20, cacheRead: 0.05),
    "claude-opus-5-5": ModelPricing(input: 4, output: 20, cacheRead: 0.05),
    "claude-opus-5": ModelPricing(input: 5, output: 25),
    "claude-opus-4-8": ModelPricing(input: 5, output: 25),
    "claude-opus-4-7": ModelPricing(input: 5, output: 25),
    "claude-opus-4-6": ModelPricing(input: 5, output: 25),
    "claude-opus-4-5": ModelPricing(input: 5, output: 25),
    "claude-opus-4-1": ModelPricing(input: 15, output: 75),
    "claude-opus-4": ModelPricing(input: 15, output: 75),
    "claude-sonnet-5-6": ModelPricing(input: 2, output: 10, cacheRead: 0.05),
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

  /// Claude records disjoint inputs and a cache-write breakdown by lifetime.
  /// Older transcripts give just the total written at the five-minute rate.
  static func response(model: String?, usage: [String: Any]) -> (tokens: TokenTotals, cost: Double?)
  {
    let creation = usage["cache_creation"] as? [String: Any]
    let short = creation?["ephemeral_5m_input_tokens"] as? Int ?? 0
    let extended = creation?["ephemeral_1h_input_tokens"] as? Int ?? 0
    let counts = TokenTotals(
      input: usage["input_tokens"] as? Int ?? 0,
      output: usage["output_tokens"] as? Int ?? 0,
      cacheRead: usage["cache_read_input_tokens"] as? Int ?? 0,
      cacheWrite: creation == nil
        ? usage["cache_creation_input_tokens"] as? Int ?? 0 : short + extended)
    let cost = model.flatMap(rate(forModel:)).map {
      // One-hour writes cost twice the input rate in place of the default multiple.
      $0.cost(counts, extraWriteUnits: Double(extended) * (2 - $0.cacheWrite))
    }
    return (counts, cost)
  }

  static func cost(model: String, usage: [String: Any]) -> Double? {
    response(model: model, usage: usage).cost
  }

  /// What one search of the web search tool costs on top of its tokens: $10 per 1,000 searches
  /// on the Claude API. A search that failed is not billed, and the engine counts only the ones
  /// it ran (`searchCount` on a WebSearch result).
  static let webSearch = 0.01
}
