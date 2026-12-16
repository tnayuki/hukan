import Foundation

/// Claude Code's get_context_usage can measure the percentage against a
/// different raw window, so preserve the reported percentage when present.
extension ContextUsage {
  init?(payload: [String: Any]) {
    guard let total = payload["totalTokens"] as? Int, let max = payload["maxTokens"] as? Int
    else { return nil }
    let categories = (payload["categories"] as? [[String: Any]] ?? []).compactMap {
      row -> Category? in
      guard let name = row["name"] as? String, let tokens = row["tokens"] as? Int
      else { return nil }
      return Category(name: name, tokens: tokens)
    }
    self.init(
      totalTokens: total, maxTokens: max,
      percentage: (payload["percentage"] as? NSNumber)?.intValue, categories: categories)
  }
}
