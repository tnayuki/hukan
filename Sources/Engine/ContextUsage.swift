/// The most recent context reading for one conversation. Each engine
/// supplies the window for the active model and its own category labels.
struct ContextUsage {
  struct Category {
    let name: String
    let tokens: Int
  }

  let categories: [Category]
  let totalTokens: Int
  let maxTokens: Int
  let percentage: Int

  init?(totalTokens: Int, maxTokens: Int, percentage: Int? = nil, categories: [Category]) {
    guard totalTokens >= 0, maxTokens > 0 else { return nil }
    let ratio = Double(totalTokens) / Double(maxTokens) * 100
    guard ratio < Double(Int.max) else { return nil }
    self.totalTokens = totalTokens
    self.maxTokens = maxTokens
    self.percentage = percentage ?? Int(ratio)
    self.categories = categories
  }

  /// Omit zero rows and the remainder of the window from the tooltip.
  var spent: [Category] {
    categories
      .filter { $0.tokens > 0 && $0.name != "Free space" }
      .sorted { $0.tokens > $1.tokens }
  }
}
