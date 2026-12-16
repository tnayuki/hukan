import Foundation

/// Decisions are correlated by the server's request id, not by the item being approved.
/// Several approvals can be outstanding for the same command.
struct CodexDecision {
  typealias Object = CodexServer.Object
  let id: Any
  let key: String
  let title: String
  /// What the card asks about, in the place a Claude Code card names its tool: the transcript's
  /// "→ denied …" and an outside client's view of the card both read it.
  let toolName: String
  let detail: String
  let questions: [Object]
  private let permissionRequest: Object?
  private let refusal: String

  static func key(for id: Any) -> String? {
    if let string = id as? String { return "s-" + string }
    if let number = id as? Int { return "n-\(number)" }
    return nil
  }

  init?(id: Any, method: String, params: Object, changes: [Object]? = nil) {
    guard let key = Self.key(for: id) else { return nil }
    self.id = id
    self.key = key
    var lines: [String] = []
    var permissions: Object?
    var questions: [Object] = []
    var refusal = "decline"
    let reason = (params["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let question = reason.flatMap { $0.isEmpty ? nil : $0 }
    if method != "item/commandExecution/requestApproval", let question { lines.append(question) }
    if let cwd = params["cwd"] as? String { lines.append(cwd) }
    func describe(_ value: Any?) -> String? {
      guard let value, JSONSerialization.isValidJSONObject(value),
        let data = try? JSONSerialization.data(
          withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
      else { return nil }
      return String(decoding: data, as: UTF8.self)
    }
    switch method {
    case "item/commandExecution/requestApproval":
      if let available = params["availableDecisions"] as? [Any] {
        let choices = available.compactMap { $0 as? String }
        guard choices.contains("accept"), choices.contains("decline") || choices.contains("cancel")
        else { return nil }
        refusal = choices.contains("decline") ? "decline" : "cancel"
      }
      let network = describe(params["networkApprovalContext"])
      let command = params["command"] as? String
      guard network != nil || command?.isEmpty == false else { return nil }
      // Codex asks the person a question in reason. Keep the literal command and
      // the scope of the request independently visible below it.
      title =
        question ?? (network == nil ? "Allow this Codex command?" : "Allow Codex network access?")
      toolName = network == nil ? "Command" : "Network access"
      lines += [command, network, describe(params["additionalPermissions"])].compactMap { $0 }
    case "item/fileChange/requestApproval":
      title = "Allow these Codex file changes?"
      toolName = "File changes"
      if let root = params["grantRoot"] as? String {
        lines.append("Write access requested under \(root)")
      }
      for change in changes ?? [] {
        if let file = change["path"] as? String { lines.append(file) }
        if let diff = change["diff"] as? String { lines.append(diff) }
      }
      guard !lines.isEmpty else { return nil }
    case "item/permissions/requestApproval":
      title = "Allow these permissions for this Codex turn?"
      toolName = "Permissions"
      guard let requested = params["permissions"] as? Object else { return nil }
      let grant = requested.filter {
        ["network", "fileSystem"].contains($0.key) && !($0.value is NSNull)
      }
      guard !grant.isEmpty, let text = describe(grant) else { return nil }
      permissions = grant
      lines.append(text)
    case "item/tool/requestUserInput":
      title = "Codex"
      toolName = "Question"
      guard let items = params["questions"] as? [Object], !items.isEmpty,
        items.allSatisfy({
          $0["id"] is String && $0["question"] is String && $0["isSecret"] as? Bool != true
        }),
        Set(items.compactMap { $0["id"] as? String }).count == items.count
      else { return nil }
      questions = items
    default: return nil
    }
    detail = lines.joined(separator: "\n")
    self.questions = questions
    self.refusal = refusal
    permissionRequest = permissions
  }

  func reply(allow: Bool, answers: [String] = []) -> Object {
    if !questions.isEmpty {
      var values: Object = [:]
      for (question, answer) in zip(questions, answers) {
        if let key = question["id"] as? String {
          values[key] = ["answers": answer.isEmpty ? [] : [answer]]
        }
      }
      return ["answers": values]
    }
    if let permissionRequest {
      return ["permissions": allow ? permissionRequest : Object(), "scope": "turn"]
    }
    return ["decision": allow ? "accept" : refusal]
  }
}
