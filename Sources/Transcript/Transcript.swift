import AppKit

extension NSAttributedString.Key {
  /// A paragraph tinted across the full column width, drawn by `ReadingView` under
  /// the paragraph's fragment. `.backgroundColor` cannot do this — it stops where the glyphs stop.
  static let blockBackground = NSAttributedString.Key("hukanBlockBackground")
  /// A bar down the left edge of the block.
  static let blockAccent = NSAttributedString.Key("hukanBlockAccent")
  /// Which edges of the block this paragraph is on, for rounding.
  static let blockEdges = NSAttributedString.Key("hukanBlockEdges")
  /// The 1-based line of the Markdown source a rendered block began on — set only when a file
  /// is rendered (`Transcript.markdown(_:document:)`), so its preview can open the source there.
  public static let markdownSourceLine = NSAttributedString.Key("hukanMarkdownSourceLine")
}

/// The payload a foldable tool call carries in the transcript, riding in `Transcript.toolTokenKey`
/// on both of its states: the folded line (see `toolCallLinkRun`) and the opened block
/// (`toolCallExpandedRun`). A click reads it back to build the other state.
public final class ToolCallToken {
  public let name: String
  public let summary: String
  public let full: String
  /// The opened block renders `full` as markdown rather than a monospace code slab — for a tool
  /// whose payload is prose to read (ExitPlanMode's plan), not a command to glance at.
  public let rendersMarkdown: Bool
  /// For an `Agent` call, the conversation of the subagent it launched, rendered — asked for when
  /// the call is opened, since that is the one moment it is read, and nil when there is none (an
  /// engine that kept no record of it, or a call that has not started one yet).
  public let subagent: (() -> NSAttributedString?)?
  /// The call's own id, carried so the lines it changed can be put on it once its result arrives
  /// (see `Transcript.addingChanges`).
  public let toolUseID: String?
  /// The lines the call changed, once its result has said. A var because the result arrives after
  /// the line is drawn, and both fold states are rebuilt from the token.
  public var changes: LineChanges?
  /// What the call returned, once it has — drawn under the command when the call is opened. A var
  /// for the same reason as `changes`.
  public var result: ToolResult?

  public init(
    name: String, summary: String, full: String, rendersMarkdown: Bool = false,
    subagent: (() -> NSAttributedString?)? = nil, toolUseID: String? = nil,
    changes: LineChanges? = nil, result: ToolResult? = nil
  ) {
    self.name = name
    self.summary = summary
    self.full = full
    self.rendersMarkdown = rendersMarkdown
    self.subagent = subagent
    self.toolUseID = toolUseID
    self.changes = changes
    self.result = result
  }
}

/// What a tool call returned, as its `tool_result` carried it: the text, and the images a tool
/// such as `Read` on a picture or a screenshot hands back as base64 blocks.
public struct ToolResult {
  public var text: String
  public var images: [Data]
  /// The engine's own flag, not a reading of the text — see `is_error` in the model principles.
  public var isError: Bool

  public init(text: String, images: [Data] = [], isError: Bool = false) {
    self.text = text
    self.images = images
    self.isError = isError
  }
}

/// The lines one tool call added and removed, as the engine's own patch for it counts them.
public struct LineChanges: Equatable {
  public var added: Int
  public var removed: Int

  public init(added: Int, removed: Int) {
    self.added = added
    self.removed = removed
  }
}

public enum Transcript {
  public static let prose = NSFont.systemFont(ofSize: 14)
  public static let mono = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

  /// How a run of paragraphs is drawn as one slab.
  ///
  /// Every block kind — your messages, code, quotes — goes through here, so they
  /// share one notion of padding and rounding instead of each inventing its own. Spacing is
  /// applied only at the outside of the run: put it on every paragraph and a multi-line block
  /// splits into a stack of separate-looking bands.
  struct BlockStyle {
    var fill: NSColor?
    var accent: NSColor?
    var indent: CGFloat = 10
    /// Extra room kept clear at the trailing edge, beyond the indent — for something drawn over
    /// the block there (a message's `…`, a code slab's copy mark) that no line may run under.
    var trailingRoom: CGFloat = 0
    /// Which lines that room is kept on. A mark at the block's vertical centre could end up
    /// beside any of them, so it costs every line; one at the top-right corner can only ever sit
    /// beside the first, and taking the width off a whole code block for it would wrap the rest
    /// of the lines early for nothing.
    var trailingRoomLines: TrailingRoomLines = .every
    enum TrailingRoomLines { case every, first }
    var spacingBefore: CGFloat = 8
    var spacingAfter: CGFloat = 8
    var lineHeight: CGFloat = 1.15
  }

  /// Apply `style` across every paragraph of `text`, in place.
  /// Built once. A dynamic colour is a fresh object every time it is made and does not compare
  /// equal to its twin, and the streaming render is checked against the whole render attribute by
  /// attribute — so these have to be the same instance, not the same recipe.
  private static let blockquoteFill = NSColor.quaternarySystemFill.withDynamicAlpha(0.25)
  private static let blockquoteAccent = NSColor.controlAccentColor.withDynamicAlpha(0.45)

