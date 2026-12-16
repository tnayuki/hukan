import Foundation

/// Where a session started with no folder works: a directory hukan makes for it, one per session,
/// under its own Application Support. The engine has to be given a directory — a Claude Code
/// session is filed under its cwd (`~/.claude/projects/<cwd>`), so a session with none does not
/// exist — and the desktop app answers the same way, minting an empty folder per session.
///
/// Each directory opens as a repository of its own, the degenerate non-git one the model already
/// has, so a scratch session is a session like any other: its transcript is found by the same
/// listing, its notes go to the same per-repository file, and it changes windows by the same
/// transfer. What sets it apart is only where the rail lists it (one Scratch heading, the same in
/// every window) and that hukan, having made the directory, is the one who removes it.
enum Scratch {
  /// Under XCTest a directory of its own in the temporary directory, so a test never mints into,
  /// lists or deletes from the dev build's real one.
  static var root: URL = {
    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
      return FileManager.default.temporaryDirectory
        .appendingPathComponent("hukan-scratch-\(UUID().uuidString)")
        .resolvingSymlinksInPath()
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support")
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "hukan")
      .appendingPathComponent("Scratch")
  }()

  /// What the rail's Scratch heading is keyed by where a repository heading would be keyed by its
  /// path — its fold, its Archived fold, its `+`. Not a path, so it can never name a repository.
  static let railID = "scratch:"

  /// `scratch-2026-12-06-1a2b3c`: the day it was made, which is what a person scanning the
  /// directory has to go on, and enough randomness that two made the same day do not collide.
  static func name(on date: Date) -> String {
    let day = ISO8601DateFormatter.string(
      from: date, timeZone: .current, formatOptions: [.withFullDate])
    let suffix = (0..<3).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    return "scratch-\(day)-\(suffix)"
  }

  /// Whether a directory name is one `name(on:)` makes.
  static func isName(_ name: String) -> Bool {
    let parts = name.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 5, parts[0] == "scratch" else { return false }
    func digits(_ part: Substring, _ count: Int) -> Bool {
      part.count == count && part.allSatisfy { $0.isASCII && $0.isNumber }
    }
    return digits(parts[1], 4) && digits(parts[2], 2) && digits(parts[3], 2)
      && parts[4].count == 6 && parts[4].allSatisfy { "0123456789abcdef".contains($0) }
  }

  /// Whether `path` is one of the directories this makes — directly under the root and named the
  /// way `name(on:)` names them. Both, so nothing else ever placed there is taken for one, and so
  /// nothing outside is ever removed as one.
  static func contains(_ path: String) -> Bool {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    return url.deletingLastPathComponent().path == root.standardizedFileURL.path
      && isName(url.lastPathComponent)
  }

  /// A new, empty directory for a session to start in.
  static func make(on date: Date = Date()) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var lastError: Error?
    for _ in 0..<5 {
      let url = root.appendingPathComponent(name(on: date))
      do {
        // Not `withIntermediateDirectories`: that succeeds on a directory already there, and a
        // name already taken must be refused rather than shared.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
      } catch {
        lastError = error
      }
    }
    throw lastError ?? CocoaError(.fileWriteUnknown)
  }

  /// Every scratch directory on disk.
  static func directories() -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    return names.map { root.appendingPathComponent($0) }.filter { contains($0.path) }
  }

  /// Whether a conversation is still filed under `url` — what keeps a directory, whatever else
  /// it holds.
  /// A store directory that is there but cannot be listed counts as holding one: what this answers
  /// decides whether a directory is removed, files and all, and a failed read proves nothing.
  static func hasTranscripts(_ url: URL) -> Bool {
    if !SessionNotesStore.shared.codexSessions(inRepository: url.standardizedFileURL.path).isEmpty {
      return true
    }
    let store = ClaudeSessionStore.directory(for: url).path
    guard FileManager.default.fileExists(atPath: store) else { return false }
    guard (try? FileManager.default.contentsOfDirectory(atPath: store)) != nil else { return true }
    return !ClaudeSessionStore.sessions(in: url).isEmpty
  }

  static func isEmpty(_ url: URL) -> Bool {
    ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? ["?"]).isEmpty
  }

  /// Deleted sessions whose engines are still on their way out, counted per directory. Their
  /// transcripts are on disk until each engine is gone, so until the last of them is, a window
  /// opening must not take the directory for one nobody holds (`adoptUnheldScratch`), and only the
  /// last of them decides whether the directory goes (`Workspace.finishScratchDeletion`).
  private static var deletionsUnderway: [String: Int] = [:]

  static func beginDeletion(in url: URL) {
    deletionsUnderway[url.standardizedFileURL.path, default: 0] += 1
  }

  /// Whether this was the last deletion underway in the directory.
  static func endDeletion(in url: URL) -> Bool {
    let key = url.standardizedFileURL.path
    let left = (deletionsUnderway[key] ?? 1) - 1
    deletionsUnderway[key] = left > 0 ? left : nil
    return left <= 0
  }

  static func isBeingDeleted(_ url: URL) -> Bool {
    deletionsUnderway[url.standardizedFileURL.path] != nil
  }

  /// Remove a scratch directory and everything in it. Only ever one of ours (`contains`).
  @discardableResult
  static func remove(_ url: URL) -> Bool {
    guard contains(url.path) else { return false }
    do {
      try FileManager.default.removeItem(at: url)
      return true
    } catch CocoaError.fileNoSuchFile {
      return true
    } catch {
      NSLog("hukan: could not remove scratch directory %@: %@", url.path, "\(error)")
      return false
    }
  }
}
