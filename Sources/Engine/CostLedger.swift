import Foundation

/// What one tool's calls added to a conversation's estimated bill — or, as `CostEstimate.messages`
/// and `.context`, what the person's own messages and the engine's additions did.
struct ToolCost: Equatable {
  var calls = 0
  /// Tokens its results added to the prompt, counted once, in the request they first appeared in.
  var input = 0.0
  /// Tokens the model wrote as the calls' inputs — a Write's file, an Edit's strings. Estimated
  /// from their length, since the thinking that shares the response's output count is not kept.
  var output = 0.0
  /// Images among its results.
  var images = 0
  /// USD: the results as first written into the prompt, the calls' output, and every later request
  /// that carried either until a compaction or a rollback dropped them.
  var usd = 0.0
  /// Some of it ran on a model `Pricing` does not know, so `usd` leaves that part out.
  var unpriced = false

  var isEmpty: Bool { calls == 0 && input == 0 && output == 0 && images == 0 }

  mutating func add(_ other: ToolCost) {
    calls += other.calls
    input += other.input
    output += other.output
    images += other.images
    usd += other.usd
    unpriced = unpriced || other.unpriced
  }
}

/// Where a Claude Code session's estimated spending went, beside the totals `CostEstimate` keeps.
/// The shares are part of the total, not added to it.
struct CostBreakdown: Equatable {
  /// Each tool's share, keyed by the tool's name as the engine spells it.
  var byTool: [String: ToolCost] = [:]
  /// The person's own messages and pasted images.
  var messages = ToolCost()
  /// What the engine put in the conversation rather than the person — reminders, compaction
  /// summaries, other sessions' messages, a subagent's brief.
  var context = ToolCost()
  /// Searches the web search tool ran, each billed `Pricing.webSearch` on top of the tokens —
  /// included in the total.
  var webSearches = 0
  /// The subagents whose transcripts were added in, and what they came to.
  var subagents = 0
  var subagentsUSD = 0.0
  /// A subagent ran on a model `Pricing` does not know, so `subagentsUSD` leaves it out.
  var subagentsApproximate = false

  mutating func add(subagent other: CostEstimate) {
    subagents += 1
    subagentsUSD += other.usd ?? 0
    subagentsApproximate = subagentsApproximate || other.approximate
    guard let theirs = other.breakdown else { return }
    byTool.merge(theirs.byTool) { mine, theirs in
      var sum = mine
      sum.add(theirs)
      return sum
    }
    // What a subagent is told comes from the session that launched it, not from the person.
    context.add(theirs.messages)
    context.add(theirs.context)
    webSearches += theirs.webSearches
  }
}

/// Puts a transcript's spending on the tools that caused it.
///
/// No record says how many tokens a tool result came to; the usage does, in difference. Each
/// request's prompt is the previous one's plus what was new since: the previous response and what
/// arrived after it, results and messages. So the growth of `input + cache reads + cache writes`
/// from one request to the next, less the previous response's text and thinking (but never below
/// what arrived is estimated at), is shared out among its calls' inputs and what arrived, by size:
/// text by its length, an image by the visual tokens its pixels come to. Measured against an image read on its own, the share came within 1%
/// of the growth. Where there is nothing before to differ from — the first request,
/// or the first after a compaction or a rollback — what arrived is taken at its estimated size,
/// capped by the prompt.
///
/// What a result costs is mostly not its arrival. It stays in the prompt, so every later request
/// pays for it again — a cache read, mostly — until a compaction or a rollback drops it: a
/// `compact_boundary` record, a message that does not follow the record before it, or a prompt
/// that shrank. Each request's prompt cost is split between what was new in it (at the rate of its
/// uncached part) and what it carried over (the rest, shared evenly among no fewer tokens than
/// were attributed before it), so no request is attributed more than it cost.
enum CostLedger {
  /// UTF-8 bytes per token of what the model writes in tool inputs and text, measured on 1,045
  /// responses with no thinking in them: median 2.38, the middle 80% between 1.85 and 2.92. Bytes
  /// rather than characters because they are free to count — and they track a token better too,
  /// a Japanese character being three of them.
  static let bytesPerToken = 2.4

  /// A prompt smaller than the one before by more than this share lost something — a rollback, or
  /// a compaction the transcript did not mark — and stops carrying what came before.
  private static let shrink = 0.05

