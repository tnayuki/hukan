import AppKit
import XCTest

@testable import Hukan

/// A bare URL in the transcript is a link. The rule has to stay narrow in both directions: every
/// address an agent actually writes has to be caught, and nothing that merely looks like one —
/// inside a code span, inside a fenced block, a filename with a dot — may turn blue.
final class AutolinkTests: XCTestCase {
  /// The links in a rendered string, as (text, URL) pairs in order.
  private func links(_ rendered: NSAttributedString) -> [(String, URL)] {
    var found: [(String, URL)] = []
    rendered.enumerateAttribute(
      .link, in: NSRange(location: 0, length: rendered.length), options: []
    ) { value, range, _ in
      guard let url = value as? URL else { return }
      found.append((rendered.attributedSubstring(from: range).string, url))
    }
    return found
  }

  func testABareURLBecomesALink() {
    // The shape that made this worth doing: what `gh pr create` answers with.
    let found = links(
      Transcript.markdown("Opened the PR: https://github.com/tnayuki/hukan/pull/12\n"))
    XCTAssertEqual(found.count, 1)
    XCTAssertEqual(found.first?.0, "https://github.com/tnayuki/hukan/pull/12")
    XCTAssertEqual(
      found.first?.1, URL(string: "https://github.com/tnayuki/hukan/pull/12"))
  }

  func testTrailingPunctuationStaysInTheSentence() {
    for (line, want) in [
      ("See https://example.com/a.", "https://example.com/a"),
      ("See (https://example.com/a)", "https://example.com/a"),
      ("見てね → https://example.com/a。", "https://example.com/a"),
      ("https://example.com/a_(b) and more", "https://example.com/a_(b)"),
    ] {
      let found = links(Transcript.markdown(line + "\n"))
      XCTAssertEqual(found.first?.0, want, "in: \(line)")
    }
  }

  func testABareFileURLBecomesALink() {
    let found = links(Transcript.markdown("Saved to file:///tmp/my_shot_(2).png.\n"))
    XCTAssertEqual(found.map { $0.0 }, ["file:///tmp/my_shot_(2).png"])
    XCTAssertEqual(found.first?.1.markdownFilePath, "/tmp/my_shot_(2).png")
    // Another machine's file, and one quoted as code, are not followed.
    XCTAssertTrue(links(Transcript.markdown("file://server/a.png `file:///tmp/a.png`\n")).isEmpty)
  }

  func testAngleBracketsAroundADestinationAreNotPartOfIt() {
    for (target, path) in [
      ("</tmp/Application Support/a.mp4>", "/tmp/Application Support/a.mp4"),
      ("</tmp/a b (1.png>", "/tmp/a b (1.png"),
      ("<file:///tmp/Application%20Support/a.mp4>", "/tmp/Application Support/a.mp4"),
      ("</tmp/a b.swift:12>", "/tmp/a b.swift:12"),
    ] {
      let rendered = Transcript.markdown("See [it](\(target)), done.")
      XCTAssertEqual(rendered.string, "See it, done.\n")
      XCTAssertEqual(links(rendered).map { $0.1.markdownFilePath }, [path], "in: \(target)")
    }
  }

  func testAnUnclosedAngleBracketLeavesTheNextLinkAlone() {
    let rendered = Transcript.markdown("[a](<draft) and [b](</tmp/a file>)")
    XCTAssertEqual(rendered.string, "a and b\n")
    XCTAssertEqual(links(rendered).last?.1.markdownFilePath, "/tmp/a file")
  }

  func testMarkdownLinksAreUntouched() {
    let found = links(Transcript.markdown("A [link](https://example.com) here\n"))
    XCTAssertEqual(found.count, 1)
    XCTAssertEqual(found.first?.0, "link", "the label stays the text, not the URL")
    XCTAssertEqual(found.first?.1, URL(string: "https://example.com"))
  }

