import AppKit

/// The same destination can be a path on a conversation's desk or a path relative
/// to a Markdown document. Leave that choice to the reader that owns the link.
struct MarkdownLink {
  let label: Substring
  let url: URL?
  let isImage: Bool
  let end: String.Index

  init?(_ text: Substring) {
    guard text.first == "[" || text.hasPrefix("![") else { return nil }
    let image = text.first == "!"
    let body = text.dropFirst(image ? 2 : 1)
    guard let close = Self.closing("]", for: "[", in: body), body[close...].hasPrefix("](")
    else { return nil }
    let target = body[close...].dropFirst(2)
    let destination: Substring
    let last: String.Index
    if let bracketed = Self.bracketed(target) {
      (destination, last) = bracketed
    } else {
      guard let end = Self.closing(")", for: "(", in: target) else { return nil }
      (destination, last) = (target[..<end], end)
    }
    label = body[..<close]
    url = URL(string: String(destination))
    isImage = image
    end = target.index(after: last)
  }

  /// `(</Users/me/Application Support/a.png>)`: Markdown's spelling for a destination with a space
  /// in it, which is how Codex writes one. The angle brackets are not part of the address, and
  /// parentheses between them need no partner. A second `<` means the first was never closed, and
  /// the `>` ahead belongs to another link on the line.
  private static func bracketed(_ target: Substring) -> (Substring, String.Index)? {
    guard target.first == "<",
      let close = target.dropFirst().firstIndex(where: { "<>".contains($0) || $0.isNewline }),
      target[close] == ">"
    else { return nil }
    let last = target.index(after: close)
    guard last < target.endIndex, target[last] == ")" else { return nil }
    return (target[target.index(after: target.startIndex)..<close], last)
  }

  /// Brackets in the label and parentheses in the filename belong to the link. An escaped
  /// delimiter, or one inside a code span, is literal, as the inline renderer reads it.
  private static func closing(_ close: Character, for open: Character, in text: Substring)
    -> String.Index?
  {
    var depth = 0
    var index = text.startIndex
    while index < text.endIndex {
      let character = text[index]
      if character == "\\" {
        index = text.index(after: index)
        if index < text.endIndex { index = text.index(after: index) }
        continue
      }
      if character == "`",
        let end = text[text.index(after: index)...].firstIndex(of: "`")
      {
        index = text.index(after: end)
        continue
      }
      if character == open { depth += 1 }
      if character == close {
        if depth == 0 { return index }
        depth -= 1
      }
      index = text.index(after: index)
    }
    return nil
  }
}

extension URL {
  /// URL.path already decodes percent escapes. A network authority must never
  /// turn into a path on this Mac merely because its scheme is absent.
  var markdownFilePath: String? {
    if isFilenameAndLine { return absoluteString.removingPercentEncoding ?? absoluteString }
    guard scheme == nil || isFileURL, (host ?? "").isEmpty || (isFileURL && host == "localhost"),
      !path.isEmpty
    else { return nil }
    return path
  }

  /// `README.md:120` parses with `README.md` as its scheme. A scheme with a dot followed by
  /// nothing but a line (and column) is a filename at the root of the checkout, not a link.
  var isFilenameAndLine: Bool {
    guard let scheme, scheme.contains("."), host == nil else { return false }
    let rest = absoluteString.dropFirst(scheme.count + 1)
    let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
    return (1...2).contains(parts.count)
      && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
  }
}

/// Local pictures in a message and files viewed by an agent share a bounded
/// bitmap. Keep the source text for Copy and the original URL for opening.
final class LocalImageAttachment: NSTextAttachment {
  private let maxSide: CGFloat
  let copyText: String
  let file: URL
  let opensQuickLook: Bool

  /// `line` is what is recognized; `source` is the line as written, which Copy gives back.
  convenience init?(_ line: String, source: String) {
    guard let link = MarkdownLink(line[...]), link.isImage, link.end == line.endIndex,
      let path = link.url?.markdownFilePath, path.hasPrefix("/")
    else { return nil }
    let file = URL(fileURLWithPath: path, isDirectory: false)
    self.init(file: file, label: String(link.label), markdown: source)
  }

  convenience init?(viewing file: URL) {
    self.init(file: file, label: file.lastPathComponent, markdown: nil)
  }

  private init?(file: URL, label: String, markdown: String?) {
    maxSide = markdown == nil ? 240 : 360
    guard let thumbnail = Self.thumbnail(at: file, maxPixelSize: Int(maxSide * 2)) else {
      return nil
    }
    self.file = file
    copyText = markdown ?? file.path
    opensQuickLook = markdown == nil
    super.init(data: nil, ofType: nil)
    let bitmap = NSImage(cgImage: thumbnail, size: .zero)
    bitmap.accessibilityDescription = label.isEmpty ? file.lastPathComponent : label
    image = bitmap
  }

  required init?(coder: NSCoder) { fatalError() }

  /// A streaming message is rendered again on every flush, so a picture is decoded once per
  /// version of the file and size, not once per render.
  private static let cache = NSCache<NSString, CGImage>()

  private static func thumbnail(at file: URL, maxPixelSize: Int) -> CGImage? {
    // Not `URL.resourceValues`: a URL keeps the values it read, so a deleted or rewritten file
    // would still answer with its old date and hit the cache.
    guard let info = try? FileManager.default.attributesOfItem(atPath: file.path),
      let modified = info[.modificationDate] as? Date, let size = info[.size] as? Int
    else { return nil }
    let key =
      "\(file.path)\u{0}\(modified.timeIntervalSinceReferenceDate)\u{0}\(size)\u{0}\(maxPixelSize)"
      as NSString
    if let cached = cache.object(forKey: key) { return cached }
    guard let image = ImageFile.thumbnail(at: file, maxPixelSize: maxPixelSize) else {
      return nil
    }
    cache.setObject(image, forKey: key)
    return image
  }

  func block(font: NSFont) -> NSAttributedString {
    let block = NSMutableAttributedString(attachment: self)
    let range = NSRange(location: 0, length: block.length)
    block.addAttribute(.link, value: file, range: range)
    if opensQuickLook {
      block.addAttribute(.toolTip, value: "Quick Look “\(file.lastPathComponent)”", range: range)
    }
    block.append(NSAttributedString(string: "\n", attributes: [.font: font]))
    Transcript.applyBlock(
      .init(indent: 0, spacingBefore: 0, spacingAfter: 6, lineHeight: 1), to: block)
    return block
  }

  override func attachmentBounds(
    for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
    textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, position: CGPoint
  ) -> CGRect {
    guard let image else { return .zero }
    let width = Self.availableWidth(
      textContainer, paragraph: attributes[.paragraphStyle] as? NSParagraphStyle,
      proposedLineFragment: lineFrag)
    let scale = min(
      1, min(width, maxSide) / image.size.width, maxSide / image.size.height)
    return CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
  }
}
