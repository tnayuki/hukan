import CryptoKit
import Foundation

/// What hukan knows about one session that neither git nor its engine records: the tags on its
/// row, the pull requests it is bound to, when you last instructed it (the rail's order), the
/// session that started it, the composer choices the engine forgets across `--resume`, and the
/// conversations a reset replaced under it.
///
/// Every field is optional and an absent one is the default, so a session nobody has said anything
/// about costs no entry at all.
struct SessionNote: Codable, Equatable {
  var tags: [String]?
  /// The pull requests bound with `ccd_pr`'s `bind_pr`, canonical URLs in the order they were
  /// bound. Not tags: a tag is free text, and this is the session's own work product, whose
  /// identity — host, repository, number — is checked before it is taken.
  var pullRequests: [String]?
  /// An archiving, or its undoing, the engine does not hold yet (`AgentSession.pendingArchive`).
  var pendingArchive: Bool?
  /// An archive from a version that kept them all here, still to be handed over. Only read.
  var archived: Bool?
  var instructedAt: Date?
  var origin: Origin?
  var permissionMode: String?
  var effort: String?
  var model: String?
  /// The conversations this session held before a reset replaced them (`ConversationReset`),
  /// oldest first: the session id each was resumed by. The row is the same session to the
  /// person; these are what its going back reaches, and what discovery does not list as rows of
  /// their own.
  var previousConversations: [UUID]?
  /// Codex files threads under its own account, not under the checkout. The reference is
  /// sufficient to reopen a row. Only an unsent draft has no native thread yet.
  var codex: Codex?

  struct Codex: Codable, Equatable {
    let directory: String
    let thread: CodexThread?
    var sandbox: String?
    var previous: [CodexThread]?
    /// Where Codex last had the thread, so a row restored before its list arrives — or without
    /// it, the CLI missing or the checkout gone — is not out of the fold meanwhile.
    var archived: Bool?
  }

  /// `SessionOrigin` as stored: everything but `wakeParent`, which is about a turn in flight.
  struct Origin: Codable, Equatable {
    var parentID: UUID
    var name: String?
    var detached: Bool?
    var familyID: UUID
    var placed: Bool?
  }

  var isEmpty: Bool { self == SessionNote() }

  /// This note with its gaps filled from `other` — field by field, this one winning.
  func filling(from other: SessionNote) -> SessionNote {
    SessionNote(
      tags: tags ?? other.tags, pullRequests: pullRequests ?? other.pullRequests,
      pendingArchive: pendingArchive ?? other.pendingArchive,
      archived: archived ?? other.archived,
      instructedAt: instructedAt ?? other.instructedAt, origin: origin ?? other.origin,
      permissionMode: permissionMode ?? other.permissionMode, effort: effort ?? other.effort,
      model: model ?? other.model,
      previousConversations: previousConversations ?? other.previousConversations,
      codex: codex ?? other.codex)
  }

  /// The previous conversations once the session's conversation `old` has given way to `new`:
  /// `old` becomes the newest of them, and `new` is no longer one. A reset and a going back are
  /// the same move — a going back is to the newest previous conversation, which leaves the list
  /// and puts the one it left at its end.
  static func previous(_ list: [UUID], after old: UUID, becomes new: UUID) -> [UUID] {
    list.filter { $0 != new && $0 != old } + (old == new ? [] : [old])
  }
}

/// The session notes, one file per repository.
///
/// They used to ride the window's restorable state, and that is two ways of losing them: the
/// encoder could only write the sessions that were live, so a repository closed and reopened after
/// a relaunch came back with no tags and the mtime's order; and anything that is not a
/// restoration — the window closed, the repository opened in another window, a launch macOS chose
/// not to restore — lost them all. A tag is something the agent wrote down and an order is
/// one you made, so they belong to the session, not to how a window was left.
///
/// Per repository because the repository is what opens and closes: a file is read the first time
/// its repository needs one and written as its sessions change, and a repository that is not open
/// is simply a file nobody is reading. A plain JSON file rewritten whole and atomically — one
/// writer (this process), a few kilobytes, nothing a database would add. Under the bundle's own
/// directory, so the Dev app keeps its own the way it keeps its own window state.
final class SessionNotesStore {
  /// Under XCTest the backing is memory rather than disk, like `RecentRepositories.shared`.
  static let shared = SessionNotesStore(
    directory: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
      ? defaultDirectory : nil)