  /// A transcript record cut down to what `attribute` and `ClaudeSessionStore.estimate` read, or
  /// nil for a record that has nothing to price and no place in the conversation's chain. Tool
  /// results lose their text and images and keep only their size, so a transcript tens of
  /// megabytes long is not held whole until it is summed.
  static func reduce(_ record: [String: Any]) -> [String: Any]? {
    if record["reduced"] != nil { return record }
    if record["type"] as? String == "system", record["subtype"] as? String == "compact_boundary" {
      // Its uuid stays: the summary after it hangs off it.
      var boundary: [String: Any] = ["reduced": true, "type": "boundary"]
      if let uuid = record["uuid"] { boundary["uuid"] = uuid }
      return boundary
    }
    var link: [String: Any] = ["reduced": true, "type": "link"]
    if let uuid = record["uuid"] { link["uuid"] = uuid }
    if let parent = record["parentUuid"] { link["parent"] = parent }
    if let stamp = record["timestamp"] { link["timestamp"] = stamp }
    let message = record["message"] as? [String: Any]
    switch record["type"] as? String {
    case "assistant" where message != nil:
      let calls = (message?["content"] as? [[String: Any]] ?? []).compactMap {
        block -> [String: Any]? in
        guard block["type"] as? String == "tool_use", let id = block["id"] as? String else {
          return nil
        }
        return ["id": id, "name": block["name"] as? String ?? "", "bytes": length(block["input"])]
      }
      return link.merging([
        "type": "assistant", "calls": calls,
        "message": message?.filter { ["id", "model", "usage"].contains($0.key) } ?? [:],
      ]) { $1 }
    // A record shown in the transcript and never sent to the model is a link in the chain only.
    case "user" where message != nil && record["isVisibleInTranscriptOnly"] as? Bool != true:
      // What the engine put in the conversation rather than the person: a reminder, a compaction's
      // summary, another session's message, a side session's report, a slash command's expansion.
      let injected =
        record["isMeta"] as? Bool == true || record["isCompactSummary"] as? Bool == true
      var results: [[String: Any]] = []
      var bytes = 0
      var context = 0
      var images: [[Int]] = []
      func take(_ text: String) {
        if injected || text.hasPrefix("<")
          || ClaudeSessionStore.sideSessionReportTitles(text) != nil
        {
          context += text.utf8.count
        } else {
          bytes += text.utf8.count
        }
      }
      if let text = message?["content"] as? String {
        take(text)
      } else if let blocks = message?["content"] as? [[String: Any]] {
        for block in blocks {
          switch block["type"] as? String {
          case "tool_result":
            let size = size(of: block["content"])
            results.append([
              "id": block["tool_use_id"] as? String ?? "", "bytes": size.bytes,
              "images": size.images,
            ])
          case "image":
            images.append(imageSize(of: block))
          case "text":
            take(block["text"] as? String ?? "")
          default:
            break
          }
        }
      }
      let searches = (record["toolUseResult"] as? [String: Any])?["searchCount"] as? Int ?? 0
      return link.merging([
        "type": "user", "results": results, "bytes": bytes, "context": context,
        "images": injected ? [] : images, "contextImages": injected ? images : [],
        "searches": searches,
      ]) { $1 }
    default:
      return link["uuid"] == nil ? nil : link
    }
  }