  func testMarkdownImagesFallBackToReadableLinksWithoutFetchingThem() {
    let web = "https://example.com/a_(b).png"
    let rendered = Transcript.markdown("![プレビュー](\(web))\n![](folder/shot.png)\n")
    XCTAssertEqual(rendered.string, "プレビュー\nshot.png\n")
    XCTAssertEqual(links(rendered).map { $0.1.absoluteString }, [web, "folder/shot.png"])
    XCTAssertNil(rendered.attribute(.attachment, at: 0, effectiveRange: nil))
    XCTAssertEqual(Transcript.markdown("![Gone](/missing/shot.png)").string, "Gone\n")
    XCTAssertEqual(Transcript.markdown("![Incomplete](").string, "![Incomplete](\n")
    XCTAssertNil(URL(string: "//example.com/image.png")?.markdownFilePath)
    XCTAssertNil(URL(string: "file://example.com/image.png")?.markdownFilePath)
    XCTAssertNil(URL(string: web)?.markdownFilePath)
  }

  func testInlineImageAndFileNameLabelsStayClickable() {
    let rendered = Transcript.markdown(
      "See ![Card [2]](/tmp/card_(2).png) or [`Model.swift`](Sources/Model.swift#L3).")
    XCTAssertEqual(rendered.string, "See Card [2] or Model.swift.\n")
    XCTAssertEqual(links(rendered).map { $0.0 }, ["Card [2]", "Model.swift"])
    XCTAssertEqual(links(rendered).map { $0.1.path }, ["/tmp/card_(2).png", "Sources/Model.swift"])
  }

  /// A badge wrapped in a link goes where the outer link goes.
  func testAnImageInsideALinkKeepsTheOuterDestination() {
    let rendered = Transcript.markdown("[![Build](badge.png)](https://example.com/build)")
    XCTAssertEqual(rendered.string, "Build\n")
    XCTAssertEqual(links(rendered).map { $0.1.absoluteString }, ["https://example.com/build"])
  }

  /// An escaped bracket or one inside code is part of the label, not its end.
  func testLiteralBracketsInALabelDoNotCloseIt() {
    let escaped = Transcript.markdown("[a \\] b](notes.md)")
    XCTAssertEqual(links(escaped).map { $0.1.absoluteString }, ["notes.md"])
    let code = Transcript.markdown("[`a]`](notes.md)")
    XCTAssertEqual(code.string, "a]\n")
    XCTAssertEqual(links(code).map { $0.1.absoluteString }, ["notes.md"])
  }

  func testAFilenameAndLineIsNotAScheme() {
    XCTAssertEqual(URL(string: "README.md:120")?.markdownFilePath, "README.md:120")
    XCTAssertEqual(URL(string: "README.md:12:3")?.markdownFilePath, "README.md:12:3")
    XCTAssertNil(URL(string: "mailto:a@example.com")?.markdownFilePath)
    XCTAssertNil(URL(string: "x-man.page:ls")?.markdownFilePath)
  }

  func testQuotedImageSyntaxStaysLiteral() {
    let syntax = "![preview](/tmp/a.png)"
    for text in ["`\(syntax)`", "```\n\(syntax)\n```"] {
      let rendered = Transcript.markdown(text)
      XCTAssertTrue(rendered.string.contains(syntax))
      XCTAssertTrue(links(rendered).isEmpty)
    }
  }

  /// Code is quoted, not followed. A URL in a snippet is text being discussed.
  func testCodeIsNotLinked() {
    XCTAssertTrue(links(Transcript.markdown("Run `curl https://example.com/a` now\n")).isEmpty)
    XCTAssertTrue(
      links(Transcript.markdown("```\ncurl https://example.com/a\n```\n")).isEmpty)
  }

  /// No `www.`-style guessing: a filename with a dot is the thing that would start being caught,
  /// and the transcript is full of them.
  func testOnlyAnExplicitSchemeCounts() {
    XCTAssertTrue(links(Transcript.markdown("edited Model.swift and www.example.com\n")).isEmpty)
  }

  /// The fold link and a real link share one attribute, so the delegate's first job is telling
  /// them apart: a fold toggles and never leaves the transcript, a real URL goes to whoever asked
  /// for it, and with nobody asking it falls through to AppKit and the default browser.
  func testTheClickDelegateSendsRealLinksOutAndFoldsFolds() {
    let (_, textView) = makeReadingView()
    textView.setContent(Transcript.markdown("Opened https://example.com/pr/1\n"))
    var opened: [URL] = []
    textView.onOpenURL = { url in
      opened.append(url)
      return true
    }

    XCTAssertTrue(textView.follow(URL(string: "https://example.com/pr/1")!, at: 7, event: nil))
    XCTAssertEqual(opened, [URL(string: "https://example.com/pr/1")!])

    // The fold link is not a hyperlink and must never reach the desk.
    _ = textView.follow(Transcript.toolCallLinkURL, at: 0, event: nil)
    XCTAssertEqual(opened.count, 1, "the fold link stayed in the transcript")
  }

