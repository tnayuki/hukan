import Foundation

/// The live event and its saved counterpart use different spellings. Cache reads
/// are already included in input, reasoning in output. Keep those rows disjoint.
struct CodexTokens {
  typealias Object = CodexServer.Object
  let context: ContextUsage?
  let total: Int?
  let request: TokenTotals?

  static func count(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
      let n = Int(exactly: number), n >= 0
    else { return nil }
    return n
  }

  init?(_ usage: Object) {
    func count(_ row: Object, _ live: String, _ saved: String) -> Int? {
      Self.count(row[live] ?? row[saved])
    }
    guard let last = (usage["last"] ?? usage["last_token_usage"]) as? Object else { return nil }
    total = ((usage["total"] ?? usage["total_token_usage"]) as? Object).flatMap {
      count($0, "totalTokens", "total_tokens")
    }
    // A CLI can report a billable response without knowing the model's window,
    // or a context size without the breakdown needed to price it.
    if let input = count(last, "inputTokens", "input_tokens"),
      let output = count(last, "outputTokens", "output_tokens"),
      let read = Self.count(last["cachedInputTokens"] ?? last["cached_input_tokens"] ?? 0),
      let written = Self.count(
        last["cacheWriteInputTokens"] ?? last["cache_write_input_tokens"] ?? 0),
      read <= input, written <= input - read, input <= Int.max - output
    {
      request = TokenTotals(
        input: input - read - written, output: output, cacheRead: read, cacheWrite: written)
    } else {
      request = nil
    }

    if let tokens = count(last, "totalTokens", "total_tokens"),
      let window = count(usage, "modelContextWindow", "model_context_window")
    {
      var categories: [ContextUsage.Category] = []
      if let request {
        let reasoning = min(
          request.output, count(last, "reasoningOutputTokens", "reasoning_output_tokens") ?? 0)
        categories = [
          .init(name: "Uncached input", tokens: request.input),
          .init(name: "Cached input", tokens: request.cacheRead),
          .init(name: "Cache write", tokens: request.cacheWrite),
          .init(name: "Output", tokens: request.output - reasoning),
          .init(name: "Reasoning", tokens: reasoning),
        ]
      }
      context = ContextUsage(totalTokens: tokens, maxTokens: window, categories: categories)
    } else {
      context = nil
    }
    guard context != nil || (request != nil && total != nil) else { return nil }
  }
}

/// Codex reports rolling limits for one or more pools. A read describes the account,
/// while a notification can carry just one window of one pool.
struct CodexUsage: Equatable {
  typealias Object = CodexServer.Object

  struct Window: Equatable {
    let percent: Int
    private(set) var minutes: Int?
    private(set) var resetsAt: Date?

    init?(_ value: Any?) {
      func integer(_ field: Any?) -> Int? {
        guard let number = field as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return Int(exactly: number)
      }
      guard let row = value as? Object, let percent = integer(row["usedPercent"]),
        (0...100).contains(percent)
      else { return nil }
      self.percent = percent
      minutes = integer(row["windowDurationMins"]).flatMap { $0 > 0 ? $0 : nil }
      resetsAt = integer(row["resetsAt"]).flatMap {
        $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil
      }
    }

    /// Only usedPercent is required in a notification. A change of duration
    /// or a fresh allowance invalidates the previous window's reset time.
    func updating(_ previous: Window?) -> Window {
      guard let previous else { return self }
      var result = self
      result.minutes = minutes ?? previous.minutes
      if result.minutes == previous.minutes, percent >= previous.percent {
        result.resetsAt = resetsAt ?? previous.resetsAt
      }
      return result
    }
  }

  struct Pool: Equatable {
    let id: String
    var name: String?
    var primary: Window?
    var secondary: Window?

    mutating func merge(_ update: Pool) {
      name = update.name ?? name
      if let next = update.primary { primary = next.updating(primary) }
      if let next = update.secondary { secondary = next.updating(secondary) }
    }
  }

  private(set) var pools: [String: Pool] = [:]

  /// The named pools take precedence over their single-pool compatibility copy.
  /// Older servers omit the id of the main Codex pool.
  init(_ payload: Object = [:]) {
    func add(_ row: Object, key: String? = nil) {
      let id = key ?? row["limitId"] as? String ?? "codex"
      let pool = Pool(
        id: id, name: row["limitName"] as? String,
        primary: Window(row["primary"]), secondary: Window(row["secondary"]))
      guard pool.primary != nil || pool.secondary != nil else { return }
      pools[id] = pool
    }
    if let row = payload["rateLimits"] as? Object { add(row) }
    if let rows = payload["rateLimitsByLimitId"] as? Object {
      for (id, value) in rows {
        if let row = value as? Object { add(row, key: id) }
      }
    }
  }

  mutating func merge(_ update: CodexUsage) {
    for (id, pool) in update.pools {
      pools[id, default: Pool(id: id)].merge(pool)
    }
  }

  /// A nil answer is a failed read. An empty answer means there are no rolling limits.
  static func read(
    from server: CodexServer, threadID: String? = nil, completion: @escaping (CodexUsage?) -> Void
  ) {
    var params: Object = ["excludeResetCreditDetails": true]
    params["threadId"] = threadID
    server.request("account/rateLimits/read", params) { result in
      guard case .success(let value) = result,
        value["rateLimits"] is Object || value["rateLimitsByLimitId"] is Object
      else { return completion(nil) }
      completion(CodexUsage(value))
    }
  }
}