  /// The spending of `records` (in the order written, each one `reduce`d or raw) by tool, what
  /// the person's own messages did, what the engine's additions to the conversation did, and how
  /// many web searches were run.
  static func attribute(_ records: [[String: Any]]) -> (
    byTool: [String: ToolCost], messages: ToolCost, context: ToolCost, webSearches: Int
  ) {
    enum Source {
      case result(String)  // the call's id
      case call(String)  // the call's id: what the model wrote, carried into later prompts
      case person
      case engine
    }
    struct Item {
      var source: Source
      /// Estimated tokens: the length over `bytesPerToken`, and an image's visual tokens.
      var bytes = 0
      var images: [[Int]] = []
      var tokens: Double?
    }
    /// Which prompt a request's grew from.
    enum Link {
      case previous  // the request before it: the conversation went on
      case none  // a compaction came between: nothing earlier is carried
      case request(Int)  // a rollback re-parented it onto what that request's prompt held
    }
    struct Request {
      var model = ""
      var usage = Usage([:])
      var calls: [(id: String, bytes: Int)] = []
      var arrived: [Item] = []
      var link = Link.previous
    }

    var requests: [Request] = []
    var index: [String: Int] = [:]
    var names: [String: String] = [:]
    var pending: [Item] = []
    var link = Link.previous
    // What the prompt after each record would grow from and hold new, so a rollback onto a record
    // picks up the prompt it held — what arrived between that record's request and it included.
    var after: [String: (link: Link, pending: [Item])] = [:]
    var last: String?
    var searches = 0
    var byTool: [String: ToolCost] = [:]
    for raw in records {
      guard let record = reduce(raw) else { continue }
      defer {
        if let uuid = record["uuid"] as? String {
          last = uuid
          let from: Link
          switch link {
          case .previous: from = requests.isEmpty ? .none : .request(requests.count - 1)
          default: from = link
          }
          after[uuid] = (from, pending)
        }
      }
      let results = record["results"] as? [[String: Any]] ?? []
      // A tool result hangs off its own call; any other record hangs off the one before it,
      // unless a rollback re-parented it onto an earlier one — whose prompt is what it extends.
      if results.isEmpty, let parent = record["parent"] as? String, let last, parent != last {
        let anchor = after[parent]
        link = anchor?.link ?? .none
        pending = anchor?.pending ?? []
      }
      switch record["type"] as? String {
      case "boundary":
        // What the summary replaced is not in the next prompt, measured or not.
        link = .none
        pending = []
      case "assistant":
        let message = record["message"] as? [String: Any] ?? [:]
        let calls = record["calls"] as? [[String: Any]] ?? []
        for call in calls {
          guard let id = call["id"] as? String else { continue }
          let tool = call["name"] as? String ?? ""
          if names.updateValue(tool, forKey: id) == nil {
            byTool[tool, default: ToolCost()].calls += 1
          }
        }
        // One response is several records, one per block, each with the whole response's usage.
        let id = message["id"] as? String
        let at: Int
        if let id, let known = index[id] {
          at = known
        } else {
          requests.append(Request(arrived: pending, link: link))
          pending = []
          link = .previous
          at = requests.count - 1
          if let id { index[id] = at }
        }
        requests[at].model = message["model"] as? String ?? requests[at].model
        requests[at].usage = Usage(message["usage"] as? [String: Any] ?? [:])
        requests[at].calls += calls.compactMap { call in
          (call["id"] as? String).map { ($0, call["bytes"] as? Int ?? 0) }
        }
      case "user":
        searches += record["searches"] as? Int ?? 0
        for result in results {
          pending.append(
            Item(
              source: .result(result["id"] as? String ?? ""), bytes: result["bytes"] as? Int ?? 0,
              images: result["images"] as? [[Int]] ?? []))
        }
        let bytes = record["bytes"] as? Int ?? 0
        let images = record["images"] as? [[Int]] ?? []
        if bytes > 0 || !images.isEmpty {
          pending.append(Item(source: .person, bytes: bytes, images: images))
        }
        let context = record["context"] as? Int ?? 0
        let contextImages = record["contextImages"] as? [[Int]] ?? []
        if context > 0 || !contextImages.isEmpty {
          pending.append(Item(source: .engine, bytes: context, images: contextImages))
        }
      default:
        break
      }
    }

    // What each response's calls wrote, its output tokens — priced whether or not the response
    // measured its prompt.
    let calls = requests.map { request -> [(id: String, tokens: Double)] in
      let estimated = request.calls.map { Double($0.bytes) / bytesPerToken }
      let scale = min(1, request.usage.output / max(estimated.reduce(0, +), 1))
      return zip(request.calls, estimated).map { ($0.id, $1 * scale) }
    }
    // What they put in later prompts: the same, except where the response kept no usage at all —
    // nothing to bill, but the calls are in the next prompt all the same, at their length.
    let carried = requests.indices.map { i -> [(id: String, tokens: Double)] in
      guard requests[i].usage.output == 0, requests[i].usage.prompt == 0 else { return calls[i] }
      return requests[i].calls.map { ($0.id, Double($0.bytes) / bytesPerToken) }
    }
    for (i, request) in requests.enumerated() {
      let rate = Pricing.rate(forModel: request.model)
      let output = rate?.rates(prompt: request.usage.prompt).output ?? 0
      for call in calls[i] {
        let tool = names[call.id] ?? ""
        byTool[tool, default: ToolCost()].output += call.tokens
        byTool[tool, default: ToolCost()].usd += call.tokens * output / 1_000_000
        if rate == nil, call.tokens > 0 { byTool[tool, default: ToolCost()].unpriced = true }
      }
    }

    // A response with no usage — cut off, or one the engine made up — measured nothing, so what
    // arrived before it is measured by the request that grew from it, and that request grew from
    // whatever it grew from. `parent` is in `measured`'s positions; nil is a fresh start.
    var measured: [(request: Request, index: Int, parent: Int?)] = []
    var position: [Int?] = []  // a request's place in `measured`, nil when it measured nothing
    var through: [Int?] = []  // for an unmeasured request, the measured one its prompt came from
    // For an unmeasured request, what arrived before it and what its calls wrote, and the
    // unmeasured request before it, whose held items come first — linked rather than copied, so
    // a run of them is not quadratic.
    var held: [[Item]] = []
    var heldFrom: [Int?] = []
    func gathered(_ k: Int) -> [Item] {
      var chain: [[Item]] = []
      var at: Int? = k
      while let j = at {
        chain.append(held[j])
        at = heldFrom[j]
      }
      return chain.reversed().flatMap { $0 }
    }
    for (i, var request) in requests.enumerated() {
      let from: Int?
      switch request.link {
      case .previous: from = i > 0 ? i - 1 : nil
      case .none: from = nil
      case .request(let k): from = k
      }
      var parent: Int?
      var unmeasured: Int?
      if let from {
        if let measuredParent = position[from] {
          parent = measuredParent
        } else {
          parent = through[from]
          unmeasured = from
        }
      }
      if request.usage.prompt > 0 {
        if let unmeasured { request.arrived = gathered(unmeasured) + request.arrived }
        position.append(measured.count)
        through.append(nil)
        held.append([])
        heldFrom.append(nil)
        measured.append((request, i, parent))
      } else {
        position.append(nil)
        through.append(parent)
        // Its calls are in the next prompt too, like a measured parent's.
        held.append(
          request.arrived + carried[i].map { Item(source: .call($0.id), tokens: $0.tokens) })
        heldFrom.append(unmeasured)
      }
    }

    // Whether measured request `i` carries what was in its parent's prompt.
    func parent(_ i: Int) -> Int? {
      guard let p = measured[i].parent,
        measured[i].request.usage.prompt >= (1 - shrink) * measured[p].request.usage.prompt
      else { return nil }
      return p
    }

    // Pass 1, tokens: what was new in each request, and its share of the growth. The parent's
    // calls are new in it too, by their length, so a file a Write sent is carried like a file a
    // Read brought back.
    var arrivals: [[Item]] = []
    for (i, entry) in measured.enumerated() {
      let request = entry.request
      var items = request.arrived
      // The rest of the parent's response — its text, and its thinking when that is kept — is
      // taken off the growth rather than shared in it: thinking is often left out of the next
      // prompt, and as a share it took the growth from what actually arrived.
      var rest = 0.0
      if let p = parent(i) {
        let written = carried[measured[p].index]
        items += written.map { Item(source: .call($0.id), tokens: $0.tokens) }
        rest = max(
          measured[p].request.usage.output - written.reduce(0) { $0 + $1.tokens }, 0)
      }
      let weights = items.map { item in
        item.tokens
          ?? Double(item.bytes) / bytesPerToken
          + Double(item.images.reduce(0) { $0 + visualTokens(size: $1, model: request.model) })
      }
      let total = weights.reduce(0, +)
      // Where there is nothing before to differ from, the estimate stands, if it fits. Where
      // there is, the estimate is still the floor, within what the prompt grew by or wrote anew:
      // thinking the next prompt left out is in `rest` and not in the growth, and a prompt that
      // dropped some of it can be flat or smaller and still have taken in a result.
      let growth =
        parent(i).map { p in
          let raw = max(request.usage.prompt - measured[p].request.usage.prompt, 0)
          return max(raw - rest, min(total, max(raw, request.usage.uncached)))
        } ?? min(total, request.usage.prompt)
      arrivals.append(
        zip(items, weights).map { item, weight in
          var item = item
          item.tokens = total > 0 ? growth * weight / total : 0
          return item
        })
    }

    // Pass 2, rates: per request, what a token new in it paid, and what a token carried paid —
    // the rest of the prompt's cost over what it carried, and never over fewer tokens than were
    // attributed before it along its ancestry, which keeps a shrinking prompt from overpaying.
    var rates: [(new: Double, carried: Double)] = []
    var new: [Double] = []
    var alive: [Double] = []
    for (i, entry) in measured.enumerated() {
      let request = entry.request
      new.append(arrivals[i].reduce(0) { $0 + ($1.tokens ?? 0) })
      alive.append(parent(i).map { alive[$0] + new[$0] } ?? 0)
      guard let rate = Pricing.rate(forModel: request.model) else {
        rates.append((0, 0))
        continue
      }
      let cost = request.usage.promptCost(at: rate)
      let average = cost / request.usage.prompt
      let fresh = min(
        request.usage.uncached > 0
          ? request.usage.promptCost(at: rate, reads: false) / request.usage.uncached : average,
        new[i] > 0 ? cost / new[i] : average)
      let kept = max(request.usage.prompt - new[i], alive[i])
      rates.append((fresh, kept > 0 ? max(cost - new[i] * fresh, 0) / kept : 0))
    }
    // What staying in the prompt from request `i` on costs per token: what every request grown
    // from it charged for carrying it, on every branch, up to the next compaction — and whether
    // one of them ran on a model with no price, which leaves that share short.
    var later = Array(repeating: 0.0, count: measured.count)
    var laterUnpriced = Array(repeating: false, count: measured.count)
    for i in measured.indices.reversed() {
      guard let p = parent(i) else { continue }
      later[p] += rates[i].carried + later[i]
      let unpriced = Pricing.rate(forModel: measured[i].request.model) == nil
      laterUnpriced[p] = laterUnpriced[p] || unpriced || laterUnpriced[i]
    }

    var messages = ToolCost()
    var context = ToolCost()
    for (i, entry) in measured.enumerated() {
      let unpriced = Pricing.rate(forModel: entry.request.model) == nil || laterUnpriced[i]
      let perToken = rates[i].new + later[i]
      for item in arrivals[i] {
        let tokens = item.tokens ?? 0
        var share = ToolCost(images: item.images.count, usd: tokens * perToken)
        share.unpriced = unpriced && tokens > 0
        switch item.source {
        case .result(let id):
          share.input = tokens
          byTool[names[id] ?? "", default: ToolCost()].add(share)
        case .call(let id):
          byTool[names[id] ?? "", default: ToolCost()].add(share)
        case .person:
          share.input = tokens
          messages.add(share)
        case .engine:
          share.input = tokens
          context.add(share)
        }
      }
    }
    return (byTool, messages, context, searches)
  }

