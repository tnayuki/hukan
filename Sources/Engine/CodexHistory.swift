import Foundation

/// A saved thread is read through the server without resuming it. A fork may hold only a
/// reference to its ancestor on disk, and read access must never take a second writer.
enum CodexHistory {
  typealias Object = CodexServer.Object
  struct Snapshot {
    var records: [HistoryRecord] = []
    var lastTurn: String?
    /// The last completed turn can precede a turn that is still growing when
    /// the conversation is first opened. Only the latter needs to be replaced.
    var completedPrefix: (id: String, count: Int)?
    var lastAnswer: String?
    var planEvents: [TurnPlan.Event] = []
    var completedPlanEventCount = 0
  }

  /// Codex owns both the transcript and the index. Leave the row intact if it refuses the
  /// deletion (including when another process still owns the writer).
  static func delete(thread: CodexThread, directory: URL, done: @escaping (Bool) -> Void) {
    let server = CodexServer(directory: directory)
    do {
      try server.start { result in
        guard case .success = result else {
          server.terminate()
          return done(false)
        }
        server.request("thread/delete", ["threadId": thread.id]) { reply in
          server.terminate()
          if case .success = reply { done(true) } else { done(false) }
        }
      }
    } catch { done(false) }
  }

  static func read(
    thread: CodexThread, directory: URL, process: Process = Process(),
    reader: CodexServer? = nil, through anchor: String? = nil,
    onUsage: ((CodexUsage) -> Void)? = nil,
    onCost: ((CodexCostReport) -> Void)? = nil,
    done: @escaping (Result<[Object], CodexServer.Failure>) -> Void
  ) {
    let server = reader ?? CodexServer(directory: directory, process: process)
    func finish(_ result: Result<[Object], CodexServer.Failure>) {
      done(result)
      // Return history first. Only a newly settled turn warrants a network
      // read when following an outside writer. The window owns a shared reader.
      let pending = DispatchGroup()
      if case .success(let turns) = result {
        if let onCost, let last = turns.last, last["status"] as? String != "inProgress",
          let id = last["id"] as? String, id != anchor
        {
          pending.enter()
          CodexCostReport.read(from: server, threadID: thread.id) { report in
            if let report { onCost(report) }
            pending.leave()
          }
        }
        if reader == nil, let onUsage {
          pending.enter()
          CodexUsage.read(from: server) { usage in
            if let usage { onUsage(usage) }
            pending.leave()
          }
        }
      }
      if reader == nil { pending.notify(queue: .main) { server.terminate() } }
    }
    var turns: [Object] = []
    var cursors = Set<String>()
    func page(_ cursor: String?) {
      var params: Object = [
        "threadId": thread.id, "sortDirection": anchor == nil ? "asc" : "desc",
        "itemsView": "full", "limit": anchor == nil ? 40 : 4,
      ]
      params["cursor"] = cursor
      server.request("thread/turns/list", params) { result in
        switch result {
        case .failure(let failure): finish(.failure(failure))
        case .success(let payload):
          guard let batch = payload["data"] as? [Object] else {
            return finish(.failure(.init(message: "Codex returned an invalid page of history.")))
          }
          // A follow normally needs just the newest page. Include the previous anchor so
          // the caller can distinguish a continuation from a rewrite that removed it.
          if let anchor, let cut = batch.firstIndex(where: { $0["id"] as? String == anchor }) {
            turns += batch[...cut]
            return finish(.success(turns.reversed()))
          }
          turns += batch
          if let next = payload["nextCursor"] as? String {
            guard cursors.insert(next).inserted else {
              return finish(.failure(.init(message: "Codex repeated a history page.")))
            }
            page(next)
          } else {
            finish(.success(anchor == nil ? turns : turns.reversed()))
          }
        }
      }
    }
    if reader != nil { return page(nil) }
    do {
      try server.start { result in
        switch result {
        case .failure(let failure): finish(.failure(failure))
        case .success: page(nil)
        }
      }
    } catch { finish(.failure(.init(message: error.localizedDescription))) }
  }

  private static func planEvent(_ item: Object) -> TurnPlan.Event? {
    guard let success = item["success"] as? NSNumber, CFGetTypeID(success) == CFBooleanGetTypeID(),
      success.boolValue, let input = item["arguments"] as? Object,
      item["namespace"] == nil || item["namespace"] is NSNull
    else { return nil }
    let id = item["id"] as? String
    switch item["tool"] as? String {
    case "hukan_wrap_up": return .wrapUp(id: id, input: input)
    case "hukan_update_plan": return .call(id: id, input: input)
    default: return nil
    }
  }

