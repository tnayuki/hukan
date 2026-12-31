import Foundation

/// Claude Code's own archive mark: `<session>/archived.json`, beside the transcript, as the Agent
/// SDK's `archiveSession` writes it and `listSessions` reads it. The transcript is not touched.
extension ClaudeSessionStore {
  private struct ArchiveRecord: Codable {
    let archived: Bool
    let at: String
    var by: String?
  }

  /// The SDK reads no larger a record, and looks for a later prompt no further into the transcript
  /// than this from either end. The same bounds here, so that the two agree on what is archived.
  private static let archiveRecordLimit = 4096
  private static let archiveScanLength = 64 * 1024

  static func archiveURL(id: UUID, worktree: URL) -> URL {
    directory(for: worktree).appendingPathComponent(name(id))
      .appendingPathComponent("archived.json")
  }

  /// Whether the session is archived, or nil if nobody has ever said. A mark older than the last
  /// prompt is answered false: a prompt is the archiving decided the other way.
  static func isArchived(id: UUID, worktree: URL) -> Bool? {
    guard let file = try? FileHandle(forReadingFrom: archiveURL(id: id, worktree: worktree))
    else { return nil }
    defer { try? file.close() }
    guard let data = try? file.read(upToCount: archiveRecordLimit + 1),
      data.count <= archiveRecordLimit,
      let record = try? JSONDecoder().decode(ArchiveRecord.self, from: data),
      let at = archiveDate(record.at)
    else { return nil }
    guard record.archived else { return false }
    return !hasPrompt(after: at, in: transcriptURL(id: id, worktree: worktree))
  }

  /// Record the decision, and say whether the store holds it now. A conversation with no
  /// transcript yet has nothing to put a mark beside, so only "not archived" is true of it.
  /// `restamp` writes a mark that already says so again, dated now: for an engine that wrote on
  /// after it, on the way out.
  static func setArchived(
    _ archived: Bool, id: UUID, worktree: URL, restamp: Bool = false
  ) -> Bool {
    let url = archiveURL(id: id, worktree: worktree)
    if !restamp {
      let filed = isArchived(id: id, worktree: worktree)
      if filed == archived { return true }
      // No mark says "not archived" as well as one does; a mark that cannot be read says nothing.
      if filed == nil, !archived, !FileManager.default.fileExists(atPath: url.path) { return true }
    }
    guard isResumable(id: id, worktree: worktree) else { return false }
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let record = ArchiveRecord(
        archived: archived, at: archiveStamp.string(from: Date()), by: "hukan")
      try JSONEncoder().encode(record).write(to: url, options: .atomic)
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: url.path)
      return true
    } catch {
      NSLog("hukan: could not record the archive at %@: %@", url.path, "\(error)")
      return false
    }
  }

  /// The mark of a conversation that is gone, and its directory if that held nothing else.
  static func removeArchiveMark(id: UUID, worktree: URL) {
    let url = archiveURL(id: id, worktree: worktree)
    guard (try? FileManager.default.removeItem(at: url)) != nil else { return }
    rmdir(url.deletingLastPathComponent().path)
  }

  /// A file last written before the mark holds nothing later than it, which is nearly every
  /// archived session, so the scan is for the few that were written to since.
  private static func hasPrompt(after date: Date, in transcript: URL) -> Bool {
    guard let file = try? FileHandle(forReadingFrom: transcript) else { return false }
    defer { try? file.close() }
    var status = stat()
    guard fstat(file.fileDescriptor, &status) == 0 else { return false }
    let modified =
      Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000
    guard modified > date.timeIntervalSince1970 else { return false }
    let size = Int(status.st_size)
    var parts: [Data] = []
    if size > archiveScanLength {
      try? file.seek(toOffset: UInt64(size - archiveScanLength))
      if let tail = try? file.read(upToCount: archiveScanLength) { parts.append(tail) }
      try? file.seek(toOffset: 0)
    }
    if let head = try? file.read(upToCount: archiveScanLength) { parts.append(head) }
    return parts.contains { part in
      part.split(separator: 0x0a).contains { line in
        promptDate(in: line).map { $0 > date } == true
      }
    }
  }

  /// When the person typed the prompt `line` records, or nil if it records anything else: a tool's
  /// result, another session's message, or a line the engine wrote for itself.
  private static func promptDate(in line: Data) -> Date? {
    guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
      let date = (record["timestamp"] as? String).flatMap(archiveDate)
    else { return nil }
    let flags = [
      "isMeta", "isSidechain", "isCompactSummary", "isVirtual", "isVisibleInTranscriptOnly",
    ]
    guard !flags.contains(where: { record[$0] as? Bool == true }) else { return nil }
    let content: Any?
    let origin: Any?
    switch record["type"] as? String {
    case "user":
      let message = record["message"] as? [String: Any]
      (content, origin) = (message?["content"], record["origin"])
    case "attachment":
      let attachment = record["attachment"] as? [String: Any]
      guard attachment?["type"] as? String == "queued_command",
        attachment?["isMeta"] as? Bool != true
      else { return nil }
      (content, origin) = (attachment?["prompt"], attachment?["origin"])
    default: return nil
    }
    let kind = (origin as? [String: Any])?["kind"] as? String
    if let kind, kind != "human" { return nil }
    if let blocks = content as? [[String: Any]],
      blocks.contains(where: { $0["type"] as? String == "tool_result" })
    {
      return nil
    }
    // Markup is the engine's own unless the line says a person wrote it; a `!` command is typed.
    let typed = textBlocks(in: content).contains { text in
      !text.isEmpty && !text.hasPrefix("[Request interrupted")
        && (kind != nil || !text.hasPrefix("<") || text.hasPrefix("<bash-input>"))
    }
    return typed ? date : nil
  }

  private static func archiveDate(_ text: String) -> Date? {
    archiveStamp.date(from: text) ?? archiveStampPlain.date(from: text)
  }

  private static let archiveStamp: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()

  private static let archiveStampPlain = ISO8601DateFormatter()
}
