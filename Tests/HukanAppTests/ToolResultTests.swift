import AppKit
import XCTest

@testable import Hukan

/// What a tool call returned is drawn under its command once the call is opened — its text, the
/// images it carried, and whether the engine flagged it an error — read back off disk or arriving
/// live after the line was drawn.
final class ToolResultTests: XCTestCase {
  private lazy var png: String = {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    return rep.representation(using: .png, properties: [:])!.base64EncodedString()
  }()

  /// A call's record, hung off `parent` — a conversation is read along its `parentUuid` chain.
  private func call(_ id: String, _ name: String, _ input: String, after parent: String? = nil)
    -> String
  {
    let link = parent.map { #","parentUuid":"\#($0)""# } ?? ""
    return
      #"{"type":"assistant","uuid":"a-\#(id)"\#(link),"message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}]}}"#
  }

  /// The record answering call `id` — a user message holding the `tool_result` block `block`.
  private func answer(_ uuid: String, to id: String, _ block: String) -> String {
    #"{"type":"user","uuid":"\#(uuid)","parentUuid":"a-\#(id)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)",\#(block)}]}}"#
  }

  private func attachments(in text: NSAttributedString) -> Int {
    var count = 0
    text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) {
      value, _, _ in
      if value is NSTextAttachment { count += 1 }
    }
    return count
  }

  private func token(in text: NSAttributedString) throws -> ToolCallToken {
    var found: ToolCallToken?
    text.enumerateAttribute(Transcript.toolTokenKey, in: NSRange(location: 0, length: text.length))
    { value, _, stop in
      if let token = value as? ToolCallToken {
        found = token
        stop.pointee = true
      }
    }
    return try XCTUnwrap(found, "the call has no fold")
  }

  func testARestoredCallCarriesWhatItReturned() throws {
    let history = try parse(
      [
        call("t1", "Bash", #"{"command":"git status --short"}"#),
        answer("u1", to: "t1", #""content":" M a.swift""#),
        call("t2", "Read", #"{"file_path":"/tmp/shot.png"}"#, after: "u1"),
        answer(
          "u2", to: "t2",
          #""content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(png)"}}]"#
        ),
        call("t3", "Bash", #"{"command":"false"}"#, after: "u2"),
        answer("u3", to: "t3", #""is_error":true,"content":"Exit code 1""#),
      ].joined(separator: "\n"))
    let results = history.records.map(\.result)
    XCTAssertEqual(results.count, 3, "a result is not a message of its own")
    XCTAssertEqual(results[0]?.text, " M a.swift")
    XCTAssertEqual(results[0]?.isError, false)
    XCTAssertEqual(results[1]?.images.count, 1)
    XCTAssertEqual(results[2]?.isError, true)

    let rendered = Transcript.render(history.records)
    XCTAssertFalse(rendered.string.contains(" M a.swift"), "a folded call shows no result")
    let opened = Transcript.toolCallExpandedRun(try token(in: rendered))
    XCTAssertTrue(opened.string.contains("Result"))
    XCTAssertTrue(opened.string.contains(" M a.swift"))
  }

  func testAnOpenedCallDrawsTheImagesItReturned() {
    let data = Data(base64Encoded: png)!
    let opened = Transcript.toolCallExpandedRun(
      ToolCallToken(
        name: "Read", summary: "shot.png", full: "shot.png",
        result: ToolResult(text: "", images: [data, data])))
    XCTAssertEqual(attachments(in: opened), 2)
  }

  func testAnErrorIsSaidToBeOne() {
    let opened = Transcript.toolCallExpandedRun(
      ToolCallToken(
        name: "Bash", summary: "false", full: "false",
        result: ToolResult(text: "Exit code 1", isError: true)))
    XCTAssertTrue(opened.string.contains("Error\n"))
    XCTAssertFalse(opened.string.contains("Result\n"))
  }

  /// A call drawn live has no result yet, and must fold anyway — otherwise it would have nothing
  /// to open by the time the result arrives, and would read differently once restored.
  func testACallWithAnIDFoldsBeforeItsResultArrives() throws {
    let line = Transcript.toolUse(name: "Bash", input: ["command": "ls"], id: "t1")
    let token = try token(in: line)
    XCTAssertNil(token.result)

    XCTAssertNil(
      Transcript.settingResult(ToolResult(text: "README.md"), toToolUse: "t1", in: line),
      "a folded call shows no result, so there is nothing to draw again")
    XCTAssertEqual(token.result?.text, "README.md")
    XCTAssertTrue(Transcript.toolCallExpandedRun(token).string.contains("README.md"))
    XCTAssertNil(Transcript.settingResult(ToolResult(text: "x"), toToolUse: "t9", in: line))
  }

  /// A call opened while it ran — by a click, or by a find — shows its result once it arrives,
  /// not only after it is folded and opened again.
  func testAnOpenCallIsDrawnAgainWhenItsResultArrives() throws {
    let text = NSMutableAttributedString(string: "above\n")
    let opened = Transcript.toolCallExpandedRun(
      ToolCallToken(name: "Bash", summary: "ls", full: "ls", toolUseID: "t1"))
    text.append(opened)
    text.append(NSAttributedString(string: "below\n"))

    let redraw = try XCTUnwrap(
      Transcript.settingResult(ToolResult(text: "README.md"), toToolUse: "t1", in: text))
    XCTAssertEqual(redraw.range, NSRange(location: 6, length: opened.length))
    XCTAssertTrue(redraw.run.string.contains("README.md"))
  }

  /// A subagent's transcript ends in the report its call returned; drawing the result too would
  /// say it twice. An error is not that report, so it shows.
  func testASubagentsReportIsNotRepeated() {
    let opened = Transcript.toolCallExpandedRun(
      ToolCallToken(
        name: "Agent", summary: "look", full: "look",
        subagent: { Transcript.markdown("Found it in Rail.swift.\n") },
        result: ToolResult(text: "Found it in Rail.swift.")))
    XCTAssertEqual(opened.string.components(separatedBy: "Found it in Rail.swift.").count, 2)

    let failed = Transcript.toolCallExpandedRun(
      ToolCallToken(
        name: "Agent", summary: "look", full: "look",
        subagent: { Transcript.markdown("Looking.\n") },
        result: ToolResult(text: "API Error: overloaded", isError: true)))
    XCTAssertTrue(failed.string.contains("Looking."))
    XCTAssertTrue(failed.string.contains("API Error: overloaded"))
  }

  /// The rail's scan reads what an opened call shows, so a result is found like the command is.
  func testTheRailsScanReadsResults() throws {
    let history = try parse(
      [
        call("t1", "Bash", #"{"command":"git log -1"}"#),
        answer("u1", to: "t1", #""content":"Ship 4.3.0""#),
      ].joined(separator: "\n"))
    XCTAssertTrue(SessionRailViewController.gateText(history.records).contains("ship 4.3.0"))
  }

  private func parse(_ jsonl: String) throws -> ClaudeSessionStore.History {
    let id = UUID()
    let worktree = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-result-\(id.uuidString)")
    let directory = ClaudeSessionStore.directory(for: worktree)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = ClaudeSessionStore.transcriptURL(id: id, worktree: worktree)
    try jsonl.write(to: url, atomically: true, encoding: .utf8)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return try XCTUnwrap(ClaudeSessionStore.history(id: id, worktree: worktree))
  }
}