  /// A new fork already has the rendered prefix of its parent on screen.
  /// Recover its plan without rendering or decoding historical images again.
  static func planEvents(in turns: [Object]) -> [TurnPlan.Event] {
    turns.flatMap(planEvents(inTurn:))
  }

  private static func planEvents(inTurn turn: Object) -> [TurnPlan.Event] {
    var events: [TurnPlan.Event] = [.prompted]
    let items = turn["items"] as? [Object] ?? []
    for item in items where item["type"] as? String == "dynamicToolCall" {
      if let event = planEvent(item) { events.append(event) }
    }
    // A `!` command's turn is the person's, and checks off no step the agent left, as live.
    let shellOnly =
      !items.isEmpty
      && items.allSatisfy {
        $0["type"] as? String == "commandExecution" && $0["source"] as? String == "userShell"
      }
    if turn["status"] as? String == "completed", !shellOnly { events.append(.turnEnded) }
    return events
  }

  static func snapshot(turns: [Object], after anchor: String? = nil) -> Snapshot {
    var history = Snapshot(lastTurn: anchor)
    for turn in turns {
      history.planEvents += planEvents(inTurn: turn)
      let timestamp = (turn["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
      var first = true
      for item in turn["items"] as? [Object] ?? [] {
        // A steer is another input to the same turn. There is no native cut between them.
        if let record = record(item, at: timestamp, anchor: first ? history.lastTurn : nil) {
          history.records.append(record)
          if turn["status"] as? String == "completed", item["type"] as? String == "agentMessage",
            case .assistantText(let text) = record.kind, item["phase"] as? String != "commentary"
          {
            history.lastAnswer = text
          }
          first = false
        }
      }
      if let error = (turn["error"] as? Object)?["message"] as? String {
        history.records.append(HistoryRecord(kind: .apiError(error), stamp: timestamp))
      }
      history.lastTurn = turn["status"] as? String == "completed" ? turn["id"] as? String : nil
      if let id = history.lastTurn {
        history.completedPrefix = (id, history.records.count)
        history.completedPlanEventCount = history.planEvents.count
      }
    }
    return history
  }

  /// What the person typed after `!`, out of the command Codex reports having run: it wraps the
  /// line as one argument of its shell (`/bin/zsh -lc '…'`), so the last word is unquoted back.
  /// The line itself when it is not in that shape.
  static func userShellCommand(_ reported: String) -> String {
    for flag in [" -lc ", " -c "] {
      guard let range = reported.range(of: flag),
        !reported[..<range.lowerBound].contains(" "),
        let word = unquotedWord(reported[range.upperBound...])
      else { continue }
      return word
    }
    return reported
  }

  /// One POSIX shell word, unquoted, when `text` is exactly one: single quotes taken literally,
  /// double quotes and bare text with their backslash escapes.
  private static func unquotedWord(_ text: Substring) -> String? {
    var word = ""
    var index = text.startIndex
    while index < text.endIndex {
      let character = text[index]
      index = text.index(after: index)
      switch character {
      case "'":
        guard let close = text[index...].firstIndex(of: "'") else { return nil }
        word += text[index..<close]
        index = text.index(after: close)
      case "\"":
        while true {
          guard index < text.endIndex else { return nil }
          let next = text[index]
          index = text.index(after: index)
          if next == "\"" { break }
          if next == "\\", index < text.endIndex, "\"\\$`".contains(text[index]) {
            word.append(text[index])
            index = text.index(after: index)
          } else {
            word.append(next)
          }
        }
      case "\\":
        guard index < text.endIndex else { return nil }
        word.append(text[index])
        index = text.index(after: index)
      case " ", "\t", "\n":
        return nil
      default:
        word.append(character)
      }
    }
    return word
  }

  /// The same conversion handles an item/completed notification and a saved turn.
  static func record(_ item: Object, at date: Date? = nil, anchor: String? = nil) -> HistoryRecord?
  {
    guard let type = item["type"] as? String else { return nil }
    let id = item["id"] as? String
    let status = item["status"] as? String
    func tool(_ name: String, _ input: Object, _ output: String? = nil, images: [Data] = [])
      -> HistoryRecord
    {
      var record = HistoryRecord(
        kind: .toolUse(name: name, input: input), stamp: date, toolUseID: id, lineUUID: id)
      if output != nil || !images.isEmpty {
        record.result = ToolResult(
          text: output ?? "", images: images,
          isError: status == "failed" || status == "declined"
            || item["success"] as? Bool == false
            || (item["result"] as? Object)?["isError"] as? Bool == true
            || (item["exitCode"] as? Int ?? 0) != 0)
      }
      return record
    }
    switch type {
    case "userMessage":
      let blocks = item["content"] as? [Object] ?? []
      let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
      let images = blocks.compactMap { block -> Data? in
        guard block["type"] as? String == "image", let url = block["url"] as? String,
          url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ",")
        else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]))
      }
      return HistoryRecord(
        kind: .userText(text), stamp: date, forkAnchor: anchor, messageUUID: id, images: images,
        lineUUID: id)
    case "agentMessage", "plan":
      guard let text = item["text"] as? String, !text.isEmpty else { return nil }
      return HistoryRecord(kind: .assistantText(text), stamp: date, lineUUID: id)
    case "commandExecution" where item["source"] as? String == "userShell":
      var record = HistoryRecord(
        kind: .userShell(
          command: item["typedCommand"] as? String
            ?? userShellCommand(item["command"] as? String ?? ""),
          exitCode: item["exitCode"] as? Int),
        stamp: date, lineUUID: id)
      if let output = item["aggregatedOutput"] as? String {
        record.result = ToolResult(text: output, isError: (item["exitCode"] as? Int ?? 0) != 0)
      }
      return record
    case "commandExecution":
      return tool(
        "Command", ["command": item["command"] as? String ?? ""],
        item["aggregatedOutput"] as? String ?? status)
    case "fileChange":
      let files = item["changes"] as? [Object] ?? []
      let paths = files.compactMap { $0["path"] as? String }
      let diff = files.compactMap { $0["diff"] as? String }.joined(separator: "\n")
      var record = tool(
        "Patch", ["path": paths.joined(separator: "\n")], diff.isEmpty ? status : diff)
      if status == "completed" {
        var counts = LineChanges(added: 0, removed: 0)
        for line in diff.split(separator: "\n") {
          if line.hasPrefix("+") && !line.hasPrefix("+++ ") { counts.added += 1 }
          if line.hasPrefix("-") && !line.hasPrefix("--- ") { counts.removed += 1 }
        }
        record.changes = counts
      }
      return record
    case "webSearch": return tool("Search", ["query": item["query"] as? String ?? ""])
    case "contextCompaction": return tool("Compact context", [:], status ?? "completed")
    case "imageView":
      let path = item["path"] as? String ?? ""
      var record = tool("View image", ["path": path])
      if path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\0") {
        record.viewedImage = URL(fileURLWithPath: path, isDirectory: false)
      }
      return record
    case "collabAgentToolCall":
      var input = Object()
      input["prompt"] = item["prompt"] as? String
      input["model"] = item["model"] as? String
      return tool(item["tool"] as? String ?? "Subagent", input, status)
    case "mcpToolCall", "dynamicToolCall":
      if type == "dynamicToolCall", planEvent(item) != nil { return nil }
      let name = [item["server"] ?? item["namespace"], item["tool"]].compactMap { $0 as? String }
        .joined(
          separator: " · ")
      let result =
        (item["result"] as? Object)?["content"] as? [Object] ?? item["contentItems"] as? [Object]
        ?? []
      let text = result.compactMap { $0["text"] as? String }.joined(separator: "\n")
      let images = result.compactMap { block -> Data? in
        if block["type"] as? String == "image", let data = block["data"] as? String {
          return Data(base64Encoded: data)
        }
        guard block["type"] as? String == "inputImage", let url = block["imageUrl"] as? String,
          url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ","),
          url[..<comma].hasSuffix(";base64")
        else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]))
      }
      return tool(
        name, item["arguments"] as? Object ?? [:], text.isEmpty && images.isEmpty ? status : text,
        images: images)
    case "functionCallOutput" where item["name"] as? String == "peer_report":
      return tool("Session report", [:], item["output"] as? String)
    default: return nil
    }
  }
}