  /// One response's `usage`, as `Pricing.response` decodes it, with the one-hour cache writes —
  /// billed at twice the input rate rather than the model's write multiple — kept apart.
  private struct Usage {
    var tokens = TokenTotals()
    var write1h = 0.0

    init(_ usage: [String: Any]) {
      tokens = Pricing.response(model: nil, usage: usage).tokens
      write1h = Double(
        (usage["cache_creation"] as? [String: Any])?["ephemeral_1h_input_tokens"] as? Int ?? 0)
    }

    var output: Double { Double(tokens.output) }
    /// Every token the prompt held.
    var prompt: Double { Double(tokens.input + tokens.cacheRead + tokens.cacheWrite) }
    /// The prompt's part that was not a cache hit.
    var uncached: Double { Double(tokens.input + tokens.cacheWrite) }

    /// USD for the prompt — or, `reads` false, for its uncached part alone, at the rate the whole
    /// prompt's length set.
    func promptCost(at rate: ModelPricing, reads: Bool = true) -> Double {
      let units =
        Double(tokens.input) + (reads ? Double(tokens.cacheRead) * rate.cacheRead : 0)
        + Double(tokens.cacheWrite) * rate.cacheWrite + write1h * (2 - rate.cacheWrite)
      return units * rate.rates(prompt: prompt).input / 1_000_000
    }
  }

