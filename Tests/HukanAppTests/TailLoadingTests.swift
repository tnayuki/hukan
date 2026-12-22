import XCTest

@testable import Hukan

/// The transcript loads tail-first: `loadHistoryIfNeeded` renders only the last
/// `historySliceCount` records and parks the rest in `pendingPrefix`, and
/// `loadEarlierIfNeeded` walks that prefix backwards, prepending slice by slice. What these pin
/// is the assembly: however the conversation arrives, the transcript ends up the byte-identical
/// text a whole render produces (ChunkedRenderTests pins the render side of that claim).
final class TailLoadingTests: XCTestCase {
  private static func records(_ count: Int) -> [HistoryRecord] {
    let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
    return (0..<count).map { index in
      HistoryRecord(
        kind: index.isMultiple(of: 2)
          ? .userText("message \(index)") : .assistantText("reply \(index)"),
        // Pauses at every tenth record, so slices cut across separator decisions too.
        stamp: base.addingTimeInterval(
          Double(index) * (index.isMultiple(of: 10) ? Transcript.timeGap + 1 : 1)))
    }
  }

  /// Prepending every slice reassembles the whole render exactly, and in order.
  @MainActor
  func testBackwardLoadsReassembleTheWholeRender() {
    let records = Self.records(AgentSession.historySliceCount * 2 + 57)
    let session = AgentSession(worktreeID: UUID())
    let cut = records.count - AgentSession.historySliceCount
    session.pendingPrefix = Array(records[..<cut])
    session.transcript.setAttributedString(
      Transcript.render(
        Array(records[cut...]),
        previousStamp: records[..<cut].reversed().compactMap(\.stamp).first))

    while session.hasPendingPrefix {
      let loaded = expectation(description: "slice prepended")
      session.onPrepend = { _ in loaded.fulfill() }
      session.loadEarlierIfNeeded()
      wait(for: [loaded], timeout: 5)
    }
    XCTAssertEqual(session.transcript.string, Transcript.render(records).string)
  }

  /// A side session is at work before anyone opens it, so its file already holds the brief the
  /// pane drew when it was sent: opening it must not draw that again, while what a fork inherited
  /// from before its engine came up is still put above.
  @MainActor
  func testOpeningAtWorkLeavesOutWhatTheStreamDrew() throws {
    let session = AgentSession(worktreeID: UUID())
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-tail-\(session.id.uuidString)")
    let directory = ClaudeSessionStore.directory(for: root)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    let began = Date(timeIntervalSinceNow: -60)
    let format = ISO8601DateFormatter()
    func line(_ text: String, _ uuid: String, after parent: String?, at offset: Double) throws
      -> String
    {
      var record: [String: Any] = [
        "type": "user", "uuid": uuid, "message": ["role": "user", "content": text],
        "timestamp": format.string(from: began.addingTimeInterval(offset)),
      ]
      record["parentUuid"] = parent
      return String(
        decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
    }
    let lines = [
      try line("the inherited question", "u1", after: nil, at: -30),
      try line("the brief", "u2", after: "u1", at: 5),
    ]
    try (lines.joined(separator: "\n") + "\n").write(
      to: ClaudeSessionStore.transcriptURL(id: session.id, worktree: root), atomically: true,
      encoding: .utf8)

    session.noteStreamBegan(at: began)
    session.transcript.append(Transcript.userMessage("the brief"))
    let read = expectation(description: "history")
    session.onReload = { read.fulfill() }
    session.loadHistoryIfNeeded(at: root)
    wait(for: [read], timeout: 5)

    let shown = session.transcript.string
    XCTAssertEqual(shown.components(separatedBy: "the brief").count - 1, 1, shown)
    let inherited = try XCTUnwrap(shown.range(of: "the inherited question"))
    let brief = try XCTUnwrap(shown.range(of: "the brief"))
    XCTAssertLessThan(inherited.lowerBound, brief.lowerBound)
  }

  /// A hit-jump needs everything above its offset, so `all: true` drains the prefix in one load.
  @MainActor
  func testLoadAllDrainsThePrefixInOnePass() {
    let records = Self.records(AgentSession.historySliceCount * 3)
    let session = AgentSession(worktreeID: UUID())
    let cut = records.count - AgentSession.historySliceCount
    session.pendingPrefix = Array(records[..<cut])
    session.transcript.setAttributedString(
      Transcript.render(
        Array(records[cut...]),
        previousStamp: records[..<cut].reversed().compactMap(\.stamp).first))

    let loaded = expectation(description: "everything prepended")
    session.onPrepend = { _ in loaded.fulfill() }
    session.loadEarlierIfNeeded(all: true)
    wait(for: [loaded], timeout: 5)
    XCTAssertFalse(session.hasPendingPrefix)
    XCTAssertEqual(session.transcript.string, Transcript.render(records).string)
  }
}