extension CodexHistory {
  struct Preview {
    var wrapUp = TurnWrapUp.Replay()
  }

  private static func readRollout<T>(
    _ thread: CodexThread, _ read: (FileHandle, UInt64, UInt64) -> T?
  ) -> T? {
    guard let path = thread.path, path.hasPrefix("/"), path.hasSuffix(".jsonl"),
      let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    else { return nil }
    defer { try? file.close() }
    var head = Data()
    while head.count < 2 << 20 {
      guard let piece = try? file.read(upToCount: 64 << 10), !piece.isEmpty else { return nil }
      head.append(piece)
      if piece.contains(10) { break }
    }
    guard let header = head.firstIndex(of: 10),
      let meta = try? JSONSerialization.jsonObject(with: head[..<header]) as? Object,
      meta["type"] as? String == "session_meta",
      (meta["payload"] as? Object)?["id"] as? String == thread.id,
      let size = try? file.seekToEnd()
    else { return nil }
    return read(file, UInt64(header), size)
  }

  /// Read just the header and a bounded tail. An unopened rail row must neither
  /// launch a CLI nor request the full contents of every thread. Only completed
  /// tool events in this thread can put a question back on the rail.
  static func preview(_ thread: CodexThread) -> Preview? {
    readRollout(thread) { file, header, size in
      let limit = 512 << 10
      let offset = max(header, size - min(size, UInt64(limit)))
      guard (try? file.seek(toOffset: offset)) != nil,
        let data = try? file.read(upToCount: limit), let boundary = data.firstIndex(of: 10)
      else { return nil }
      return preview(in: data, from: boundary + 1, thread: thread)
    }
  }

