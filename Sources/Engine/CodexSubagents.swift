import Foundation

/// A writer sees notifications for several threads. Only the parent can introduce
/// a child, and a child can only update its own activity or retire itself.
struct CodexSubagents {
  typealias Object = CodexServer.Object

  struct Agent: Equatable {
    let id: String
    var description: String
    var lastTool: String?
  }

  private(set) var running: [Agent] = []

  mutating func observe(_ method: String, _ params: Object, parent: String, turn: String?) {
    if method == "thread/started", let thread = params["thread"] as? Object,
      thread["parentThreadId"] as? String == parent, let id = thread["id"] as? String,
      id != parent, turn != nil
    {
      start(id, name: thread["agentNickname"] as? String ?? thread["agentRole"] as? String)
      return
    }
    guard let thread = params["threadId"] as? String else { return }
    if thread != parent {
      guard let index = running.firstIndex(where: { $0.id == thread }) else { return }
      switch method {
      case "thread/closed", "turn/completed":
        running.remove(at: index)
      case "thread/status/changed":
        takeStatus(params["status"] as? Object, for: thread)
      case "item/started":
        if let item = params["item"] as? Object, let tool = Self.label(item) {
          running[index].lastTool = tool
        }
      default: break
      }
      return
    }
    guard method == "item/started" || method == "item/completed",
      let item = params["item"] as? Object
    else { return }
    let current = turn != nil && params["turnId"] as? String == turn
    switch item["type"] as? String {
    case "subAgentActivity":
      guard let id = item["agentThreadId"] as? String, id != parent,
        current || (turn == nil && running.contains(where: { $0.id == id }))
      else { return }
      switch item["kind"] as? String {
      case "started", "interacted":
        if current { start(id, name: item["agentPath"] as? String) }
      case "interrupted", "completed": finish(id)
      default: break
      }
    case "collabAgentToolCall":
      guard current, item["senderThreadId"] as? String == parent,
        let tool = item["tool"] as? String, item["status"] as? String != "failed"
      else { return }
      let states = item["agentsStates"] as? [String: Object] ?? [:]
      let receivers = item["receiverThreadIds"] as? [String] ?? []
      for id in receivers + states.keys.filter({ !receivers.contains($0) }).sorted()
      where id != parent {
        let status = states[id]?["status"] as? String
        let succeeded = method == "item/completed" && item["status"] as? String == "completed"
        if succeeded, tool == "closeAgent" || tool == "interruptAgent" {
          finish(id)
        } else if let status,
          ["completed", "interrupted", "errored", "shutdown", "notFound"].contains(status)
        {
          finish(id)
        } else if status == "running" || status == "pendingInit"
          || (succeeded && ["spawnAgent", "resumeAgent", "followupTask"].contains(tool))
        {
          let prompt =
            ["spawnAgent", "followupTask"].contains(tool) ? item["prompt"] as? String : nil
          start(id, name: prompt, replace: prompt != nil)
        }
      }
    default: break
    }
  }

  mutating func takeStatus(_ status: Object?, for id: String) {
    switch status?["type"] as? String {
    case "idle", "systemError", "notLoaded": finish(id)
    default: break
    }
  }

  private mutating func start(_ id: String, name: String?, replace: Bool = false) {
    guard !id.isEmpty else { return }
    let first = name?.split(whereSeparator: \.isNewline).first?.prefix(180)
      .trimmingCharacters(in: .whitespaces)
    let label = first.flatMap { $0.isEmpty ? nil : $0 }
    if let index = running.firstIndex(where: { $0.id == id }) {
      if let label, replace || running[index].description == "Subagent" {
        running[index].description = label
      }
    } else {
      running.append(Agent(id: id, description: label ?? "Subagent"))
    }
  }

  private mutating func finish(_ id: String) {
    running.removeAll { $0.id == id }
  }

  private static func label(_ item: Object) -> String? {
    switch item["type"] as? String {
    case "commandExecution": return "Command"
    case "fileChange": return "Patch"
    case "webSearch": return "Search"
    case "imageView": return "View image"
    case "mcpToolCall", "dynamicToolCall", "collabAgentToolCall":
      return item["tool"] as? String
    default: return nil
    }
  }
}
