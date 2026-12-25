import AppKit

/// Finding in a conversation, folded tool calls included, without opening them.
///
/// A folded line is a clipped summary; the argument in full and what the call returned ride on its
/// token. Opening every call to search them laid out several times the conversation's own text on
/// the main thread, so the tokens are read where they are, and only the call holding the match
/// being shown is open. The list comes out the same whichever calls are open: a call's matches are
/// the ones in its name, then the ones in what it opens to.
final class TranscriptFind {
  struct Match: Equatable {
    /// Where the match is drawn, or the folded line of the call it is inside.
    var range: NSRange
    /// Which match of the call's opened text this is; nil when it is on screen as it stands.
    var ordinal: Int?
  }

  private unowned let view: ReadingView
  private(set) var term = ""
  private(set) var matches: [Match] = []
  /// The match being shown, as an index into `matches`.
  private(set) var index: Int?
  private var revision = -1

  /// The call opened to show a match, folded again when the find moves out of it. One the reader
  /// had open already is never held here, so it stays open.
  private var opened: ToolCallToken?

  /// What each folded call opens to, kept for as long as the find is up.
  private var bodies: [ObjectIdentifier: (hadResult: Bool, parts: [NSString])] = [:]
  /// How many matches of `term` each folded call holds.
  private var counts: [ObjectIdentifier: Int] = [:]
  /// Subagents' conversations by tool use id, read off the main thread by whoever owns the bar.
  private var subagents: [String: String] = [:]
  /// Those read after their call had returned. One read before that is read again once it has.
  private var settledSubagents: Set<String> = []

  init(_ view: ReadingView) { self.view = view }

  static func occurrences(of term: String, in text: NSString, from: Int = 0) -> [NSRange] {
    guard !term.isEmpty else { return [] }
    var found: [NSRange] = []
    var scan = NSRange(location: from, length: text.length - from)
    while scan.length > 0 {
      let hit = text.range(of: term, options: .caseInsensitive, range: scan)
      guard hit.location != NSNotFound else { break }
      found.append(hit)
      let next = hit.location + max(hit.length, 1)
      scan = NSRange(location: next, length: text.length - next)
    }
    return found
  }

  /// Whether `range` is the match being shown, which is drawn as one rather than as a selection.
  func isCurrent(_ range: NSRange) -> Bool {
    guard let index, matches.indices.contains(index) else { return false }
    return matches[index].range == range
  }

  // MARK: What the bar asks for

  /// Look for `term`. `moving` goes to the first match from where the reader is; otherwise the
  /// matches are only counted and marked.
  func search(_ term: String, moving: Bool) {
    if term != self.term {
      self.term = term
      counts = [:]
    }
    rebuild()
    index = nil
    if moving, let first = firstMatch(from: position.location) {
      show(first)
    }
    view.needsDisplay = true
  }

  /// The text changed under the find: count again, and keep the match being shown if it is still
  /// where the selection says.
  func refresh() {
    rebuild()
    index = shownIndex
    view.needsDisplay = true
  }

  func step(by direction: Int) {
    if revision != view.revision { refresh() }
    guard !matches.isEmpty else { return }
    let selection = view.selectedRange
    if let index, selection.length == 0 || selection == matches[index].range {
      show((index + direction + matches.count) % matches.count)
    } else if direction > 0 {
      show(firstMatch(from: NSMaxRange(position)) ?? 0)
    } else {
      let before = matches.lastIndex { $0.range.location < position.location }
      show(before ?? matches.count - 1)
    }
  }

  /// Stop finding. The call holding the last match stays open: it is what the reader came for.
  func end() {
    term = ""
    matches = []
    index = nil
    opened = nil
    bodies = [:]
    counts = [:]
    subagents = [:]
    settledSubagents = []
    view.needsDisplay = true
  }

  /// The folded calls whose subagent has a conversation nobody has read yet, or not since the
  /// call returned.
  func unreadSubagents() -> [String] {
    view.toolCalls().compactMap { call in
      guard !call.isOpen, call.token.subagent != nil, let id = call.token.toolUseID,
        subagents[id] == nil || (call.token.result != nil && !settledSubagents.contains(id))
      else { return nil }
      return id
    }
  }

  /// The subagents' calls that have returned: asked before a read, and handed back with it.
  func returnedSubagents() -> Set<String> {
    Set(
      view.toolCalls().compactMap { call in
        call.token.subagent != nil && call.token.result != nil ? call.token.toolUseID : nil
      })
  }

  /// `returned` is which calls had returned when the read of `texts` began.
  func setSubagents(_ texts: [String: String], returned: Set<String>) {
    subagents.merge(texts) { $1 }
    settledSubagents.formUnion(returned.intersection(texts.keys))
    bodies = [:]
    counts = [:]
  }