  /// The visual tokens an image of `size` (width, height; empty when it could not be read) comes
  /// to on `model`: one per 28-pixel square, after the image is shrunk to the model's limits —
  /// 2,576 px and 4,784 tokens from Claude 4.7 on, 1,568 and 1,568 before.
  static func visualTokens(size: [Int], model: String) -> Int {
    guard size.count == 2, size[0] > 0, size[1] > 0 else { return 1_500 }
    let tier = highResolution(model)
    let edge = tier ? 2_576 : 1_568
    let budget = tier ? 4_784 : 1_568
    func tokens(_ w: Int, _ h: Int) -> Int { ((w + 27) / 28) * ((h + 27) / 28) }
    func fits(_ w: Int, _ h: Int) -> Bool {
      (w + 27) / 28 * 28 <= edge && (h + 27) / 28 * 28 <= edge && tokens(w, h) <= budget
    }
    let long = max(size[0], size[1])
    let short = min(size[0], size[1])
    if fits(long, short) { return tokens(long, short) }
    // The largest aspect-preserving size that fits, searched along the long edge — the API's own
    // reference implementation.
    let aspect = Double(long) / Double(short)
    var low = 1
    var high = long
    while low + 1 < high {
      let middle = (low + high) / 2
      if fits(middle, max(Int((Double(middle) / aspect).rounded(.toNearestOrEven)), 1)) {
        low = middle
      } else {
        high = middle
      }
    }
    return tokens(low, max(Int((Double(low) / aspect).rounded(.toNearestOrEven)), 1))
  }

