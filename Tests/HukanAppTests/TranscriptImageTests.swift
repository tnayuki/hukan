import AppKit
import XCTest

@testable import Hukan

/// An image a person sent is drawn wherever the message is: sent from the composer, read back off
/// disk, or typed in the desktop app or on a phone. The jsonl keeps the image itself, so a restored
/// transcript must not lose what the live one showed.
final class TranscriptImageTests: XCTestCase {
  /// A small PNG, base64 — the shape the engine files a pasted image in.
  private lazy var png: String = {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    return rep.representation(using: .png, properties: [:])!.base64EncodedString()
  }()

  private func imageBlock() -> String {
    #"{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(png)"}}"#
  }

  private func attachments(in text: NSAttributedString) -> [NSTextAttachment] {
    var found: [NSTextAttachment] = []
    text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) {
      value, _, _ in
      if let attachment = value as? NSTextAttachment { found.append(attachment) }
    }
    return found
  }

  func testARestoredMessageKeepsItsImages() throws {
    let history = try parse(
      """
      {"type":"user","uuid":"u1","message":{"role":"user","content":[{"type":"text","text":"これ見て"},\(imageBlock()),\(imageBlock())]}}
      """)
    let record = try XCTUnwrap(history.records.first)
    guard case .userText(let text) = record.kind else { return XCTFail("not a user message") }
    XCTAssertEqual(text, "これ見て")
    XCTAssertEqual(record.images.count, 2)
    XCTAssertEqual(attachments(in: Transcript.render(history.records)).count, 2)
  }

  /// A message that was only a screenshot is a message: the answer below it answers it.
  func testAnImageOnlyMessageIsStillAMessage() throws {
    let history = try parse(
      """
      {"type":"user","uuid":"u1","message":{"role":"user","content":[\(imageBlock())]}}
      {"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"見えた"}]}}
      """)
    let record = try XCTUnwrap(history.records.first)
    guard case .userText(let text) = record.kind else { return XCTFail("the image was dropped") }
    XCTAssertEqual(text, "")
    XCTAssertEqual(record.images.count, 1)
    XCTAssertEqual(attachments(in: Transcript.render(history.records)).count, 1)
  }

  /// An image inside a tool's result is the tool's output, which the transcript leaves out.
  func testAToolResultsImageIsNotAMessage() throws {
    let history = try parse(
      """
      {"type":"user","uuid":"u1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":[\(imageBlock())]}]}}
      """)
    XCTAssertTrue(history.records.isEmpty)
  }

  /// One typed elsewhere reaches hukan live in the same shape the jsonl keeps.
  func testAPromptFromElsewhereCarriesItsImages() throws {
    let block: [String: Any] = [
      "type": "image", "source": ["type": "base64", "media_type": "image/png", "data": png],
    ]
    let prompt = try XCTUnwrap(
      AgentSession.prompt(["message": ["content": [block]]]),
      "an image on its own is something someone sent")
    XCTAssertEqual(prompt.text, "")
    XCTAssertEqual(prompt.images.count, 1)
    XCTAssertNotNil(NSImage(data: prompt.images[0]))
  }

  private func parse(_ jsonl: String) throws -> ClaudeSessionStore.History {
    let id = UUID()
    let worktree = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-image-\(id.uuidString)")
    let directory = ClaudeSessionStore.directory(for: worktree)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = ClaudeSessionStore.transcriptURL(id: id, worktree: worktree)
    try jsonl.write(to: url, atomically: true, encoding: .utf8)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return try XCTUnwrap(ClaudeSessionStore.history(id: id, worktree: worktree))
  }
}
