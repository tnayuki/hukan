import Foundation

/// The account endpoint can return a thread's own dollar usage, a dollar
/// estimate, or credits alone. Keep the units separate. A plan's credit price
/// can vary, so hukan never converts credits to dollars.
struct CodexCostReport: Equatable {
  typealias Object = CodexServer.Object
  let usd: Double?
  let native: Bool
  let credits: Double?
  /// A reader may have no local rollout. The service can still break usage
  /// down by model, with several speeds or reasoning levels for each one.
  private(set) var tokensByModel: [String: Int] = [:]

  init?(_ response: Object, threadID: String) {
    guard let row = response["threadUsage"] as? Object,
      !threadID.isEmpty, row["threadId"] as? String == threadID
    else { return nil }
    func amount(_ key: String) -> Double? {
      CodexTokens.count(row[key]).map { Double($0) / 1_000_000 }
    }
    let dollars = amount("nativeUsageUsdMicros")
    native = dollars != nil
    usd = dollars ?? amount("estimatedUsageUsdMicros").flatMap { $0 > 0 ? $0 : nil }
    credits = amount("estimatedUsageCreditsMicros")
    guard usd != nil || (credits ?? 0) > 0 else { return nil }
    for group in row["groups"] as? [Object] ?? [] {
      guard let model = group["model"] as? String, !model.isEmpty,
        let tokens = CodexTokens.count(group["totalTokens"]), tokens > 0,
        tokens <= Int.max - (tokensByModel[model] ?? 0)
      else { continue }
      tokensByModel[model, default: 0] += tokens
    }
  }

  static func read(
    from server: CodexServer, threadID: String, completion: @escaping (CodexCostReport?) -> Void
  ) {
    server.request("account/usage/read", ["threadId": threadID]) { result in
      completion((try? result.get()).flatMap { CodexCostReport($0, threadID: threadID) })
    }
  }
}

extension CodexTokens {
  /// Limit updates can repeat the same counts. Forks can start with the
  /// parent's cumulative usage. Price only the last response on each advance.
  @discardableResult
  func record(in cost: inout CostEstimate, model: String?, runningTotal: inout Int?) -> Bool {
    let previous = runningTotal
    guard let total, total > (previous ?? 0) else { return false }
    runningTotal = total
    guard let request, !request.isEmpty else {
      cost.approximate = true
      return true
    }
    let delta = total - (previous ?? 0)
    let count = request.total
    guard delta >= count else {
      cost.approximate = true
      return true
    }
    if previous != nil && delta > count { cost.approximate = true }
    cost.add(request, model: model, cost: model.flatMap(ModelPricing.codex)?.cost(request))
    return true
  }
}

extension ModelPricing {
  /// Standard USD per million tokens, developers.openai.com/api/docs/pricing
  /// and the individual model pages. Assume the default cache lifetime. Accept
  /// dated snapshots and require a known model for the remaining name.
  static func codex(_ model: String) -> ModelPricing? {
    let name = model.lowercased().replacingOccurrences(
      of: #"-[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, with: "", options: .regularExpression)
    let input: Double
    let read: Double
    let output: Double
    switch name {
    case "gpt-6.3-astra", "gpt-6.2-astra": (input, read, output) = (8, 0.40, 40)
    case "gpt-6.2-sol", "gpt-6.1-sol": (input, read, output) = (2, 0.10, 10)
    case "gpt-6.1-terra": (input, read, output) = (1, 0.05, 5)
    case "gpt-6-astra": (input, read, output) = (10, 1, 50)
    case "gpt-6-sol": (input, read, output) = (2, 0.20, 10)
    case "gpt-6-luna": (input, read, output) = (0.10, 0.01, 0.50)
    case "gpt-5.6-sol", "gpt-5.5": (input, read, output) = (5, 0.50, 30)
    case "gpt-5.6-terra": (input, read, output) = (2, 0.20, 12)
    case "gpt-5.6-luna": (input, read, output) = (0.20, 0.02, 1.20)
    case "gpt-5.4": (input, read, output) = (2.50, 0.25, 15)
    case "gpt-5.4-mini": (input, read, output) = (0.75, 0.075, 4.50)
    case "gpt-5.4-nano": (input, read, output) = (0.20, 0.02, 1.25)
    case "gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.2": (input, read, output) = (1.75, 0.175, 14)
    case "gpt-5.1-codex-max", "gpt-5.1-codex", "gpt-5.1", "gpt-5-codex", "gpt-5":
      (input, read, output) = (1.25, 0.125, 10)
    case "gpt-5.1-codex-mini", "gpt-5-mini": (input, read, output) = (0.25, 0.025, 2)
    case "gpt-5-nano": (input, read, output) = (0.05, 0.005, 0.40)
    default: return nil
    }
    let writes = name.hasPrefix("gpt-6") || name.hasPrefix("gpt-5.6-")
    let longContext = writes || name == "gpt-5.5" || name == "gpt-5.4"
    return ModelPricing(
      input: input, output: output, cacheRead: read / input, cacheWrite: writes ? 1.25 : 1,
      longPrompt: longContext ? (272_000, input * 2, output * 1.5) : nil)
  }
}