  /// A right-click on a link offers what its click and ⌘-click do, and its address; Open Link takes
  /// the click's road. Off the link with nothing selected there is no menu at all.
  func testARightClickOnALinkOffersIt() throws {
    _ = NSApplication.shared
    let (scrollView, textView) = makeReadingView()
    scrollView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    textView.setContent(Transcript.markdown("Opened https://example.com/pr/1\n"))
    var opened: [URL] = []
    textView.onOpenURL = { url in
      opened.append(url)
      return true
    }
    let rect = try XCTUnwrap(textView.rects(for: NSRange(location: 10, length: 1)).first)
    let menu = try XCTUnwrap(textView.menu(at: CGPoint(x: rect.midX, y: rect.midY)))
    XCTAssertEqual(
      menu.items.map(\.title), ["Open Link", "Open Link in Default Browser", "Copy Link"])

    textView.openLink(menu.items[0])
    XCTAssertEqual(opened, [URL(string: "https://example.com/pr/1")!])

    let word = try XCTUnwrap(textView.rects(for: NSRange(location: 1, length: 1)).first)
    XCTAssertNil(textView.menu(at: CGPoint(x: word.midX, y: word.midY)))
  }

  /// A URL inside code is quoted, so it is never coloured and a click does not follow it — but a
  /// right-click offers it as a link, in a code span and in a fenced block alike, cut where the
  /// prose's autolink would cut it.
  func testARightClickOnAURLInCodeOffersItAsALink() throws {
    _ = NSApplication.shared
    let (scrollView, textView) = makeReadingView()
    scrollView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    textView.setContent(
      Transcript.markdown(
        "See `https://github.com/o/r/pull/42.` now\n\n```\ncurl https://example.com/a?b=c_d&e=1\n```\n"
      ))
    var opened: [URL] = []
    textView.onOpenURL = { url in
      opened.append(url)
      return true
    }
    let text = textView.string as NSString
    func menu(on needle: String) throws -> NSMenu {
      let at = text.range(of: needle).location
      XCTAssertNotEqual(at, NSNotFound, needle)
      let rect = try XCTUnwrap(textView.rects(for: NSRange(location: at, length: 1)).first)
      return try XCTUnwrap(textView.menu(at: CGPoint(x: rect.midX, y: rect.midY)), needle)
    }

    let span = try menu(on: "pull")
    XCTAssertEqual(
      span.items.map(\.title), ["Open Link", "Open Link in Default Browser", "Copy Link"])
    textView.openLink(span.items[0])
    XCTAssertEqual(try menu(on: "https://github").items.first?.title, "Open Link", "on the scheme")
    let fenced = try menu(on: "b=c")
    textView.openLink(fenced.items[0])
    XCTAssertEqual(
      opened,
      [
        URL(string: "https://github.com/o/r/pull/42")!,
        URL(string: "https://example.com/a?b=c_d&e=1")!,
      ])

    // The word beside it is still nothing.
    let word = try XCTUnwrap(
      textView.rects(for: NSRange(location: text.range(of: "curl").location, length: 1)).first)
    XCTAssertNil(textView.menu(at: CGPoint(x: word.midX, y: word.midY)))
  }

  /// The fold link and a real link share the `.link` attribute — the delegate tells them apart by
  /// value — so a plan whose text contains a URL must keep both working.
  func testAnOpenedPlanKeepsBothKindsOfLink() {
    let run = Transcript.toolCallExpandedRun(
      ToolCallToken(
        name: "ExitPlanMode", summary: "", full: "Read https://example.com/spec first",
        rendersMarkdown: true))
    let all = links(run)
    XCTAssertTrue(all.contains { $0.1 == Transcript.toolCallLinkURL }, "the fold header survives")
    XCTAssertTrue(
      all.contains { $0.1 == URL(string: "https://example.com/spec") }, "and so does the URL")
  }
}