  private static func preview(in data: Data, from first: Int, thread: CodexThread) -> Preview {
    var start = first
    var preview = Preview()
    var pendingTurn: String?
    let event = Data(#""event_msg""#.utf8)
    let markers = [
      "task_started", "task_complete", "turn_aborted", "thread_rolled_back",
      "DynamicToolCall",
    ].map { Data($0.utf8) }
    while start < data.endIndex {
      let end = data[start...].firstIndex(of: 10) ?? data.endIndex
      let line = data[start..<end]
      start = end + 1
      guard line.range(of: event) != nil, markers.contains(where: { line.range(of: $0) != nil }),
        let entry = try? JSONSerialization.jsonObject(with: line) as? Object,
        entry["type"] as? String == "event_msg", let payload = entry["payload"] as? Object,
        (payload["thread_id"] as? String ?? thread.id) == thread.id
      else { continue }
      switch payload["type"] as? String {
      case "thread_rolled_back":
        preview = Preview()
        pendingTurn = nil
      case "task_started", "turn_aborted":
        preview.wrapUp = .init()
        pendingTurn = nil
      case "item_completed":
        guard payload["thread_id"] as? String == thread.id,
          let id = payload["turn_id"] as? String, let item = payload["item"] as? Object,
          item["type"] as? String == "DynamicToolCall", let event = planEvent(item)
        else { continue }
        if pendingTurn != id { preview.wrapUp = .init() }
        pendingTurn = id
        preview.wrapUp.apply(event)
      case "task_complete":
        if let pendingTurn, payload["turn_id"] as? String == pendingTurn {
          preview.wrapUp.apply(.turnEnded)
        } else {
          preview.wrapUp = .init()
        }
        pendingTurn = nil
      default: break
      }
    }
    if pendingTurn != nil { preview.wrapUp = .init() }
    return preview
  }

  /// The selected thread can be growing under another writer. Keep only the
  /// counters and the position after the last complete line between reads.
  struct UsageCursor {
    fileprivate let threadID: String
    fileprivate let inode: ino_t
    fileprivate var offset: UInt64
    fileprivate var model: String?
    var cost = CostEstimate()
    var total: Int?
    var context: ContextUsage?
  }

  static func usage(_ thread: CodexThread, after previous: UsageCursor? = nil) -> UsageCursor? {
    readRollout(thread) { file, header, size in
      var info = stat()
      guard fstat(file.fileDescriptor, &info) == 0 else { return nil }
      var cursor = UsageCursor(threadID: thread.id, inode: info.st_ino, offset: header + 1)
      if let previous, previous.threadID == thread.id, previous.inode == info.st_ino,
        previous.offset <= size
      {
        cursor = previous
      }
      guard cursor.offset < size else { return cursor }
      let markers = ["turn_context", "token_count", "model_reroute", "thread_rolled_back"]
        .map { Data($0.utf8) }
      let output = Data(#""response_item""#.utf8)
      let offset = try? TranscriptLines.read(file, from: cursor.offset, to: size) { line in
        // Raw tool results and inline images can be several megabytes long.
        if line.prefix(200).range(of: output) != nil { return }
        guard markers.contains(where: { line.range(of: $0) != nil }),
          let entry = try? JSONSerialization.jsonObject(with: line) as? Object,
          let payload = entry["payload"] as? Object,
          (payload["thread_id"] as? String ?? thread.id) == thread.id
        else { return }
        if entry["type"] as? String == "turn_context" {
          cursor.model = payload["model"] as? String
          return
        }
        guard entry["type"] as? String == "event_msg" else { return }
        switch payload["type"] as? String {
        case "model_reroute": cursor.model = payload["to_model"] as? String
        case "thread_rolled_back": cursor.context = nil
        case "token_count":
          guard let usage = payload["info"] as? Object, let tokens = CodexTokens(usage) else {
            return
          }
          tokens.record(in: &cursor.cost, model: cursor.model, runningTotal: &cursor.total)
          if let context = tokens.context { cursor.context = context }
        default: break
        }
      }
      guard let offset else { return nil }
      cursor.offset = offset
      return cursor
    }
  }

  /// A read-only fallback for rail search and an uninstalled CLI. Only the path returned
  /// by this thread is read, only a matching metadata header is trusted, and only visible
  /// conversation events are displayed. In particular raw model input also holds instructions
  /// and environment context. Never render it as a message from the person.
  static func localTurns(_ thread: CodexThread, includeImageViews: Bool = false) -> [Object]? {
    guard let path = thread.path, path.hasPrefix("/"), path.hasSuffix(".jsonl"),
      let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    else { return nil }
    var verified = false
    var turns: [Object] = []
    var items: [Object] = []
    var current: String?
    var startedAt: Double?
    func finish(_ status: String) {
      guard let id = current else { return }
      var turn: Object = ["id": id, "status": status, "items": items]
      turn["startedAt"] = startedAt
      turns.append(turn)
      current = nil
      items = []
    }
    let newline = Data([10])
    let event = Data(#""event_msg""#.utf8)
    var start = data.startIndex
    while start < data.endIndex {
      let end = data.range(of: newline, in: start..<data.endIndex)?.lowerBound ?? data.endIndex
      let line = data[start..<end]
      start = end < data.endIndex ? data.index(after: end) : end
      // Skip raw model context and tool output before deserializing large rollouts.
      if verified && line.range(of: event) == nil { continue }
      guard let entry = try? JSONSerialization.jsonObject(with: line) as? Object,
        let payload = entry["payload"] as? Object
      else { continue }
      guard verified else {
        guard entry["type"] as? String == "session_meta", payload["id"] as? String == thread.id
        else { return nil }
        verified = true
        continue
      }
      guard entry["type"] as? String == "event_msg",
        (payload["thread_id"] as? String ?? thread.id) == thread.id
      else { continue }
      switch payload["type"] as? String {
      case "task_started":
        finish("interrupted")
        current = payload["turn_id"] as? String
        startedAt = payload["started_at"] as? Double
      case "item_completed":
        guard let id = current, payload["turn_id"] as? String == id,
          let item = payload["item"] as? Object, let kind = item["type"] as? String
        else { continue }
        var visible = item
        switch kind {
        case "UserMessage": visible["type"] = "userMessage"
        case "DynamicToolCall" where includeImageViews && planEvent(item) != nil:
          visible["type"] = "dynamicToolCall"
        case "ImageView" where includeImageViews: visible["type"] = "imageView"
        case "CommandExecution" where item["source"] as? String == "user_shell":
          // A `!` command, in the rollout's spelling: the shell's argv rather than a line, so
          // the typed command is its last argument.
          visible = [
            "type": "commandExecution", "source": "userShell", "id": item["id"] ?? "",
            "typedCommand": (item["command"] as? [String])?.last ?? "",
          ]
          visible["aggregatedOutput"] = item["aggregated_output"] as? String
          visible["exitCode"] = item["exit_code"] as? Int
          visible["status"] = item["status"] as? String
        case "AgentMessage":
          visible["type"] = "agentMessage"
          visible["text"] = (item["content"] as? [Object])?.compactMap { $0["text"] as? String }
            .joined()
        default: continue
        }
        items.append(visible)
      case "task_complete": finish("completed")
      case "turn_aborted": finish("interrupted")
      case "thread_rolled_back": return nil
      default: continue
      }
    }
    finish("inProgress")
    return verified ? turns : nil
  }
}