  static var defaultDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support")
      .appendingPathComponent(Bundle.main.bundleIdentifier ?? "hukan")
      .appendingPathComponent("Session Notes")
  }

  private let directory: URL?
  /// What is on disk, as last read or successfully written.
  private var cache: [String: [UUID: SessionNote]] = [:]
  private var pruned: Set<String> = []

  /// `nil` keeps everything in memory.
  init(directory: URL?) { self.directory = directory }

  /// Keyed by the id's string: a dictionary keyed by `UUID` encodes as a flat array.
  private struct File: Codable {
    var repository: String
    var sessions: [String: SessionNote]
  }

  /// Notes imported from window state that no repository has claimed yet (see `importLegacy`).
  private static let legacyKey = ""

  /// Claude Code's own name for the directory, so a file reads as the repository it is for, and a
  /// digest of the path after it: the name alone folds every non-alphanumeric into a dash, so
  /// `/code/team/tools` and `/code/team-tools` would share a file.
  private func url(forRepository id: String) -> URL? {
    guard let directory else { return nil }
    guard id != Self.legacyKey else { return directory.appendingPathComponent("Unclaimed.json") }
    let digest = SHA256.hash(data: Data(id.utf8)).prefix(6).map { String(format: "%02x", $0) }
    let slug = ClaudeSessionStore.slug(for: URL(fileURLWithPath: id))
    return directory.appendingPathComponent("\(slug)-\(digest.joined()).json")
  }

  private func load(_ id: String) -> [UUID: SessionNote] {
    if let cached = cache[id] { return cached }
    var notes: [UUID: SessionNote] = [:]
    if let url = url(forRepository: id), let data = try? Data(contentsOf: url),
      let file = try? JSONDecoder().decode(File.self, from: data), file.repository == id
    {
      for (key, note) in file.sessions {
        if let id = UUID(uuidString: key) { notes[id] = note }
      }
    }
    cache[id] = notes
    return notes
  }

  /// Write `notes` as the whole of `id`'s file, and say whether it is on disk now. The cache
  /// moves only on success, so a failed write is retried by the next save of the same notes
  /// rather than taken for done.
  @discardableResult
  private func store(_ notes: [UUID: SessionNote], for id: String) -> Bool {
    guard notes != load(id) else { return true }
    guard let directory, let url = url(forRepository: id) else {
      cache[id] = notes
      return true
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      if notes.isEmpty {
        do {
          try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
          // Already gone is what was asked for.
        }
      } else {
        let sessions = Dictionary(uniqueKeysWithValues: notes.map { ($0.key.uuidString, $0.value) })
        try encoder.encode(File(repository: id, sessions: sessions)).write(
          to: url, options: .atomic)
      }
      cache[id] = notes
      return true
    } catch {
      NSLog("hukan: could not save session notes for %@: %@", id, "\(error)")
      return false
    }
  }

  /// The note for `session`, which belongs to `repository`. A note still waiting in the unclaimed
  /// import is claimed here — moved into the repository's file — since this is the first moment
  /// anything knows which repository it is from.
  /// The unclaimed note leaves its file only once the repository's file holds it.
  func note(for session: UUID, inRepository repository: String) -> SessionNote? {
    var notes = load(repository)
    var unclaimed = load(Self.legacyKey)
    guard let imported = unclaimed.removeValue(forKey: session) else { return notes[session] }
    let merged = (notes[session] ?? SessionNote()).filling(from: imported)
    notes[session] = merged
    if store(notes, for: repository) { store(unclaimed, for: Self.legacyKey) }
    return merged
  }

  /// Replace the notes of the sessions in `notes`, all of `repository`; an empty note drops the
  /// entry. Sessions not named are left alone — they may be live in no window right now. One
  /// window holds a repository at a time (`WorkspaceWindowController.holding`), so what it says
  /// about its live sessions is the whole truth about them.
  func update(_ notes: [UUID: SessionNote], inRepository repository: String) {
    var stored = load(repository)
    for (id, note) in notes { stored[id] = note.isEmpty ? nil : note }
    store(stored, for: repository)
  }

  /// The session `old` holds a different conversation now, `new`: its note moves to the new id as
  /// a whole — every field, whatever it holds — with `old` recorded among its previous
  /// conversations (`SessionNote.previous`). The same call for a reset and for going back.
  func moveNote(from old: UUID, to new: UUID, inRepository repository: String) {
    guard old != new else { return }
    var stored = load(repository)
    var note = stored.removeValue(forKey: old) ?? stored[new] ?? SessionNote()
    note.previousConversations = SessionNote.previous(
      note.previousConversations ?? [], after: old, becomes: new)
    stored[new] = note
    store(stored, for: repository)
  }

  /// Every conversation a note of `repository` records as a previous one: transcripts that are a
  /// session's past rather than sessions of their own.
  func previousConversations(inRepository repository: String) -> Set<UUID> {
    Set(load(repository).values.flatMap { $0.previousConversations ?? [] })
  }

  func codexSessions(inRepository repository: String) -> [UUID: SessionNote.Codex] {
    load(repository).compactMapValues(\.codex)
  }

  func remove(_ session: UUID, inRepository repository: String) {
    var stored = load(repository)
    guard stored.removeValue(forKey: session) != nil else { return }
    store(stored, for: repository)
  }

  /// Drop the notes of sessions that are gone: not among `live` and with no transcript left
  /// (`exists`). Once per repository per run, after its first discovery. Discovery's own answer
  /// is not enough to drop on — a checkout git briefly fails to list hides its sessions from
  /// one rebuild, and their tags must not go with them — so a note leaves only when Claude Code
  /// has removed the conversation itself.
  func prune(repository: String, keeping live: Set<UUID>, exists: (UUID) -> Bool) {
    guard pruned.insert(repository).inserted else { return }
    let stored = load(repository)
    let kept = stored.filter { $0.value.codex != nil || live.contains($0.key) || exists($0.key) }
    if kept.count != stored.count { store(kept, for: repository) }
  }

  /// Take in notes from window state written before this store existed. Window state never knew
  /// which repository a session is from, so they wait in one unclaimed file until discovery
  /// finds each session (`note(for:inRepository:)`); a note for a conversation already gone is
  /// not kept. Notes already waiting win, and so does anything a repository file says.
  func importLegacy(_ notes: [UUID: SessionNote], exists: (UUID) -> Bool) {
    guard !notes.isEmpty else { return }
    var unclaimed = load(Self.legacyKey)
    for (id, note) in notes where exists(id) {
      unclaimed[id] = (unclaimed[id] ?? SessionNote()).filling(from: note)
    }
    store(unclaimed, for: Self.legacyKey)
  }

  /// Forget what was read, so the next read goes to disk. For tests.
  func dropCache() {
    cache = [:]
    pruned = []
  }
}

extension ClaudeSessionStore {
  /// Whether Claude Code still has a transcript for `id` under any checkout — or might: a store
  /// that cannot be listed answers yes. A directory listing of the store and one stat per
  /// directory, so it is asked only for the few ids a prune is unsure of.
  static func transcriptExists(id: UUID) -> Bool {
    let root = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".claude/projects")
    guard
      let directories = try? FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil)
    else { return true }  // Unreadable is not gone: keep the note.
    // Upper case too: the transcripts hukan wrote before `name(_:)` lowercased are still there.
    let names = [name(id), id.uuidString].map { $0 + ".jsonl" }
    return directories.contains { directory in
      // A directory that cannot be searched cannot say the file is absent either.
      !FileManager.default.isExecutableFile(atPath: directory.path)
        || names.contains {
          FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }
  }
}
