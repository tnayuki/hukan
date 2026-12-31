import AppKit
import XCTest

@testable import Hukan

/// A path named in the transcript opens from the right-click menu. Nothing is coloured for it
/// ahead of time, so what has to hold is the narrow answer at the click: the token the double-click
/// would select, resolved against the checkout the conversation stands in, and only when the disk
/// has a file there.
final class TranscriptPathTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-transcript-path-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("Sources/Hukan"), withIntermediateDirectories: true)
    try "let a = 1\n".write(
      to: root.appendingPathComponent("Sources/Hukan/Model.swift"), atomically: true,
      encoding: .utf8)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  private var model: URL {
    root.appendingPathComponent("Sources/Hukan/Model.swift").standardizedFileURL
  }

  func testARelativePathIsTheCheckoutsAndAbsoluteIsItself() {
    XCTAssertEqual(TranscriptPath.file(named: "Sources/Hukan/Model.swift", relativeTo: root), model)
    XCTAssertEqual(TranscriptPath.file(named: model.path, relativeTo: nil), model)
    XCTAssertNil(
      TranscriptPath.file(named: "Sources/Hukan/Model.swift", relativeTo: nil),
      "a relative path with no checkout to be relative to names nothing")
  }

  /// The double-click takes the line with the file; the tab cannot be opened at a line, so the
  /// line is dropped rather than making the path unresolvable.
  func testTheLineAnAgentHandsWithAFileIsDropped() {
    XCTAssertEqual(
      TranscriptPath.file(named: "Sources/Hukan/Model.swift:120", relativeTo: root), model)
  }

  func testWhatIsNotAFileOnDiskNamesNothing() {
    XCTAssertNil(TranscriptPath.file(named: "Sources/Hukan/Gone.swift", relativeTo: root))
    XCTAssertNil(TranscriptPath.file(named: "https://example.com/a", relativeTo: root))
    XCTAssertNil(TranscriptPath.file(named: "maximumSpan", relativeTo: root))
  }

  @MainActor
  func testMarkdownImagePreviewsAndOpensTheOriginalFile() throws {
    let original = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("Snapshots/links.png")
    let file = root.appendingPathComponent("許可カード (2).png")
    try FileManager.default.copyItem(at: original, to: file)
    let source = "![許可カードのプレビュー](\(file.path))"
    let content = Transcript.markdown(source)
    let image = try XCTUnwrap(
      content.attribute(.attachment, at: 0, effectiveRange: nil) as? LocalImageAttachment)
    XCTAssertEqual(image.image?.accessibilityDescription, "許可カードのプレビュー")
    XCTAssertFalse(content.string.contains("!"))
    let url = try XCTUnwrap(content.attribute(.link, at: 0, effectiveRange: nil) as? URL)
    XCTAssertTrue(url.isFileURL)
    XCTAssertEqual(url.path, file.path)
    let encoded = Transcript.markdown("![](\(file.absoluteString))")
    let thumbnail = try XCTUnwrap(
      encoded.attribute(.attachment, at: 0, effectiveRange: nil) as? LocalImageAttachment)
    XCTAssertEqual(thumbnail.file, file)
    XCTAssertEqual(thumbnail.image?.accessibilityDescription, file.lastPathComponent)

    let (scroll, view) = makeReadingView()
    scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
    view.frame = scroll.frame
    view.resolvePath = { [root] in TranscriptPath.file(named: $0, relativeTo: root) }
    view.setContent(content)
    let rect = try XCTUnwrap(view.rects(for: NSRange(location: 0, length: 1)).first)
    XCTAssertGreaterThan(rect.width, 100)
    XCTAssertLessThanOrEqual(rect.width, 300)
    let menu = try XCTUnwrap(view.menu(at: CGPoint(x: rect.midX, y: rect.midY)))
    XCTAssertEqual(menu.items.first?.title, "Open “許可カード (2).png”")
    XCTAssertTrue(menu.items.contains { $0.title == "Quick Look" })
    XCTAssertFalse(menu.items.contains { $0.title.contains("Browser") })
    var opened: [URL] = []
    view.onOpenFile = { opened.append($0) }
    view.onOpenURL = { _ in
      XCTFail("The desk owns a file click")
      return false
    }
    XCTAssertTrue(view.follow(url, at: 0, event: nil))
    view.openFile(menu.items[0])
    XCTAssertEqual(opened, [file.standardizedFileURL, file.standardizedFileURL])
    view.setSelectedRange(NSRange(location: 0, length: 1))
    XCTAssertEqual(view.selectedText(), source)

    // In a Markdown file, the leading slash means the checkout root.
    let document = Transcript.markdown(source, document: true)
    XCTAssertNil(document.attribute(.attachment, at: 0, effectiveRange: nil))
    XCTAssertEqual(document.string, "許可カードのプレビュー\n")
  }

  @MainActor
  func testCodexImageViewShowsOnePreviewInTheLiveAndRestoredTranscript() throws {
    let original = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("Snapshots/links.png")
    let file = root.appendingPathComponent("画像 #1 (100%).png")
    try FileManager.default.copyItem(at: original, to: file)
    let item = ["id": "i1", "type": "imageView", "path": file.path]
    let session = AgentSession(worktreeID: UUID(), engine: .codex)
    session.applyCodex("turn/started", ["turnId": "turn1"])
    session.applyCodex("item/completed", ["item": item])
    let history = CodexHistory.snapshot(turns: [
      ["id": "turn1", "status": "completed", "items": [item]]
    ])
    XCTAssertNil(history.lastAnswer)
    for text in [session.transcript, Transcript.render(history.records)] {
      XCTAssertTrue(text.string.contains("View image"))
      XCTAssertEqual(text.string.filter { $0 == "\u{fffc}" }.count, 1)
      let offset = (text.string as NSString).range(of: "\u{fffc}").location
      guard offset != NSNotFound else { return }
      let (scroll, view) = makeReadingView()
      scroll.frame = NSRect(x: 0, y: 0, width: 280, height: 400)
      view.frame = scroll.frame
      view.resolvePath = { [root] in TranscriptPath.file(named: $0, relativeTo: root) }
      view.setContent(text)
      let image = try XCTUnwrap(view.attribute(.attachment, at: offset) as? LocalImageAttachment)
      XCTAssertTrue(image.opensQuickLook)
      XCTAssertEqual(image.file, file)
      XCTAssertEqual(view.attribute(.link, at: offset) as? URL, file)
      let range = NSRange(location: offset, length: 1)
      let rect = try XCTUnwrap(view.rects(for: range).first)
      XCTAssertGreaterThan(rect.width, 0)
      XCTAssertLessThanOrEqual(rect.width, 240)
      let menu = try XCTUnwrap(view.menu(at: CGPoint(x: rect.midX, y: rect.midY)))
      XCTAssertEqual(menu.items.first?.title, "Open “\(file.lastPathComponent)”")
      XCTAssertTrue(menu.items.contains { $0.title == "Quick Look" })
      var opened: URL?
      view.onOpenFile = { opened = $0 }
      view.openFile(menu.items[0])
      XCTAssertEqual(opened, file.standardizedFileURL)
      view.setSelectedRange(range)
      XCTAssertEqual(view.selectedText(), file.path)
    }
    try FileManager.default.removeItem(at: file)
    let missing = Transcript.render(history.records).string
    XCTAssertTrue(missing.contains("View image"))
    XCTAssertFalse(missing.contains("\u{fffc}"))
  }

  func testOnlyNativeImageViewsMayPreviewALocalFile() throws {
    for path in ["relative.png", "//server/share/img.png", "https://example.com/pic.png"] {
      let item = ["type": "imageView", "path": path]
      let record = try XCTUnwrap(CodexHistory.record(item))
      XCTAssertNil(record.viewedImage)
    }
    let tool = try XCTUnwrap(
      CodexHistory.record([
        "type": "dynamicToolCall", "tool": "View image", "arguments": ["path": model.path],
      ]))
    XCTAssertNil(tool.viewedImage)
  }

  @MainActor
  func testAnUnreadablePictureLeavesALabelAndADeletedFileStaysClosed() throws {
    let file = root.appendingPathComponent("失敗 #100%20.png")
    try Data("invalid".utf8).write(to: file)
    let content = Transcript.markdown("![image](\(file.absoluteString))")
    XCTAssertEqual(content.string, "image\n")
    let link = try XCTUnwrap(content.attribute(.link, at: 0, effectiveRange: nil) as? URL)
    XCTAssertEqual(link.markdownFilePath, file.path)
    try FileManager.default.removeItem(at: file)
    let (_, view) = makeReadingView()
    view.resolvePath = { [root] in TranscriptPath.file(named: $0, relativeTo: root) }
    view.onOpenURL = { _ in
      XCTFail("No file to hand off")
      return false
    }
    view.onOpenFile = { _ in XCTFail("No file to open") }
    XCTAssertFalse(view.follow(link, at: 0, event: nil))
  }

  @MainActor
  func testDocumentPreviewReceivesItsOwnPaths() throws {
    let (_, view) = makeReadingView()
    var links: [URL] = []
    view.onOpenURL = {
      links.append($0)
      return true
    }
    for target in ["../intro.md", "/README.md", "#heading"] {
      let url = try XCTUnwrap(URL(string: target))
      XCTAssertTrue(view.follow(url, at: 0, event: nil))
      XCTAssertEqual(links.last, url)
    }
  }

  @MainActor
  func testExplicitMarkdownFileLinksUseTheConversationCheckout() throws {
    let (_, view) = makeReadingView()
    var opened: [URL] = []
    var external: [URL] = []
    view.resolvePath = { [root] in TranscriptPath.file(named: $0, relativeTo: root) }
    view.onOpenFile = { opened.append($0) }
    view.onOpenURL = {
      external.append($0)
      return true
    }
    try "# r\n".write(
      to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    let readme = try XCTUnwrap(URL(string: "README.md:1"))
    XCTAssertTrue(view.follow(readme, at: 0, event: nil))
    XCTAssertEqual(opened.popLast(), root.appendingPathComponent("README.md").standardizedFileURL)
    for destination in [model.path, model.absoluteString, "Sources/Hukan/Model.swift#L1"] {
      let text = Transcript.markdown("[実装](\(destination))")
      let url = try XCTUnwrap(text.attribute(.link, at: 0, effectiveRange: nil) as? URL)
      XCTAssertTrue(view.follow(url, at: 0, event: nil))
      XCTAssertEqual(opened.last, model)
    }
    XCTAssertEqual(opened.count, 3)
    let spaced = root.appendingPathComponent("Application Support.txt").standardizedFileURL
    try "x\n".write(to: spaced, atomically: true, encoding: .utf8)
    for source in ["[x](<\(spaced.path)>)", spaced.absoluteString] {
      let text = Transcript.markdown(source)
      let url = try XCTUnwrap(text.attribute(.link, at: 0, effectiveRange: nil) as? URL)
      XCTAssertTrue(view.follow(url, at: 0, event: nil))
      XCTAssertEqual(opened.popLast(), spaced)
    }
    let missing = try XCTUnwrap(URL(string: "missing.png"))
    XCTAssertFalse(view.follow(missing, at: 0, event: nil))
    XCTAssertTrue(external.isEmpty)
    XCTAssertEqual(opened.count, 3)
    let command = try XCTUnwrap(
      NSEvent.mouseEvent(
        with: .leftMouseDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    XCTAssertTrue(view.follow(try XCTUnwrap(URL(string: model.path)), at: 0, event: command))
    XCTAssertEqual(external, [model])
  }

  /// A directory is answered as one, so the menu can offer it to the Finder and nothing else.
  @MainActor
  func testADirectoryOffersOnlyTheFinder() throws {
    let directory = try XCTUnwrap(TranscriptPath.file(named: "Sources/Hukan", relativeTo: root))
    XCTAssertTrue(directory.hasDirectoryPath)
    XCTAssertEqual(
      directory.path, root.appendingPathComponent("Sources/Hukan").standardizedFileURL.path)

    _ = NSApplication.shared
    let (scrollView, textView) = makeReadingView()
    scrollView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.setContent(Transcript.markdown("Look in `Sources/Hukan` first\n"))
    textView.resolvePath = { [root] in TranscriptPath.file(named: $0, relativeTo: root) }
    let text = textView.string as NSString
    let at = text.range(of: "Hukan").location
    let rect = try XCTUnwrap(textView.rects(for: NSRange(location: at, length: 1)).first)
    let menu = try XCTUnwrap(textView.menu(at: CGPoint(x: rect.midX, y: rect.midY)))
    XCTAssertEqual(menu.items.map(\.title), ["Open “Hukan” in Finder"])
  }

  /// A file the editor would only say it cannot read is not offered to it: Open With, whose first
  /// row is the default application, is the way to open it, and the rest stays.
  @MainActor
  func testAFileTheEditorCannotShowIsNotOfferedToIt() throws {
    try Data([0x50, 0x4B, 0x03, 0x04, 0xFF, 0xFE, 0x00, 0x80]).write(
      to: root.appendingPathComponent("archive.zip"))
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appendingPathComponent("shot.png"))
    let archive = root.appendingPathComponent("archive.zip")
    XCTAssertFalse(FileContentViewController.shows(fileAt: archive))
    XCTAssertTrue(FileContentViewController.shows(fileAt: model))
    XCTAssertTrue(
      FileContentViewController.shows(fileAt: root.appendingPathComponent("shot.png")),
      "an image is taken at its extension")

    _ = NSApplication.shared
    let (scrollView, textView) = makeReadingView()
    scrollView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.setContent(Transcript.markdown("Wrote `archive.zip` just now\n"))
    textView.resolvePath = { [root] in TranscriptPath.file(named: $0, relativeTo: root) }
    textView.opensFile = { FileContentViewController.shows(fileAt: $0) }
    let text = textView.string as NSString
    let at = text.range(of: "archive").location
    let rect = try XCTUnwrap(textView.rects(for: NSRange(location: at, length: 1)).first)
    let menu = try XCTUnwrap(textView.menu(at: CGPoint(x: rect.midX, y: rect.midY)))
    XCTAssertEqual(
      menu.items.map(\.title).filter { $0 != "Open With" }, ["Quick Look", "Reveal in Finder"])
  }

  /// The menu is offered on the token a double-click would select — here inside a code span,
  /// which is where an agent puts nearly every path — and Open hands the file to the owner.
  @MainActor
  func testARightClickOnAPathOffersToOpenIt() throws {
    _ = NSApplication.shared
    let (scrollView, textView) = makeReadingView()
    scrollView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.setContent(Transcript.markdown("Edited `Sources/Hukan/Model.swift:12` just now\n"))
    textView.resolvePath = { [root] in TranscriptPath.file(named: $0, relativeTo: root) }
    var opened: [URL] = []
    textView.onOpenFile = { opened.append($0) }

    let text = textView.string as NSString
    let at = text.range(of: "Model").location
    let rect = try XCTUnwrap(textView.rects(for: NSRange(location: at, length: 1)).first)
    let menu = try XCTUnwrap(textView.menu(at: CGPoint(x: rect.midX, y: rect.midY)))
    XCTAssertEqual(menu.items.first?.title, "Open “Model.swift”")
    // Open With is there only when some application claims a `.swift`, which is the machine's.
    XCTAssertEqual(
      menu.items.map(\.title).filter { $0 != "Open With" },
      ["Open “Model.swift”", "Quick Look", "Reveal in Finder"])
    textView.openFile(menu.items[0])
    XCTAssertEqual(opened, [model])

    // A word that names no file offers nothing, as before.
    let word = try XCTUnwrap(
      textView.rects(for: NSRange(location: text.range(of: "Edited").location, length: 1)).first)
    XCTAssertNil(textView.menu(at: CGPoint(x: word.midX, y: word.midY)))
  }
}