  static func applyBlock(_ style: BlockStyle, to text: NSMutableAttributedString) {
    let string = text.string as NSString
    var ranges: [NSRange] = []
    var location = 0
    while location < string.length {
      let range = string.paragraphRange(for: NSRange(location: location, length: 0))
      ranges.append(range)
      location = NSMaxRange(range)
    }

    // Which line `.first` means: the first with anything on it. A slab opens with a blank pad
    // paragraph, and room reserved there would be kept clear of nothing.
    let roomLine =
      style.trailingRoom > 0 && style.trailingRoomLines == .first
      ? ranges.firstIndex(where: {
        !string.substring(with: $0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
      : nil

    for (index, range) in ranges.enumerated() {
      let isFirst = index == 0
      let isLast = index == ranges.count - 1
      let room = style.trailingRoomLines == .every || index == roomLine ? style.trailingRoom : 0

      let paragraph = NSMutableParagraphStyle()
      paragraph.firstLineHeadIndent = style.indent
      paragraph.headIndent = style.indent
      paragraph.tailIndent = -(style.indent + room)
      paragraph.lineHeightMultiple = style.lineHeight
      paragraph.paragraphSpacingBefore = isFirst ? style.spacingBefore : 0
      paragraph.paragraphSpacing = isLast ? style.spacingAfter : 0

      var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph]
      if let fill = style.fill { attributes[.blockBackground] = fill }
      if let accent = style.accent { attributes[.blockAccent] = accent }
      var edges: BlockEdges = []
      if isFirst { edges.insert(.top) }
      if isLast { edges.insert(.bottom) }
      attributes[.blockEdges] = edges.rawValue
      text.addAttributes(attributes, range: range)
    }
  }

  /// TextKit has no box model, so a slab's padding and its outside margin both have to be
  /// built out of blank lines.
  ///
  /// The margin cannot come from `paragraphSpacingBefore`: that space lands *inside* the
  /// fragment, so the fill paints over it and the block grows a lopsided gap above its text.
  /// It has to be a separate, untinted paragraph.
  static func spacer(_ points: CGFloat) -> NSAttributedString {
    NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: points)])
  }

  /// Wrap `body` as a tinted slab: inner padding, then the block styling, then the margin.
  static func slab(
    _ body: NSMutableAttributedString, _ style: BlockStyle,
    margin: CGFloat = 7
  ) -> NSAttributedString {
    // Top pad is a blank paragraph before the text — that works because it is followed by the
    // text, so it lays out as its own tinted line. The bottom needs two newlines, not one: a
    // lone appended newline just terminates the last line of text (same paragraph, no band),
    // so the first closes that paragraph and the second is the standalone tinted pad line.
    body.insert(spacer(5), at: 0)
    body.append(spacer(5))
    body.append(spacer(5))

    var inner = style
    inner.spacingBefore = 0
    inner.spacingAfter = 0
    applyBlock(inner, to: body)
    balanceTopPad(body, multiple: style.lineHeight)

    let result = NSMutableAttributedString(attributedString: spacer(margin))
    result.append(body)
    result.append(spacer(margin))
    return result
  }

  /// `lineHeightMultiple` lays its extra half-leading above the first text line and almost none
  /// below the last, so equal top/bottom pads read as a top-heavy block (~3pt at the prose size).
  /// Trim the top pad by that overhang so the text sits centred in the tint. The bottom pad is
  /// left alone: its line already carries the missing space as descent room.
  static func balanceTopPad(_ body: NSMutableAttributedString, multiple: CGFloat) {
    // The first paragraph is the top pad blank line; the text it precedes starts at index 1.
    guard body.length > 1,
      let font = body.attribute(.font, at: 1, effectiveRange: nil) as? NSFont,
      let style = body.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
      let padStyle = style.mutableCopy() as? NSMutableParagraphStyle
    else { return }
    let layout = NSLayoutManager()
    let overhang = layout.defaultLineHeight(for: font) * multiple - (font.ascender - font.descender)
    let padHeight = layout.defaultLineHeight(for: NSFont.systemFont(ofSize: 5)) * multiple
    let target = max(1, padHeight - overhang)
    padStyle.lineHeightMultiple = 0
    padStyle.minimumLineHeight = target
    padStyle.maximumLineHeight = target
    let range = (body.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
    body.addAttribute(.paragraphStyle, value: padStyle, range: range)
  }

  public static func text(_ string: String) -> NSAttributedString {
    NSAttributedString(
      string: string, attributes: [.font: prose, .foregroundColor: NSColor.labelColor])
  }

  // MARK: - Markdown

  /// Agents write markdown, so a transcript that shows it raw is showing `**` and `##` to
  /// the one person who least needs to see them.
  ///
  /// Blocks are handled line by line here rather than through a CommonMark parser. Every one
  /// of them — Foundation's, Apple's swift-markdown, anything on cmark — drops emphasis that
  /// touches CJK punctuation (see `styled`), so adopting a library would trade a fixed bug
  /// for an unfixed one. Tables were the feature worth having from that side, so they are
  /// implemented here instead.
  ///
  /// `document` is for a file rather than a message. A message's lines are what the agent meant
  /// them to be, one per line, and the transcript keeps them; a file is hard-wrapped at some
  /// column or written a paragraph to a line, and in both the line break inside a paragraph is
  /// the writer's editor and not the writer — so a run of lines with no blank between them is one
  /// paragraph, a list item carries on over the lines under it, and a quote reads as paragraphs
  /// rather than a line each. Each block also carries the line it began on
  /// (`markdownSourceLine`), which is how a preview finds its way back to the source.
  public static func markdown(_ source: String, base: NSFont = prose, document: Bool = false)
    -> NSAttributedString
  {
    let rendered = NSMutableAttributedString()
    let lines = source.components(separatedBy: "\n")
    var index = 0
    // Every block goes through here, so a document's blocks can say which line they came from.
    func emit(_ block: NSAttributedString, from line: Int) {
      let start = rendered.length
      rendered.append(block)
      guard document, rendered.length > start else { return }
      rendered.addAttribute(
        .markdownSourceLine, value: line + 1,
        range: NSRange(location: start, length: rendered.length - start))
    }
    // The lines after `index` that carry on the block above them: in a document, anything up to
    // a blank line or a line that opens a block of its own.
    func continuation() -> [String] {
      guard document else { return [] }
      var carried: [String] = []
      while index < lines.count, !startsBlock(lines, at: index) {
        carried.append(lines[index])
        index += 1
      }
      return carried
    }
    while index < lines.count {
      let line = lines[index]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      let first = index

      // Fenced code: gather the whole run first, so the slab is styled as one thing.
      if trimmed.hasPrefix("```") {
        var body: [String] = []
        index += 1
        while index < lines.count,
          !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```")
        {
          body.append(lines[index])
          index += 1
        }
        index += 1  // the closing fence
        emit(codeBlock(body), from: first)
        continue
      }
      index += 1

      if let table = Table(lines: lines, start: index - 1) {
        emit(table.rendered(base: base), from: first)
        index = table.end
        continue
      }

      // Dropped: every block already carries its own spacing, and turning the blank
      // line between two of them into a real empty paragraph doubles every gap.
      if trimmed.isEmpty { continue }

      // A document's absolute paths are rooted at its worktree. Only a message
      // can name a local image directly. All other images keep a clickable label.
      if !document, trimmed.hasPrefix("!["), let image = LocalImageAttachment(trimmed, source: line)
      {
        emit(image.block(font: base), from: first)
        continue
      }

      // A run of `>` lines is one quote, with a bar down its left edge.
      if trimmed.hasPrefix(">") {
        var body = [String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)]
        while index < lines.count,
          lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">")
        {
          body.append(
            String(lines[index].trimmingCharacters(in: .whitespaces).dropFirst())
              .trimmingCharacters(in: .whitespaces))
          index += 1
        }
        emit(quote(document ? paragraphs(body) : body, base: base), from: first)
        continue
      }

      if trimmed == "---" || trimmed == "***" || trimmed == "___" {
        emit(rule(), from: first)
        continue
      }

      if let heading = headingLevel(of: trimmed) {
        emit(
          self.heading(
            String(trimmed.dropFirst(heading).drop { $0 == " " }), level: heading, base: base),
          from: first)
        continue
      }

      if let bullet = bulletBody(of: trimmed) {
        emit(
          listItem(
            joined([bullet] + continuation()), marker: "•",
            indent: line.prefix { $0 == " " }.count, base: base), from: first)
        continue
      }
      if let (marker, body) = orderedBody(of: trimmed) {
        emit(
          listItem(
            joined([body] + continuation()), marker: marker,
            indent: line.prefix { $0 == " " }.count, base: base), from: first)
        continue
      }

      let paragraph = NSMutableAttributedString(
        attributedString: styled(joined([line] + continuation()), base: base))
      paragraph.append(NSAttributedString(string: "\n", attributes: [.font: base]))
      applyBlock(BlockStyle(indent: 0, spacingBefore: 0, spacingAfter: 6), to: paragraph)
      emit(paragraph, from: first)
    }
    return rendered
  }

  /// Whether the line at `index` ends the paragraph above it: a blank line, or one that opens a
  /// block of its own. The block loop's own tests, in its order.
  private static func startsBlock(_ lines: [String], at index: Int) -> Bool {
    let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty || trimmed.hasPrefix("```") || trimmed.hasPrefix(">")
      || trimmed == "---" || trimmed == "***" || trimmed == "___"
      || headingLevel(of: trimmed) != nil || bulletBody(of: trimmed) != nil
      || orderedBody(of: trimmed) != nil || Table(lines: lines, start: index) != nil
  }

  /// One paragraph out of the lines it was wrapped across. A line ending in two spaces or a
  /// backslash asked for a break there, which is a line separator — the same paragraph, a new
  /// line. Otherwise the break is a space, except where either side is CJK: Japanese is written
  /// without spaces, so a wrap in the middle of a sentence must close up rather than open a gap
  /// no one typed.
  private static func joined(_ lines: [String]) -> String {
    var result = ""
    for line in lines {
      let piece = result.isEmpty ? line : line.trimmingCharacters(in: .whitespaces)
      guard !result.isEmpty else {
        result = piece
        continue
      }
      if result.hasSuffix("  ") || result.hasSuffix("\\") {
        if result.hasSuffix("\\") { result.removeLast() }
        while result.hasSuffix(" ") { result.removeLast() }
        result += "\u{2028}" + piece
        continue
      }
      while result.hasSuffix(" ") { result.removeLast() }
      let closesUp =
        result.unicodeScalars.last.map(isCJK) == true
        || piece.unicodeScalars.first.map(isCJK) == true
      result += (closesUp ? "" : " ") + piece
    }
    return result
  }

  /// Ideographs, kana, and the punctuation that sits between them — everything from the CJK
  /// radicals block up, plus the full-width forms.
  private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
    (0x2E80...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
      || (0xFF00...0xFFEF).contains(scalar.value) || (0x20000...0x3FFFF).contains(scalar.value)
  }

  /// A quote's lines as a document reads them: runs joined into paragraphs, a bare `>` between
  /// them the break.
  private static func paragraphs(_ lines: [String]) -> [String] {
    var result: [String] = []
    var run: [String] = []
    for line in lines {
      if line.isEmpty {
        if !run.isEmpty { result.append(joined(run)) }
        run = []
      } else {
        run.append(line)
      }
    }
    if !run.isEmpty { result.append(joined(run)) }
    return result
  }

  // MARK: - Streaming markdown

  /// The carry between two `markdownStream` calls: the source of the tail whose look the next
  /// delta could still change, always beginning at a line the block loop above would start a
  /// fresh block at.
  public struct MarkdownStreamState {
    var rest = ""
    public init() {}
  }

  /// Render a streaming run incrementally: `stable` is the rendering of the source no future
  /// delta can reshape, `volatile` the rendering of the rest. Appending each call's `stable`
  /// once and re-replacing only the volatile tail reproduces `markdown` of the whole
  /// accumulated source exactly — the cut falls only on boundaries the block loop cannot join
  /// across — while the work per call is bounded by the open tail rather than the message.
  /// Rendering the whole run per delta was O(n²) over a long reply, and long replies are
  /// exactly where it showed: the re-parse alone passed a frame's budget per delta by ~50 KB.
  ///
  /// What stays volatile is the trailing run the next characters could still extend or
  /// reclassify: an unclosed fence, a quote run, a table (or a lone line of cells that the
  /// next line could crown as a table's header), and always the line still missing its newline.
  public static func markdownStream(
    _ state: inout MarkdownStreamState, appending delta: String, base: NSFont = prose
  ) -> (stable: NSAttributedString, volatile: NSAttributedString) {
    let source = state.rest + delta
    var lines = source.components(separatedBy: "\n")
    let openLine = lines.removeLast()
    let cut = stableLineCount(lines)
    let stableSource = lines[..<cut].map { $0 + "\n" }.joined()
    state.rest = lines[cut...].map { $0 + "\n" }.joined() + openLine
    return (markdown(stableSource, base: base), markdown(state.rest, base: base))
  }

  /// How many leading complete lines are settled — safe to render once and never revisit.
  /// Mirrors `markdown`'s branch order (fence, then table, then quote), so what it walks past
  /// is exactly a block that loop would also have closed by here.
  private static func stableLineCount(_ lines: [String]) -> Int {
    var index = 0
    while index < lines.count {
      let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") {
        // A fence swallows everything until its closer; unclosed, it swallows the future too.
        var end = index + 1
        while end < lines.count,
          !lines[end].trimmingCharacters(in: .whitespaces).hasPrefix("```")
        {
          end += 1
        }
        guard end < lines.count else { return index }
        index = end + 1
        continue
      }
      if let table = Table(lines: lines, start: index) {
        // Rows keep joining while lines parse as cells, so a table touching the end is
        // still growing.
        guard table.end < lines.count else { return index }
        index = table.end
        continue
      }
      // A lone trailing line of cells is one delimiter row away from becoming a header.
      if index == lines.count - 1, Table.cells(lines[index]) != nil { return index }
      if trimmed.hasPrefix(">") {
        var end = index + 1
        while end < lines.count,
          lines[end].trimmingCharacters(in: .whitespaces).hasPrefix(">")
        {
          end += 1
        }
        guard end < lines.count else { return index }
        index = end
        continue
      }
      index += 1
    }
    return lines.count
  }

  // MARK: - Block builders

  /// A code slab, and the one block a copy mark is drawn on — see `copyableCodeKey`. Both the
  /// fences an agent writes and an opened tool call's command come through here, which is why
  /// marking this one function is the whole of it.
  private static func codeBlock(_ body: [String]) -> NSAttributedString {
    let text = NSMutableAttributedString()
    for line in body {
      text.append(
        NSAttributedString(
          string: line + "\n",
          attributes: [
            .font: mono, .foregroundColor: NSColor.labelColor,
          ]))
    }
    let block = NSMutableAttributedString(
      attributedString: slab(
        text,
        BlockStyle(
          fill: .quaternarySystemFill, indent: 12, trailingRoom: copyMarkWidth,
          trailingRoomLines: .first, lineHeight: 1.1)))
    // What the mark copies, carried rather than recovered from the storage: the pads and margins
    // a slab is built out of are blank lines like any other, so the block's own characters cannot
    // say where its text starts and stops.
    block.addAttribute(
      copyableCodeKey, value: body.joined(separator: "\n"),
      range: NSRange(location: 0, length: block.length))
    return block
  }

  /// The room a code slab's copy mark takes at the trailing edge of its first line: the glyph, a
  /// gap so no code touches it, and the block's own indent on its far side. Drawn, never typed —
  /// the same reason a message's `…` is (see `messageMarkWidth`), and here it also has to stay
  /// out of what the mark itself copies.
  public static let copyMarkWidth: CGFloat = 30

  /// The text a code slab's copy mark puts on the pasteboard, carried across the whole of the
  /// slab. No trailing newline: what is copied here is most often a shell command, and a
  /// newline pasted into a terminal is the command run rather than offered.
  public static let copyableCodeKey = NSAttributedString.Key("hukan.copyableCode")

  /// The code under a character offset, and how far the slab it marks runs. Nil anywhere else —
  /// including inside a user message, whose own slab flattens the code block it contains.
  public static func copyableCode(in storage: NSAttributedString, at index: Int) -> (
    code: String, range: NSRange
  )? {
    guard index >= 0, index < storage.length else { return nil }
    var range = NSRange(location: 0, length: 0)
    guard
      let code = storage.attribute(
        copyableCodeKey, at: index, longestEffectiveRange: &range,
        in: NSRange(location: 0, length: storage.length)) as? String
    else { return nil }
    return (code, range)
  }

  private static func quote(_ body: [String], base: NSFont) -> NSAttributedString {
    let text = NSMutableAttributedString()
    for line in body {
      text.append(styled(line, base: base))
      text.append(NSAttributedString(string: "\n", attributes: [.font: base]))
    }
    text.addAttribute(
      .foregroundColor, value: NSColor.secondaryLabelColor,
      range: NSRange(location: 0, length: text.length))
    return slab(
      text,
      BlockStyle(
        fill: blockquoteFill, accent: blockquoteAccent,
        indent: 16))
  }

  private static func heading(_ body: String, level: Int, base: NSFont) -> NSAttributedString {
    // Two steps only. A six-level scale in a chat transcript just makes noise.
    let size = level <= 2 ? base.pointSize + 3 : base.pointSize + 1
    let text = NSMutableAttributedString(
      attributedString:
        styled(body, base: .systemFont(ofSize: size, weight: .bold)))
    text.append(NSAttributedString(string: "\n", attributes: [.font: base]))
    applyBlock(
      BlockStyle(
        indent: 0, spacingBefore: level <= 2 ? 18 : 14, spacingAfter: 4,
        lineHeight: 1.05), to: text)
    return text
  }

  private static func listItem(_ body: String, marker: String, indent: Int, base: NSFont)
    -> NSAttributedString
  {
    let text = NSMutableAttributedString(
      string: marker + "  ",
      attributes: [
        .font: base, .foregroundColor: NSColor.tertiaryLabelColor,
      ])
    text.append(styled(body, base: base))
    text.append(NSAttributedString(string: "\n", attributes: [.font: base]))

    // Nesting is by leading spaces; two or four per level are both common in the wild.
    let depth = CGFloat(min(indent / 2, 4))
    let paragraph = NSMutableParagraphStyle()
    paragraph.firstLineHeadIndent = 4 + depth * 14
    paragraph.headIndent = 4 + depth * 14 + 16
    paragraph.lineHeightMultiple = 1.15
    paragraph.paragraphSpacing = 3
    text.addAttribute(
      .paragraphStyle, value: paragraph,
      range: NSRange(location: 0, length: text.length))
    return text
  }

  /// A hairline, not a band. The margins have to be their own paragraphs: spacing set on the
  /// filled one lands inside the fragment and gets painted, turning the rule into a slab.
  private static func rule() -> NSAttributedString {
    let line = NSMutableAttributedString(
      string: "\n",
      attributes: [
        .font: NSFont.systemFont(ofSize: 1),
        .blockBackground: NSColor.separatorColor,
        .paragraphStyle: {
          let paragraph = NSMutableParagraphStyle()
          paragraph.lineHeightMultiple = 1
          paragraph.maximumLineHeight = 1
          return paragraph
        }(),
      ])
    let text = NSMutableAttributedString(attributedString: spacer(10))
    text.append(line)
    text.append(spacer(10))
    return text
  }

  private static func orderedBody(of line: String) -> (String, String)? {
    let digits = line.prefix { $0.isNumber }
    guard !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") else { return nil }
    return (digits + ".", String(line.dropFirst(digits.count + 2)))
  }

  /// A GFM pipe table. Drawn as a `TableAttachment` sized to the pane rather than with
  /// NSTextTable: text tables are a TextKit 1 feature whose behaviour under TextKit 2 is not
  /// something to stake the transcript on.
  private struct Table {
    let header: [String]
    let rows: [[String]]
    /// Index just past the table, for the caller's loop.
    let end: Int

    init?(lines: [String], start: Int) {
      guard start + 1 < lines.count,
        let header = Self.cells(lines[start]),
        let divider = Self.cells(lines[start + 1]),
        divider.count == header.count,
        divider.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } && $0.contains("-") })
      else { return nil }

      var rows: [[String]] = []
      var index = start + 2
      while index < lines.count, let row = Self.cells(lines[index]) {
        rows.append(row)
        index += 1
      }
      self.header = header
      self.rows = rows
      self.end = index
    }

    /// A row is `| a | b |`, with the outer pipes optional. Escaped pipes are left alone
    /// rather than split on. Not private: `stableLineCount` asks the same question to know
    /// whether a trailing line could still become a table's header.
    static func cells(_ line: String) -> [String]? {
      var trimmed = line.trimmingCharacters(in: .whitespaces)
      guard trimmed.contains("|") else { return nil }
      if trimmed.hasPrefix("|") { trimmed.removeFirst() }
      if trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|") { trimmed.removeLast() }
      let parts =
        trimmed
        .replacingOccurrences(of: "\\|", with: "\u{0}")
        .components(separatedBy: "|")
        .map {
          $0.replacingOccurrences(of: "\u{0}", with: "|")
            .trimmingCharacters(in: .whitespaces)
        }
      return parts.count >= 2 ? parts : nil
    }

    func rendered(base: NSFont) -> NSAttributedString {
      // Cells carry inline markup of their own, and the column has to be measured after
      // it is resolved — padding around a raw `**bold**` would be wrong by four cells.
      //
      // Word-wrapping, not the drawing default of char-wrapping: a squeezed column should break
      // `transcript` before the space, not into `transcrip`/`t`. CJK still wraps between glyphs
      // (each is its own break unit), so this only spares Latin words. Baked onto the cell so the
      // height measured in `TableLayout` and the glyphs drawn there break the same way.
      let headerCells = header.map { Self.wrapped(Transcript.styled($0, base: Self.headerFont)) }
      let bodyCells = rows.map { row in row.map { Self.wrapped(Transcript.styled($0, base: mono)) }
      }

      // The table draws itself to the pane's width (see `TableAttachment`) rather than laying out
      // as tab-stopped rows that fall apart once wider than the pane. It rides as an attachment on
      // its own line, with a blank line of breathing room on each side. Its markdown rides along so
      // a copied selection expands back to text (see `ReadingView.selectedText`).
      let attachment = TableAttachment(
        header: headerCells, rows: bodyCells,
        markdown: Self.markdownSource(header: header, rows: rows))
      let result = NSMutableAttributedString(attributedString: Transcript.spacer(7))
      let line = NSMutableAttributedString(
        attributedString: NSAttributedString(attachment: attachment))
      line.append(NSAttributedString(string: "\n"))
      result.append(line)
      result.append(Transcript.spacer(7))
      return result
    }

    private static let headerFont = NSFont.monospacedSystemFont(
      ofSize: mono.pointSize, weight: .semibold)

    /// The table rebuilt as a GFM pipe table from its raw cells (markup and all), so a copied
    /// selection pastes the source the agent wrote. Literal pipes in a cell are re-escaped, the
    /// inverse of the `cells` parser that unescaped them.
    private static func markdownSource(header: [String], rows: [[String]]) -> String {
      func line(_ cells: [String]) -> String {
        "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ")
          + " |"
      }
      var lines = [line(header), line(Array(repeating: "---", count: header.count))]
      lines.append(contentsOf: rows.map(line))
      return lines.joined(separator: "\n")
    }

    /// A copy of the cell that wraps at word boundaries rather than mid-glyph.
    private static func wrapped(_ cell: NSAttributedString) -> NSAttributedString {
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineBreakMode = .byWordWrapping
      let result = NSMutableAttributedString(attributedString: cell)
      result.addAttribute(
        .paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
      return result
    }
  }

  private struct InlineStyle {
    var bold = false
    var italic = false
    var strikethrough = false
    var link: URL?
  }

  /// Inline markup — bold, italic, inline code, strikethrough, links — on top of `base`.
  ///
  /// Hand-rolled rather than handed to `AttributedString(markdown:)`, which follows
  /// CommonMark's flanking rules to the letter: a `**` next to punctuation only opens
  /// emphasis if it is also next to whitespace. Japanese hits that constantly, because
  /// emphasis lands on quoted or bracketed phrases — `**「…」**` and `**（…）**` both come
  /// back as literal asterisks. Delimiters are simply paired here, which is what a
  /// transcript wants — bar an underscore inside a word, which is an identifier's.
  fileprivate static func styled(_ line: String, base: NSFont) -> NSAttributedString {
    let result = NSMutableAttributedString()
    render(Substring(line), base: base, style: InlineStyle(), into: result)
    return result
  }

  private static func render(
    _ text: Substring, base: NSFont,
    style: InlineStyle, into result: NSMutableAttributedString
  ) {
    var plain = ""
    var index = text.startIndex

    func flush() {
      guard !plain.isEmpty else { return }
      result.append(attributed(plain, base: base, style: style))
      plain = ""
    }

    /// The next occurrence of `marker` that could close a span opened here.
    func close(_ marker: String, from start: String.Index) -> Range<String.Index>? {
      text.range(of: marker, range: start..<text.endIndex)
    }

    /// An underscore is a delimiter only at a word's edge, CommonMark's one flanking rule kept:
    /// `snake_case_name` written outside a code span is an identifier, not `case` in italics.
    /// The word is ASCII's alone — CommonMark counts kana and kanji too, which would leave
    /// `これは_重要_です` upright.
    func isWordCharacter(_ character: Character) -> Bool {
      character.isASCII && (character.isLetter || character.isNumber)
    }

    /// The next `_` that ends a word rather than sitting inside one.
    func closeUnderscore(from start: String.Index) -> Range<String.Index>? {
      var from = start
      while let found = close("_", from: from) {
        if found.upperBound == text.endIndex || !isWordCharacter(text[found.upperBound]) {
          return found
        }
        from = found.upperBound
      }
      return nil
    }

    while index < text.endIndex {
      let rest = text[index...]

      if rest.hasPrefix("\\"), text.index(after: index) < text.endIndex {
        let escaped = text.index(after: index)
        plain.append(text[escaped])
        index = text.index(after: escaped)
        continue
      }

      // Code spans win: nothing inside them is markup.
      if rest.hasPrefix("`") {
        let start = text.index(after: index)
        if let end = close("`", from: start) {
          flush()
          var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: base.pointSize - 1, weight: .regular),
            .foregroundColor: style.link == nil ? NSColor.systemTeal : NSColor.linkColor,
          ]
          // Code can be the label of an explicit link. Its contents are still literal.
          if let link = style.link { attributes[.link] = link }
          result.append(
            NSAttributedString(
              string: String(text[start..<end.lowerBound]), attributes: attributes))
          index = end.upperBound
          continue
        }
      }

      // Longest marker first, so `**` is never mistaken for the start of `*`.
      if let marker = ["**", "~~", "*", "_"].first(where: { rest.hasPrefix($0) }) {
        let start = text.index(index, offsetBy: marker.count)
        let end =
          marker == "_"
          ? (index > text.startIndex && isWordCharacter(text[text.index(before: index)])
            ? nil : closeUnderscore(from: start))
          : close(marker, from: start)
        if let end, start < end.lowerBound {
          flush()
          var inner = style
          switch marker {
          case "**": inner.bold = true
          case "~~": inner.strikethrough = true
          default: inner.italic = true
          }
          render(text[start..<end.lowerBound], base: base, style: inner, into: result)
          index = end.upperBound
          continue
        }
      }

      // A bare URL is a link too, and until now it was not: markdown syntax is what an agent
      // writes least — `gh pr create` answers with a naked URL, and so does the sentence that
      // reports it — so the most valuable address in the transcript was plain black text.
      //
      // The rule stays narrow so it stays explicable: an explicit `http(s)://`, or `file:///` for
      // a file on this Mac, running to the first space, with trailing sentence punctuation handed
      // back. No `www.`-style guessing, which is what would start turning `foo.bar` inside a
      // snippet blue. Code spans return above this and fenced blocks never reach `styled` at all,
      // so neither can be touched.
      if style.link == nil,
        ["http://", "https://", "file:///"].contains(where: { rest.hasPrefix($0) })
      {
        let end = autolinkEnd(of: rest)
        if end > rest.startIndex, let url = URL(string: String(rest[rest.startIndex..<end])) {
          flush()
          var inner = style
          inner.link = url
          // Appended, not recursed: a URL is full of the characters this walker treats as
          // markup — `_` most of all — and its text is not markdown.
          result.append(attributed(String(rest[rest.startIndex..<end]), base: base, style: inner))
          index = end
          continue
        }
      }

      if text[index] == "[" || text[index] == "!", let link = MarkdownLink(rest) {
        flush()
        var inner = style
        // A badge wrapped in a link goes where the outer link goes, not to the picture.
        inner.link = style.link ?? link.url
        if link.isImage && link.label.isEmpty {
          let name = link.url?.lastPathComponent ?? ""
          result.append(attributed(name.isEmpty ? "Image" : name, base: base, style: inner))
        } else {
          render(link.label, base: base, style: inner, into: result)
        }
        index = link.end
        continue
      }

      plain.append(text[index])
      index = text.index(after: index)
    }
    flush()
  }

  /// Where an autolinked URL stops: the first space, less the punctuation that belongs to the
  /// sentence rather than the address. A closing bracket is given back only when it closes
  /// nothing inside the URL, so `(https://example.com/a_(b))` keeps its inner pair and loses the
  /// outer one. The reading view asks it too, for a URL right-clicked inside code.
  static func autolinkEnd(of text: Substring) -> Substring.Index {
    var end = text.firstIndex(where: { $0.isWhitespace }) ?? text.endIndex
    let trailing = Set(".,;:!?'\"\u{201d}\u{2019}\u{3001}\u{3002}\u{ff0c}\u{ff0e}")
    while end > text.startIndex {
      let last = text.index(before: end)
      let character = text[last]
      if trailing.contains(character) {
        end = last
        continue
      }
      if character == ")" || character == "]" {
        let opening: Character = character == ")" ? "(" : "["
        let inside = text[text.startIndex..<end]
        if inside.filter({ $0 == character }).count > inside.filter({ $0 == opening }).count {
          end = last
          continue
        }
      }
      break
    }
    return end
  }

  private static func attributed(_ string: String, base: NSFont, style: InlineStyle)
    -> NSAttributedString
  {
    var font =
      style.bold
      ? NSFont.systemFont(ofSize: base.pointSize, weight: .bold)
      : base
    if style.italic, let italic = italicized(font) { font = italic }

    var attributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: style.link == nil ? NSColor.labelColor : NSColor.linkColor,
    ]
    if style.strikethrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
    if let link = style.link { attributes[.link] = link }
    return NSAttributedString(string: string, attributes: attributes)
  }

  private static func italicized(_ font: NSFont) -> NSFont? {
    NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
  }

  /// `#` through `######`, and only when followed by a space — `#1` is not a heading.
  private static func headingLevel(of line: String) -> Int? {
    let hashes = line.prefix { $0 == "#" }.count
    guard (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") else { return nil }
    return hashes
  }

  private static func bulletBody(of line: String) -> String? {
    for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
      return String(line.dropFirst(marker.count))
    }
    return nil
  }

  /// Tools hukan answers with a card of its own — the agent's question, the agent's task list —
  /// so a transcript line for the call would only repeat what is already on screen. The task
  /// tools are the sharper case: `TaskUpdate` is a status and an id, which says nothing at all
  /// without the list beside it, and `TaskCreate`'s subject is a row of that list already.
  /// `TaskStop` and `TaskOutput` only share the prefix — they drive background tasks, and are
  /// ordinary calls with an ordinary line. `update_plan` (the desktop app's `ccd_turn`, spelt out
  /// here rather than named through the engine's type) is the task list on newer models, and its
  /// `{"advance": true}` says as little on its own as `TaskUpdate` does. Its `wrap_up` has the
  /// next-step box and the row's status, and the answer the agent writes after it says the rest.
  ///
  /// The live path skips the block outright; this is what keeps a conversation *replayed* from
  /// disk reading the way it did while it ran.
  public static func hasOwnCard(tool name: String) -> Bool {
    name == "AskUserQuestion" || name == "TaskCreate" || name == "TaskUpdate"
      || name == "mcp__ccd_turn__update_plan" || name == "mcp__ccd_turn__wrap_up"
  }

  /// The tools that launch a subagent — `Agent`, and `Task`, its name in engines before it.
  public static func launchesSubagent(tool name: String) -> Bool {
    name == "Agent" || name == "Task"
  }

  /// `subagent`, for a call that launches one, is where its conversation is read from when the call
  /// is opened (see `ToolCallToken.subagent`). A subagent is no row on the rail, so the call that
  /// sent it is where what it did is read — in the conversation that sent it, at the point it was
  /// sent.
  ///
  /// `changes` is what the call did to the file it wrote, drawn at the end of its line; `id` is the
  /// call's own, which is how a result arriving after the line is drawn finds it. `result` is what
  /// the call returned, when it is already known — a conversation read back off disk.
  public static func toolUse(
    name: String, input: [String: Any], subagent: (() -> NSAttributedString?)? = nil,
    id: String? = nil, changes: LineChanges? = nil, result: ToolResult? = nil
  ) -> NSAttributedString {
    // Nothing at all for a call that has a card — and nothing rather than a filter in `render`,
    // so the time separators land in exactly the same places whether a conversation is rendered
    // whole or in slices (see `render`).
    if hasOwnCard(tool: name) { return NSAttributedString() }
    // ExitPlanMode's payload is a plan to read, not a command to glance at, so it renders as
    // markdown under a "Here is Claude's plan:" header — no mechanical tool name (matching the
    // Claude Code CLI and Unterm). A long plan shows its first lines and folds the rest.
    if name == "ExitPlanMode",
      let plan = (input["plan"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !plan.isEmpty
    {
      return planBlock(plan)
    }
    let argument = toolArgument(tool: name, input: input)

    // Something to hide — a multi-line command, a single line clipped in its summary, or what the
    // call returned — folds behind a disclosure. Folded is the default, and folded is plain text:
    // a clickable line carrying the payload, no view attachment until it is opened (see
    // `toolCallLinkRun` and the transcript view's delegate). A call with an id always folds, since
    // its result is something to reveal — and it folds whether or not that result has arrived, so
    // a call drawn live, before its result, has the shape it has when read back. Only a call with
    // no id (nothing could ever answer it) is the same shape without the click.
    // Both forms get the same top and bottom breathing room, so a tool call sits apart from the
    // prose around it and from the next call instead of crowding against them.
    let block = NSMutableAttributedString(attributedString: spacer(7))
    // A subagent's conversation is something to open whatever the prompt's length.
    let child = launchesSubagent(tool: name) ? subagent : nil
    if id != nil || (argument.map { $0.full != $0.summary } ?? false) || child != nil {
      let token = ToolCallToken(
        name: name, summary: argument?.summary ?? "", full: argument?.full ?? "",
        subagent: child, toolUseID: id, changes: changes, result: result)
      block.append(toolCallLinkRun(token))
    } else {
      let line = NSMutableAttributedString(
        string: name, attributes: [.font: mono, .foregroundColor: NSColor.secondaryLabelColor])
      line.append(
        NSAttributedString(
          string: "  " + (argument?.summary ?? ""),
          attributes: [.font: mono, .foregroundColor: NSColor.tertiaryLabelColor]))
      if let id { line.addAttribute(toolUseIDKey, value: id, range: whole(line)) }
      if let changes { line.append(changesRun(changes, attributes: [:])) }
      block.append(line)
    }
    block.append(NSAttributedString(string: "\n", attributes: [.font: mono]))
    block.append(spacer(3))
    return block
  }

  /// The custom attribute both fold states carry, so a click can recover the call's payload.
  public static let toolTokenKey = NSAttributedString.Key("hukan.toolCallToken")
  /// Present across an opened tool call's whole extent, so a click on its header can find how
  /// far the block runs and fold all of it back into the one-line form.
  public static let toolExpandedKey = NSAttributedString.Key("hukan.toolCallExpanded")
  /// On the captions an opened call puts over its parts (`Result`, `Error`). They are hukan's words
  /// and not the conversation's, so a find passes over them: "result" would match every call.
  static let toolLabelKey = NSAttributedString.Key("hukan.toolCallLabel")
  /// The call's id, across the part of its line the lines it changed are drawn after — the name
  /// and summary of a call with no fold, the whole folded line, the header of an opened one.
  public static let toolUseIDKey = NSAttributedString.Key("hukan.toolUseID")

  /// `  +12 −3`, green then red, after a call's line: the lines that call changed. Only a count
  /// the engine's own patch gave — a call that wrote nothing, or that failed, draws nothing.
  /// `attributes` are the line's own (a fold's link and token), so the count belongs to it.
  static func changesRun(_ changes: LineChanges, attributes: [NSAttributedString.Key: Any])
    -> NSAttributedString
  {
    var base = attributes
    base[toolUseIDKey] = nil
    base[.font] = mono
    let run = NSMutableAttributedString(
      string: "  +\(changes.added)",
      attributes: base.merging([.foregroundColor: NSColor.systemGreen]) { $1 })
    run.append(
      NSAttributedString(
        string: " −\(changes.removed)",
        attributes: base.merging([.foregroundColor: NSColor.systemRed]) { $1 }))
    return run
  }

  /// Where a call's line takes the lines it changed, once its result has said, and what goes
  /// there — the live path draws the line when the call goes out and learns what it did only from
  /// the result. Nil when the line is not in `text`, or already says. Searched from the end, which
  /// is where a call whose result just arrived is.
  public static func addingChanges(
    _ changes: LineChanges, toToolUse id: String, in text: NSAttributedString
  ) -> (at: Int, run: NSAttributedString)? {
    var found: NSRange?
    text.enumerateAttribute(toolUseIDKey, in: whole(text), options: .reverse) {
      value, range, stop in
      guard value as? String == id else { return }
      found = range
      stop.pointee = true
    }
    guard let range = found else { return nil }
    let attributes = text.attributes(at: range.location, effectiveRange: nil)
    if let token = attributes[toolTokenKey] as? ToolCallToken {
      guard token.changes == nil else { return nil }
      token.changes = changes
    }
    return (NSMaxRange(range), changesRun(changes, attributes: attributes))
  }

  private static func whole(_ text: NSAttributedString) -> NSRange {
    NSRange(location: 0, length: text.length)
  }

  /// The folded tool call as one clickable transcript line: a `▸` disclosure, the tool name, and
  /// the clipped summary — no trailing newline, since the caller (or a collapse) places it.
  /// The payload rides in `toolTokenKey`; a `.link` gives the run link-click behaviour and the
  /// hand cursor (its value is unused — the delegate reads the token). `linkTextAttributes` on the
  /// text view is emptied so the link keeps these colours instead of turning blue and underlined.
  static func toolCallLinkRun(_ token: ToolCallToken) -> NSAttributedString {
    if token.rendersMarkdown { return planFoldedRun(token) }
    let line = NSMutableAttributedString(
      string: "▸ \(token.name)",
      attributes: [.font: mono, .foregroundColor: NSColor.secondaryLabelColor])
    line.append(
      NSAttributedString(
        string: "  " + token.summary,
        attributes: [.font: mono, .foregroundColor: NSColor.tertiaryLabelColor]))
    if let id = token.toolUseID { line.addAttribute(toolUseIDKey, value: id, range: whole(line)) }
    if let changes = token.changes { line.append(changesRun(changes, attributes: [:])) }
    line.addAttributes(
      [.link: toolCallLinkURL, toolTokenKey: token],
      range: NSRange(location: 0, length: line.length))
    return line
  }

  /// The opened tool call, and it is all text: a `▾` header line that folds it back on click,
  /// then the full command as a code-block slab. Deliberately not a view attachment — macOS's
  /// NSTextView asks an attachment for its view provider and then never loads the provider's
  /// view (measured live: providerRequests grew, viewLoads stayed 0 forever), so a view-based
  /// block reserves its box but can neither draw nor take a click. Text draws everywhere, the
  /// body is selectable for free, and the header click is a link like the folded line's.
  static func toolCallExpandedRun(_ token: ToolCallToken) -> NSAttributedString {
    if token.rendersMarkdown { return planExpandedRun(token) }
    let result = NSMutableAttributedString(
      string: "▾ \(token.name)",
      attributes: [
        .font: mono, .foregroundColor: NSColor.secondaryLabelColor,
        .link: toolCallLinkURL,
      ])
    if let id = token.toolUseID {
      result.addAttribute(toolUseIDKey, value: id, range: whole(result))
    }
    if let changes = token.changes {
      result.append(changesRun(changes, attributes: [.link: toolCallLinkURL]))
    }
    result.append(NSAttributedString(string: "\n", attributes: [.font: mono]))
    if !token.full.isEmpty {
      result.append(codeBlock(token.full.components(separatedBy: "\n")))
    }
    // A subagent's own transcript already ends in the report its call returned, so the result
    // under it would say that report twice. An error is not that report — a call can fail after
    // its subagent wrote a few lines — so it is shown whatever is above it.
    let child = token.subagent?()
    if let child, child.length > 0 { result.append(subagentBlock(child)) }
    if let returned = token.result, (child?.length ?? 0) == 0 || returned.isError {
      result.append(resultBlock(returned))
    }
    result.addAttributes(
      [toolTokenKey: token, toolExpandedKey: true],
      range: NSRange(location: 0, length: result.length))
    return result
  }

  /// What a call returned, under a line saying which it is — a result, or the error the engine
  /// flagged: its text whole, as a code slab like the command above it, then each image it carried.
  /// Whole rather than clipped, since a find reads the whole result and has to be able to show
  /// what it found there.
  static func resultBlock(_ returned: ToolResult) -> NSAttributedString {
    let result = NSMutableAttributedString(attributedString: spacer(4))
    result.append(
      NSAttributedString(
        string: (returned.isError ? "Error" : "Result") + "\n",
        attributes: [
          .font: NSFont.systemFont(ofSize: 11, weight: .medium),
          .foregroundColor: returned.isError ? NSColor.systemRed : NSColor.tertiaryLabelColor,
          toolLabelKey: true,
        ]))
    if !returned.text.isEmpty {
      result.append(codeBlock(returned.text.components(separatedBy: "\n")))
    }
    // Each image a line of its own, with the room around it a code slab's margin gives the text.
    for image in returned.images.compactMap(NSImage.init(data:)) {
      result.append(spacer(6))
      result.append(imageThumbnail(image, maxSide: 360))
      result.append(NSAttributedString(string: "\n", attributes: [.font: prose]))
    }
    if !returned.images.isEmpty { result.append(spacer(6)) }
    return result
  }

  /// Where a result arriving after its call's line was drawn is put: on the call's token, which is
  /// what an opening reads. A folded call shows no result, so it needs no edit; one already open —
  /// by a click while it ran, or by a find — is drawn again, and the block to replace and what
  /// replaces it are returned. Nil for a folded call and for an id no call in `text` carries.
  public static func settingResult(
    _ returned: ToolResult, toToolUse id: String, in text: NSAttributedString
  ) -> (range: NSRange, run: NSAttributedString)? {
    var found: (token: ToolCallToken, at: Int)?
    text.enumerateAttribute(toolUseIDKey, in: whole(text), options: .reverse) {
      value, range, stop in
      guard value as? String == id else { return }
      if let token = text.attribute(toolTokenKey, at: range.location, effectiveRange: nil)
        as? ToolCallToken
      {
        found = (token, range.location)
      }
      stop.pointee = true
    }
    guard let (token, at) = found else { return nil }
    token.result = returned
    // The opened block's extent is what its marker spans — the same reading a fold click uses.
    var extent = NSRange(location: 0, length: 0)
    guard
      text.attribute(toolExpandedKey, at: at, longestEffectiveRange: &extent, in: whole(text))
        != nil
    else { return nil }
    return (extent, toolCallExpandedRun(token))
  }

  /// A subagent's conversation inside the call that launched it, under a line saying whose it is.
  /// Read-only through and through: the folds and links of its own tool calls are taken off, since
  /// a click inside the opened call already means "fold the call", and a call inside it that also
  /// answered to a click would leave which one the click meant to chance. Its messages lose the
  /// marks a fork or a rollback hangs off, too — that conversation is not this session's to cut.
  static func subagentBlock(_ child: NSAttributedString) -> NSAttributedString {
    let result = NSMutableAttributedString(attributedString: spacer(4))
    result.append(
      NSAttributedString(
        string: "Subagent's transcript\n",
        attributes: [
          .font: NSFont.systemFont(ofSize: 11, weight: .medium),
          .foregroundColor: NSColor.tertiaryLabelColor,
          toolLabelKey: true,
        ]))
    let body = NSMutableAttributedString(attributedString: child)
    let whole = NSRange(location: 0, length: body.length)
    for key in [NSAttributedString.Key.link, toolTokenKey, toolExpandedKey, toolUseIDKey] {
      body.removeAttribute(key, range: whole)
    }
    result.append(body)
    return result
  }

  public static let toolCallLinkURL = URL(string: "hukan:toolcall")!

  // MARK: ExitPlanMode

  /// The plan header, borrowed from the Claude Code CLI's own phrasing. No mechanical tool name.
  public static let planHeaderText = "Here is Claude's plan:"

  /// A plan in the transcript is a compact, foldable record: just the header, folded, so it does
  /// not dominate the log. The plan you read to *decide* is the scrollable box in the approval
  /// card (`PlanBox`); this keeps it reachable afterwards — open it to read the whole plan back.
  static func planBlock(_ plan: String) -> NSAttributedString {
    let result = NSMutableAttributedString(attributedString: spacer(7))
    result.append(
      planFoldedRun(
        ToolCallToken(
          name: "ExitPlanMode", summary: "", full: plan, rendersMarkdown: true)))
    result.append(NSAttributedString(string: "\n", attributes: [.font: mono]))
    result.append(spacer(3))
    return result
  }

  /// The folded plan: just the `▸ Here is Claude's plan:` header, a toggle link carrying the token
  /// so a click opens the whole plan (see `planExpandedRun`).
  static func planFoldedRun(_ token: ToolCallToken) -> NSAttributedString {
    let result = NSMutableAttributedString(
      string: "▸ " + planHeaderText,
      attributes: [
        .font: prose, .foregroundColor: NSColor.secondaryLabelColor, .link: toolCallLinkURL,
      ])
    result.addAttributes([toolTokenKey: token], range: NSRange(location: 0, length: result.length))
    return result
  }

  /// The opened plan: a `▾` header that folds it back on click, then the whole plan as markdown.
  static func planExpandedRun(_ token: ToolCallToken) -> NSAttributedString {
    let result = NSMutableAttributedString(
      string: "▾ " + planHeaderText + "\n",
      attributes: [
        .font: prose, .foregroundColor: NSColor.secondaryLabelColor, .link: toolCallLinkURL,
      ])
    result.append(markdown(token.full))
    result.addAttributes(
      [toolTokenKey: token, toolExpandedKey: true],
      range: NSRange(location: 0, length: result.length))
    return result
  }

  /// What you said, set apart from what the agent said.
  ///
  /// Scrolling back through a long transcript, the one thing being looked for is usually
  /// "where did I last ask for something", so this gets a tint and an indent rather than
  /// just a heavier font. The `>` stays because the transcript is also read as plain text
  /// through AppleScript, where the tint does not exist.
  ///
  /// Rendered as markdown too: people type backticks and bold, and showing them raw here
  /// while formatting the reply reads like a bug.
  /// `forkAnchor` is the transcript record this message follows — carried as an attribute over
  /// the whole block so the mark's menu can offer to rewind here and branch, without the view
  /// having to know anything about sessions. Nil leaves the block unmarked: the first message of
  /// a conversation has nothing before it to fork from.
  public static func userMessage(
    _ string: String, images: [NSImage] = [], forkAnchor: String? = nil
  ) -> NSAttributedString {
    let base = NSFont.systemFont(ofSize: 14, weight: .medium)
    let result = NSMutableAttributedString(attributedString: markdown(string, base: base))

    // markdown() terminates every line, and a tinted trailing newline draws as a stray
    // band below the text. Style the body, then close the paragraph outside it.
    if result.string.hasSuffix("\n") {
      result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1))
    }

    // Show what you attached, not just its filename — a thumbnail of each image under the text,
    // so a message that was mostly a screenshot reads as one.
    for image in images {
      if result.length > 0 {
        result.append(NSAttributedString(string: "\n", attributes: [.font: base]))
      }
      result.append(imageThumbnail(image))
    }

    // A marked message keeps its trailing edge clear on every line, not just the last: the mark
    // sits at the block's vertical centre, so any line could be the one beside it.
    let block = NSMutableAttributedString(
      attributedString: slab(
        result,
        BlockStyle(
          fill: .controlAccentColor.withAlphaComponent(0.14),
          accent: .controlAccentColor.withAlphaComponent(0.7),
          indent: 14, trailingRoom: forkAnchor == nil ? 0 : messageMarkWidth), margin: 10))
    // A fence you typed is not a code slab: the message's own `applyBlock` has just written its
    // indent and its tint over every paragraph inside, so there is no block for a mark to sit at
    // the corner of, and the room it would want is the room the `…` is already using.
    block.removeAttribute(copyableCodeKey, range: NSRange(location: 0, length: block.length))
    if let forkAnchor {
      block.addAttribute(
        forkAnchorKey, value: forkAnchor, range: NSRange(location: 0, length: block.length))
    }
    return block
  }

  /// The room a message's `…` takes at the block's trailing edge, on every line: the dots, a gap
  /// so no word touches them, and the block's own text indent on their far side (the view draws
  /// the mark that far in, so it lines up with where the text stops rather than with the fill).
  /// The mark is the message's own menu and it is drawn, never typed — as text it would either sit
  /// inline, wrapping wherever the line happened to end, or take a line of its own to reach the
  /// edge, and it would be copied out with the message, which is furniture no one said. See
  /// `ReadingView.drawMarks`.
  public static let messageMarkWidth: CGFloat = 30

  /// The uuid a fork started from this block would truncate at. Present across the whole of a
  /// user message that has a conversation before it — see `userMessage(_:images:forkAnchor:)`.
  public static let forkAnchorKey = NSAttributedString.Key("hukan.forkAnchor")

  /// Every place in a transcript a fork could be taken, in the order they were said. One entry
  /// per user message that has a conversation above it; `range.location` is where that message
  /// begins, which is how much of the transcript a branch taken there inherits.
  public static func forkPoints(in storage: NSAttributedString) -> [(
    anchor: String, range: NSRange
  )] {
    var points: [(anchor: String, range: NSRange)] = []
    storage.enumerateAttribute(
      forkAnchorKey, in: NSRange(location: 0, length: storage.length)
    ) { value, range, _ in
      guard let anchor = value as? String else { return }
      points.append((anchor, range))
    }
    return points
  }

  /// The fork anchor under a character offset, and how far the block it marks runs. Nil where the
  /// transcript carries no anchor — anywhere outside a user message, and on the first one.
  public static func forkAnchor(in storage: NSAttributedString, at index: Int) -> (
    anchor: String, range: NSRange
  )? {
    guard index >= 0, index < storage.length else { return nil }
    var range = NSRange(location: 0, length: 0)
    guard
      let anchor = storage.attribute(
        forkAnchorKey, at: index, longestEffectiveRange: &range,
        in: NSRange(location: 0, length: storage.length)) as? String
    else { return nil }
    return (anchor, range)
  }

  private static func imageThumbnail(_ image: NSImage, maxSide: CGFloat = 180)
    -> NSAttributedString
  {
    let scale = min(1, maxSide / max(image.size.width, image.size.height, 1))
    let attachment = NSTextAttachment()
    attachment.image = image
    attachment.bounds = CGRect(
      x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
    return NSAttributedString(attachment: attachment)
  }

  // MARK: - Time separators

  /// A lull this long earns a timestamp. Same rule as Unity-Unterm: the first block always
  /// gets one so the top says when the conversation started, and after that they appear only
  /// where the conversation actually paused — chat-app style, never per line.
  public static let timeGap: TimeInterval = 5 * 60

  /// Unterm shows these as "12 minutes ago" and repaints once a minute to keep them true.
  /// This transcript is a memoized attributed string that is never re-rendered, so a
  /// relative label would silently go stale. An absolute clock time cannot.
  ///
  /// The locale and zone are arguments rather than assumptions, and default to the user's, which
  /// is the app's behaviour: they exist because a render compared byte for byte cannot read the
  /// clock's language off the machine it runs on. The same instant is `12月18日 4:33` here and
  /// `Dec 17 at 7:33 PM` under US English in UTC — nine hours and another language, recorded as
  /// if it were a fact about the drawing.
  public static func timeSeparator(
    _ date: Date, locale: Locale = .autoupdatingCurrent, zone: TimeZone = .autoupdatingCurrent
  ) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.paragraphSpacingBefore = 16
    paragraph.paragraphSpacing = 4
    return NSAttributedString(
      string: stampLabel(date, locale: locale, zone: zone) + "\n",
      attributes: [
        .font: NSFont.systemFont(ofSize: 10, weight: .medium),
        .foregroundColor: NSColor.tertiaryLabelColor,
        .paragraphStyle: paragraph,
      ])
  }

  private static func stampLabel(_ date: Date, locale: Locale, zone: TimeZone) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = locale
    calendar.timeZone = zone
    let built = formatters(locale: locale, zone: zone)
    return calendar.isDateInToday(date)
      ? built.timeOnly.string(from: date)
      : built.dateAndTime.string(from: date)
  }

  /// Kept per locale and zone rather than built per call: a transcript has one of these between
  /// every pair of turns, and a `DateFormatter` is not cheap to make.
  private static var formatterCache:
    [String: (timeOnly: DateFormatter, dateAndTime: DateFormatter)] =
      [:]

  private static func formatters(
    locale: Locale, zone: TimeZone
  ) -> (timeOnly: DateFormatter, dateAndTime: DateFormatter) {
    let key = "\(locale.identifier)|\(zone.identifier)"
    if let kept = formatterCache[key] { return kept }
    func make(_ template: String) -> DateFormatter {
      let formatter = DateFormatter()
      formatter.locale = locale
      formatter.timeZone = zone
      formatter.setLocalizedDateFormatFromTemplate(template)
      return formatter
    }
    let built = (timeOnly: make("jmm"), dateAndTime: make("MMMdjmm"))
    formatterCache[key] = built
    return built
  }

  /// A command the person ran after `!`, as a conversation read back draws it: the command, then
  /// what it printed. The live path draws the two halves apart — the command as it starts, the
  /// output once it has ended — and the halves concatenate to this.
  static func userShell(_ command: String, output: String?, exitCode: Int?) -> NSAttributedString {
    let block = NSMutableAttributedString(attributedString: userShellCommand(command))
    block.append(userShellOutput(output, exitCode: exitCode))
    return block
  }

  /// The command half: the person's tint, since they typed it, and the code face behind the `!`
  /// that ran it — what tells it apart from a message, and from a command the agent ran.
  public static func userShellCommand(_ command: String) -> NSAttributedString {
    let body = NSMutableAttributedString(
      string: "! " + command,
      attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium),
        .foregroundColor: NSColor.labelColor,
      ])
    return slab(
      body,
      BlockStyle(
        fill: .controlAccentColor.withAlphaComponent(0.14),
        accent: .controlAccentColor.withAlphaComponent(0.7), indent: 14), margin: 10)
  }

  /// The lines of a command's output the transcript draws; the rest is counted in a note. The
  /// engine was given all of it — this only keeps a `find` or a build log from flooding the pane.
  static let userShellLines = 200

  /// The output half: a code slab, open rather than folded behind a disclosure as an agent's
  /// command is, since reading it is why the person ran it. A failure is said by the exit code the
  /// engine recorded, and a command that printed nothing says so, or nothing would show it ended.
  public static func userShellOutput(_ output: String?, exitCode: Int?) -> NSAttributedString {
    // `isNewline`, not "\n": a CRLF is one Character, which a split on "\n" alone never matches.
    var lines = (output ?? "").split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map(String.init)
    while lines.last?.isEmpty == true { lines.removeLast() }
    let block = NSMutableAttributedString()
    if !lines.isEmpty { block.append(codeBlock(Array(lines.prefix(userShellLines)))) }
    if lines.count > userShellLines {
      block.append(note("… \(lines.count - userShellLines) more lines"))
    }
    if let exitCode, exitCode != 0 {
      block.append(note("Exit code \(exitCode)"))
    } else if lines.isEmpty {
      block.append(note("No output"))
    }
    return block
  }

  public static func note(_ string: String) -> NSAttributedString {
    NSAttributedString(
      string: string + "\n",
      attributes: [
        .font: NSFont.systemFont(ofSize: 11),
        .foregroundColor: NSColor.tertiaryLabelColor,
      ])
  }

  /// A note carrying an address that is meant to be followed.
  ///
  /// A note is built directly rather than run through `styled`, so the autolinking that turns a
  /// bare `https://` blue in an agent's prose never reaches one — which was fine while every note
  /// was a fact about a file, and stopped being fine when one started carrying the address of a
  /// bridged conversation. The link is put on the range the address occupies rather than the
  /// whole line, so the sentence around it stays a note.
  public static func note(_ string: String, linking url: URL) -> NSAttributedString {
    let built = NSMutableAttributedString(attributedString: note(string))
    guard let range = string.range(of: url.absoluteString) else { return built }
    built.addAttribute(.link, value: url, range: NSRange(range, in: string))
    return built
  }

  public static func error(_ string: String) -> NSAttributedString {
    NSAttributedString(
      string: string + "\n",
      attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.systemRed])
  }

  /// The one argument worth showing for a tool call. Printing every argument is unreadable;
  /// printing none leaves you unable to tell what the tool did. `summary` is the first line,
  /// clipped — for anywhere that must stay on one line — and `full` is the untouched value, so
  /// the transcript can spell a multi-line command out instead of hiding it (see `toolUse`).
  static func toolArgument(tool name: String, input: [String: Any]) -> (
    summary: String, full: String
  )? {
    // `skill` is last because it is nothing else's key: a Skill call carries the skill's name
    // and its arguments, and without the name the line reads `Skill` and says nothing about
    // which one ran.
    for key in [
      "file_path", "path", "pattern", "command", "url", "query", "prompt", "description", "plan",
      "skill",
    ] {
      if let value = input[key] as? String {
        var single = value.split(separator: "\n").first.map(String.init) ?? value
        // A plan's first line is usually a markdown heading; drop the leading `#`s so the
        // folded summary and the approval card read as a title, not "## title".
        if key == "plan" {
          single = String(single.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        }
        let summary = single.count > 90 ? String(single.prefix(90)) + "…" : single
        return (summary, value)
      }
    }
    return nil
  }

  /// The single-line form, for the approval card where compactness is the whole point.
  public static func summarize(tool name: String, input: [String: Any]) -> String {
    toolArgument(tool: name, input: input)?.summary ?? ""
  }
}