  // MARK: The list

  /// Where the find goes on from: the selection, or the top of what is being read.
  private var position: NSRange {
    if view.selectedRange.length > 0 { return view.selectedRange }
    return NSRange(location: view.readerAnchor()?.offset ?? 0, length: 0)
  }

  private var shownIndex: Int? {
    let selection = view.selectedRange
    guard selection.length > 0 else { return nil }
    return matches.firstIndex { $0.ordinal == nil && $0.range == selection }
  }

  private func firstMatch(from offset: Int) -> Int? {
    guard !matches.isEmpty else { return nil }
    return matches.firstIndex { $0.range.location >= offset } ?? 0
  }

  private func rebuild() {
    revision = view.revision
    matches = []
    guard !term.isEmpty else { return }
    let whole = NSRange(location: 0, length: view.length)
    let hits = Self.occurrences(of: term, in: view.text(in: whole))
    var next = 0
    func take(upTo end: Int, where keeps: (NSRange) -> Bool) {
      while next < hits.count, hits[next].location < end {
        if keeps(hits[next]) { matches.append(Match(range: hits[next])) }
        next += 1
      }
    }
    for call in view.toolCalls() {
      take(upTo: call.range.location) { _ in true }
      if call.isOpen {
        take(upTo: NSMaxRange(call.range)) { !isLabel($0) }
        continue
      }
      let inside = count(in: call.token)
      // The summary is cut from the argument, so what matches in it is counted there.
      let named = call.range.location + 2 + (call.token.name as NSString).length
      take(upTo: NSMaxRange(call.range)) {
        inside == 0 || call.token.rendersMarkdown || $0.location < named
      }
      for ordinal in 0..<inside { matches.append(Match(range: call.range, ordinal: ordinal)) }
    }
    take(upTo: whole.length) { _ in true }
  }

  private func isLabel(_ range: NSRange) -> Bool {
    view.attribute(Transcript.toolLabelKey, at: range.location) != nil
  }

  private func count(in token: ToolCallToken) -> Int {
    let key = ObjectIdentifier(token)
    let hasResult = token.result != nil
    if bodies[key]?.hadResult != hasResult {
      bodies[key] = (hasResult, parts(of: token))
      counts[key] = nil
    }
    if let known = counts[key] { return known }
    let count = bodies[key]!.parts.reduce(0) { $0 + Self.occurrences(of: term, in: $1).count }
    counts[key] = count
    return count
  }

  /// The text `Transcript.toolCallExpandedRun` would draw under the header, captions aside.
  /// Copied into Foundation's own storage: a bridged Swift string is far slower to search.
  private func parts(of token: ToolCallToken) -> [NSString] {
    if token.rendersMarkdown {
      return [NSMutableString(string: Transcript.markdown(token.full).string)]
    }
    var parts = [NSMutableString(string: token.full)]
    let child = token.toolUseID.flatMap { subagents[$0] } ?? ""
    if !child.isEmpty { parts.append(NSMutableString(string: child)) }
    if let result = token.result, child.isEmpty || result.isError {
      parts.append(NSMutableString(string: result.text))
    }
    return parts
  }

  // MARK: Showing a match

  private func show(_ target: Int) {
    let match = matches[target]
    var range = match.range
    if let opened, let call = view.toolCalls().first(where: { $0.token === opened }), call.isOpen,
      match.ordinal != nil || NSIntersectionRange(call.range, range).length == 0
    {
      let folded = view.setFold(opened, at: call.range, open: false)
      if range.location >= NSMaxRange(call.range) {
        range.location += folded.length - call.range.length
      }
      self.opened = nil
    }
    if let ordinal = match.ordinal,
      let token = view.attribute(Transcript.toolTokenKey, at: range.location) as? ToolCallToken
    {
      let extent = view.setFold(token, at: range, open: true)
      opened = token
      range = self.range(ofMatch: ordinal, in: extent)
    }
    if revision != view.revision { rebuild() }
    view.setSelectedRange(range)
    index = shownIndex
    view.reveal(range)
    view.needsDisplay = true
  }

  /// The `ordinal`th match under the header of the opened call at `extent`.
  private func range(ofMatch ordinal: Int, in extent: NSRange) -> NSRange {
    let text = view.text(in: extent)
    let body = NSMaxRange(text.lineRange(for: NSRange(location: 0, length: 0)))
    let found = Self.occurrences(of: term, in: text, from: body)
      .map { NSRange(location: $0.location + extent.location, length: $0.length) }
      .filter { !isLabel($0) }
    // A subagent still running may have written more since it was read, never less.
    guard !found.isEmpty else { return NSRange(location: extent.location, length: body) }
    return found[min(ordinal, found.count - 1)]
  }
}