  /// Whether `model` is on the high-resolution image tier, Claude 4.7 and later.
  private static func highResolution(_ model: String) -> Bool {
    let numbers = AgentModel.withoutContextSuffix(model).lowercased().split(separator: "-")
      .compactMap { part -> Int? in
        part.count <= 2 ? Int(part) : nil
      }
    guard let major = numbers.first else { return true }
    return major > 4 || (major == 4 && (numbers.dropFirst().first ?? 0) >= 7)
  }

  /// A tool result's text length in bytes and its images' sizes.
  private static func size(of content: Any?) -> (bytes: Int, images: [[Int]]) {
    if let text = content as? String { return (text.utf8.count, []) }
    var bytes = 0
    var images: [[Int]] = []
    for block in content as? [[String: Any]] ?? [] {
      switch block["type"] as? String {
      case "text": bytes += (block["text"] as? String)?.utf8.count ?? 0
      case "image": images.append(imageSize(of: block))
      default: break
      }
    }
    return (bytes, images)
  }

  /// The length in bytes of a tool call's input as JSON, which is what the model wrote.
  private static func length(_ input: Any?) -> Int {
    guard let input, JSONSerialization.isValidJSONObject(input),
      let data = try? JSONSerialization.data(withJSONObject: input)
    else { return 0 }
    return data.count
  }

  /// An image block's pixel size, read from the head of its base64 data — PNG's, GIF's or WebP's
  /// header, or JPEG's frame marker — or empty when none is found there.
  static func imageSize(of block: [String: Any]) -> [Int] {
    guard let source = block["source"] as? [String: Any], let encoded = source["data"] as? String
    else { return [] }
    // Enough for a JPEG whose frame marker sits behind its metadata; a multiple of 4 decodes.
    let head = String(encoded.prefix(65_536))
    guard let bytes = Data(base64Encoded: String(head.prefix(head.count / 4 * 4))).map(Array.init)
    else { return [] }
    func big(_ at: Int, _ count: Int) -> Int {
      (at..<at + count).reduce(0) { $0 << 8 | Int(bytes[$1]) }
    }
    func little(_ at: Int, _ count: Int) -> Int {
      (at..<at + count).reversed().reduce(0) { $0 << 8 | Int(bytes[$1]) }
    }
    if bytes.count >= 24, bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
      return [big(16, 4), big(20, 4)]
    }
    if bytes.count >= 10, bytes.starts(with: Array("GIF".utf8)) {
      return [little(6, 2), little(8, 2)]
    }
    if bytes.count >= 30, bytes.starts(with: Array("RIFF".utf8)),
      Array(bytes[8..<12]) == Array("WEBP".utf8)
    {
      switch String(decoding: bytes[12..<16], as: UTF8.self) {
      case "VP8 ": return [little(26, 2) & 0x3FFF, little(28, 2) & 0x3FFF]
      case "VP8L":
        let bits = little(21, 4)
        return [(bits & 0x3FFF) + 1, (bits >> 14 & 0x3FFF) + 1]
      case "VP8X": return [little(24, 3) + 1, little(27, 3) + 1]
      default: return []
      }
    }
    guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return [] }
    var at = 2
    while at + 9 < bytes.count {
      guard bytes[at] == 0xFF else {
        at += 1
        continue
      }
      let marker = bytes[at + 1]
      if (0xC0...0xC3).contains(marker) { return [big(at + 7, 2), big(at + 5, 2)] }
      at += 2 + big(at + 2, 2)
    }
    return []
  }
}
