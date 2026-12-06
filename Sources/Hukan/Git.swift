import Clibgit2
import Foundation

/// git queries, answered in-process by libgit2 — no `git` subprocess is ever spawned. That is
/// the point: a change on disk used to fork two `git` processes per FSEvents batch per worktree
/// (`git diff --numstat` + `git ls-files`), so a large repository under a storm of writes buried
/// the machine in short-lived processes. The same two questions are now two in-process calls.
///
/// hukan only *reads* local worktrees — it never clones or fetches — so the bundled libgit2
/// (Vendor/Clibgit2.xcframework) is built with the network transports off; see
/// Vendor/build-libgit2.sh. libgit2 is wound up once at launch through `initialize()`. Each call
/// opens, uses, and frees its own `git_repository`, so a call is self-contained and safe on the
/// background queue the callers already hand it.
enum Git {
  /// Wind libgit2 up once, before anything asks it a question. Ref-counted, so a redundant call
  /// (a test host that never opens a repository, say) is harmless.
  static func initialize() {
    git_libgit2_init()
  }

  /// Changes with line counts, measured against `base` (always `HEAD` today): the working tree —
  /// staged, unstaged and untracked alike — against the base's tree. Close to
  /// `git diff --numstat HEAD`, except that untracked files count as added, since a file nobody
  /// has run `git add` on is still the work (see `headDiff`). Binaries report 0/0, the way
  /// numstat's "-" read as zero.
  ///
  /// `paths` narrows the question to the paths given — `git diff HEAD -- <paths>`, and what an
  /// FSEvents batch names. The whole diff stats every file in the checkout, which on a very large
  /// one is seconds; a narrowed one walks only what it was asked about (measured on a synthesized
  /// 50,000-file repository: 97ms whole, 12ms for one path, nearly all of that the index read
  /// both of them pay). What comes back answers for those paths *only*, so the caller has to fold
  /// it into the set it narrowed from — see `merged`.
  static func changedFiles(at url: URL, since base: String, paths: [String]? = nil) -> [ChangedFile]
  {
    guard let repo = openRepository(at: url) else { return [] }
    defer { git_repository_free(repo) }
    guard let diff = headDiff(repo, base: base, paths: paths) else { return [] }
    defer { git_diff_free(diff) }

    return fileStats(in: diff)
  }

  /// A narrowed read, folded back into the set it was narrowed from. What the read names is what
  /// those paths are now; a path it was asked about and did not name no longer differs from the
  /// base at all, which is how a file edited back to what HEAD holds leaves the set.
  ///
  /// **A path asked about may be a directory, and then the answer is about everything under it.**
  /// That is libgit2's reading of a pathspec, and this fold has to take the same one or the two
  /// disagree: a directory arrives here whenever one is renamed, deleted or dropped, and FSEvents
  /// names the directory itself for an `mv` of one. What a whole read would then say about the
  /// files under it, an exact-match fold could not — a *tracked* file that left is answered for,
  /// as a deletion at its old path, but an untracked one is simply not mentioned, so its entry
  /// survived every later read as a file that no longer exists, and the ± went on counting it
  /// until something moved HEAD or the index and forced a whole read.
  ///
  /// Read as each path's ancestors against the asked set rather than as a scan of that set, so
  /// the cost is the depth of a path and not `existing × asked` — and so that whether a path is
  /// a directory never has to be asked of the disk, which is exactly what nobody can answer for
  /// one that has just been moved away.
  ///
  /// Byte order, because that is the order libgit2 hands its deltas over in and the result has to
  /// be indistinguishable from a whole read's — the answers are compared to decide whether the UI
  /// has anything to redraw, and a set that merely re-sorted itself would redraw everything.
  static func merged(
    _ answered: [ChangedFile], into existing: [ChangedFile], for asked: Set<String>
  )
    -> [ChangedFile]
  {
    var byPath: [String: ChangedFile] = [:]
    for file in existing where !wasAsked(about: file.path, in: asked) { byPath[file.path] = file }
    for file in answered { byPath[file.path] = file }
    return byPath.values.sorted { FileTree.precedesBytewise($0.path, $1.path) }
  }

  /// Whether `path` is one of `asked` or sits under one of them.
  private static func wasAsked(about path: String, in asked: Set<String>) -> Bool {
    if asked.contains(path) { return true }
    var directory = (path as NSString).deletingLastPathComponent
    while !directory.isEmpty {
      if asked.contains(directory) { return true }
      directory = (directory as NSString).deletingLastPathComponent
    }
    return false
  }

  /// How many paths one repository open answers for. The index's walk asks about a whole level
  /// of directories at once — thousands of them, several levels down — and one answer is an
  /// ignore stack walked from the root, so past a point the batch is worth splitting over the
  /// cores. Under it there is nothing to split: the panel asks per directory it lists, where a
  /// second repository open would cost more than the answers do.
  private static let ignoreChunk = 512

  /// Which of these git would ignore. One repository open per chunk, because the caller asks
  /// per directory it lists — the entries directly under one node — rather than per path; each
  /// answer is about 17µs on top of that against a `.gitignore` of a few hundred patterns. A
  /// directory is asked about with its trailing slash, which is how libgit2 is told that the
  /// path is one.
  ///
  /// The chunks are independent all the way down — a `git_repository` each, nothing shared — and
  /// on the index's walk of a synthesized 11,000-directory worktree they are 200ms of it against
  /// 48ms.
  static func ignored(at url: URL, directories: [String], files: [String] = []) -> Set<String> {
    let asked = directories.map { ($0, $0 + "/") } + files.map { ($0, $0) }
    guard !asked.isEmpty else { return [] }
    guard asked.count > ignoreChunk else { return ignored(at: url, asking: asked[...]) }
    let chunks = stride(from: 0, to: asked.count, by: ignoreChunk).map {
      asked[$0..<min($0 + ignoreChunk, asked.count)]
    }
    var found = [Set<String>](repeating: [], count: chunks.count)
    found.withUnsafeMutableBufferPointer { buffer in
      DispatchQueue.concurrentPerform(iterations: buffer.count) { index in
        buffer[index] = ignored(at: url, asking: chunks[index])
      }
    }
    return found.reduce(into: Set<String>()) { $0.formUnion($1) }
  }

  /// One chunk, against one repository of its own. `asked` is each path with the spelling
  /// libgit2 is to be given it in.
  private static func ignored(at url: URL, asking asked: ArraySlice<(String, String)>) -> Set<
    String
  > {
    guard let repo = openRepository(at: url) else { return [] }
    defer { git_repository_free(repo) }
    var result: Set<String> = []
    for (path, spelled) in asked {
      var ignored: Int32 = 0
      if git_ignore_path_is_ignored(&ignored, repo, spelled) == 0, ignored != 0 {
        result.insert(path)
      }
    }
    return result
  }

  /// Whether a write at this path *inside* git's directory moves what the worktree is measured
  /// against. `path` is relative to that directory — `index`, `refs/heads/main`, `objects/ab/cd…`
  /// — and it is the question both watchers ask of a batch that reached the repository rather
  /// than the checkout.
  ///
  /// The answer starts a read of the whole worktree, so it errs towards yes: anything not
  /// recognised here counts, and what is recognised is only what git writes constantly and
  /// nothing hukan reads depends on. The object database is most of it — every `git add` writes
  /// a blob, a `gc` rewrites the packs — then the reflog, which moves whenever a ref does and is
  /// read off the ref instead, the lock file every one of those operations takes and drops, the
  /// message files an editor is handed, and the hooks. Another worktree's directory is in the
  /// list for a different reason: it holds that worktree's own HEAD and index, watched by that
  /// worktree's own watcher, and while it counted here an agent working in a task worktree
  /// re-read the main checkout from top to bottom on every command it ran. What that directory
  /// *does* answer for is the question below, which is the narrow half of the same batch.
  static func movesTheWorkingSet(gitPath path: String) -> Bool {
    if path.hasSuffix(".lock") { return false }
    let churn = ["objects/", "logs/", "hooks/", "worktrees/"]
    if churn.contains(where: { path.hasPrefix($0) }) { return false }
    switch path {
    case "COMMIT_EDITMSG", "MERGE_MSG", "SQUASH_MSG", "TAG_EDITMSG", "FETCH_HEAD", "ORIG_HEAD":
      return false
    default:
      return true
    }
  }

  /// Whether a write at this path inside git's directory moves the repository's *worktree
  /// registry* — the `worktrees/<name>` directory `git worktree add` writes and
  /// `git worktree remove` deletes. `path` is relative to that directory, as above.
  ///
  /// It is the second question asked of one batch on the repository's stream, and it is narrow
  /// where the first errs towards yes: everything under `worktrees/` is churn to that one — a
  /// task worktree's own `HEAD`, `index` and reflog move on every command an agent runs, and
  /// they say nothing about the checkout the stream belongs to — while exactly three things in
  /// there decide whether git lists a worktree at all. The registry directory itself, the
  /// per-worktree directory, and its `gitdir` file: measured against `git worktree add` and
  /// `git worktree remove`, which report all three and touch nothing else outside `worktrees/`
  /// between them. So the arrival and the departure are noticed live, and the churn beside them
  /// goes on costing a string comparison.
  static func movesTheWorktreeList(gitPath path: String) -> Bool {
    guard path == "worktrees" || path.hasPrefix("worktrees/") else { return false }
    let parts = path.split(separator: "/")
    switch parts.count {
    case 1, 2: return true
    case 3: return parts[2] == "gitdir"
    default: return false
    }
  }

  /// The wholesale question, collapsed: the paths whose standing against HEAD can have moved
  /// while the working tree itself was not written. A write in the worktree raises its own
  /// batch and is asked about by name, so when the *repository* moves — a commit, a staging, a
  /// branch switch — the answer can only differ where HEAD went since `old`, or where the index
  /// now stands off HEAD. The caller unions in what already differed and asks by pathspec, and
  /// the whole-tree stat — seconds on a very large checkout — collapses to two metadata diffs
  /// (measured: 6ms against 103 on a synthesized 50,000-file repository, and the two grow with
  /// the change rather than the checkout).
  ///
  /// nil when there is nothing to measure from — no `old`, or one that no longer resolves —
  /// where the whole diff is the honest cost.
  static func wholesaleCandidates(at url: URL, sinceHead old: String?) -> Set<String>? {
    guard let old, let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    var oldTree: OpaquePointer?
    guard git_revparse_single(&oldTree, repo, "\(old)^{tree}") == 0, let oldTree else {
      return nil
    }
    defer { git_object_free(oldTree) }
    var newTree: OpaquePointer?
    guard git_revparse_single(&newTree, repo, "HEAD^{tree}") == 0, let newTree else { return nil }
    defer { git_object_free(newTree) }

    var options = git_diff_options()
    git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
    var paths: Set<String> = []
    var moved: OpaquePointer?
    guard git_diff_tree_to_tree(&moved, repo, oldTree, newTree, &options) == 0, let moved else {
      return nil
    }
    collectPaths(of: moved, into: &paths)
    git_diff_free(moved)

    var index: OpaquePointer?
    guard git_repository_index(&index, repo) == 0, let index else { return nil }
    defer { git_index_free(index) }
    git_index_read(index, 0)
    var staged: OpaquePointer?
    guard git_diff_tree_to_index(&staged, repo, newTree, index, &options) == 0, let staged else {
      return nil
    }
    collectPaths(of: staged, into: &paths)
    git_diff_free(staged)
    return paths
  }

  /// Both sides of every delta, since a rename or a mode change names two paths and either may
  /// be the one that has to be re-measured.
  private static func collectPaths(of diff: OpaquePointer, into paths: inout Set<String>) {
    for i in 0..<git_diff_num_deltas(diff) {
      guard let delta = git_diff_get_delta(diff, i) else { continue }
      if let path = delta.pointee.new_file.path { paths.insert(String(cString: path)) }
      if let path = delta.pointee.old_file.path { paths.insert(String(cString: path)) }
    }
  }

  /// What every open file is measured against, reduced to two facts: where HEAD points, and
  /// what the index holds. A refresh reads this beside the diff so its report can say what it
  /// *observed* rather than what it was asked — a read asked for wholesale that finds both
  /// unmoved has no grounds to claim everything moved, however it was started.
  ///
  /// The index is fingerprinted by the checksum git itself writes at the file's tail (plus its
  /// size), not by mtime: a checkout that rewrites the index with identical content — switching
  /// between two branches on one commit — moves the clock and not the measurement. HEAD is the
  /// oid, not the ref name, for the same reason.
  struct MeasurementBase: Equatable {
    var head: String?
    var index: Data?
  }

  static func measurementBase(at url: URL) -> MeasurementBase {
    guard let repo = openRepository(at: url) else { return MeasurementBase() }
    defer { git_repository_free(repo) }
    var base = MeasurementBase()
    var oid = git_oid()
    if git_reference_name_to_id(&oid, repo, "HEAD") == 0 {
      base.head = String(cString: git_oid_tostr_s(&oid))
    }
    var buffer = git_buf()
    if git_repository_item_path(&buffer, repo, GIT_REPOSITORY_ITEM_INDEX) == 0 {
      defer { git_buf_dispose(&buffer) }
      if let pointer = buffer.ptr,
        let handle = FileHandle(forReadingAtPath: String(cString: pointer)),
        let size = try? handle.seekToEnd()
      {
        defer { try? handle.close() }
        let tail: UInt64 = 32
        try? handle.seek(toOffset: size > tail ? size - tail : 0)
        base.index = (try? handle.readToEnd()).map { checksum in
          checksum + withUnsafeBytes(of: size) { Data($0) }
        }
      }
    }
    return base
  }

  /// The paths whose entries differ between two answers — present in one only, or counted
  /// differently. What a refresh reports as having moved when the measurement base has not.
  static func differingPaths(_ old: [ChangedFile], _ new: [ChangedFile]) -> Set<String> {
    let before = Dictionary(old.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    let after = Dictionary(new.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    var paths: Set<String> = []
    for (path, file) in before where after[path] != file { paths.insert(path) }
    for path in after.keys where before[path] == nil { paths.insert(path) }
    return paths
  }

  /// The one-file form, for the editor asking about the file it has open.
  static func isIgnored(at url: URL, file path: String) -> Bool {
    ignored(at: url, directories: [], files: [path]).contains(path)
  }

  /// The worktree's tracked paths, in git-index order — which is byte-sorted, the order the
  /// panel's `FileTree` relies on for its prefix binary search. Empty where there is no git or
  /// nothing tracked yet: the panel's tree and its filter read the disk (`WorktreeIndex`), and
  /// this list is what tells a file git takes from one it ignores.
  static func trackedFiles(at url: URL) -> [String] {
    if let repo = openRepository(at: url) {
      defer { git_repository_free(repo) }
      var index: OpaquePointer?
      if git_repository_index(&index, repo) == 0, let index {
        defer { git_index_free(index) }
        git_index_read(index, 0)  // pick up an index a session changed under us
        var paths: [String] = []
        for i in 0..<git_index_entrycount(index) {
          if let entry = git_index_get_byindex(index, i), let path = entry.pointee.path {
            paths.append(String(cString: path))
          }
        }
        return paths
      }
    }
    return []
  }

  /// The patch for one file, measured against `base` — `git diff HEAD -- <path>`. Returns the
  /// unified diff text, or nil when the file is unchanged.
  static func diff(at url: URL, path: String, since base: String) -> String? {
    guard let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    guard let diff = headDiff(repo, base: base) else { return nil }
    defer { git_diff_free(diff) }

    for i in 0..<git_diff_num_deltas(diff) {
      guard let delta = git_diff_get_delta(diff, i) else { continue }
      let newPath = delta.pointee.new_file.path.map { String(cString: $0) }
      let oldPath = delta.pointee.old_file.path.map { String(cString: $0) }
      guard newPath == path || oldPath == path else { continue }

      var patch: OpaquePointer?
      guard git_patch_from_diff(&patch, diff, i) == 0, let patch else { return nil }
      defer { git_patch_free(patch) }
      var buffer = git_buf()
      guard git_patch_to_buf(&buffer, patch) == 0 else { return nil }
      defer { git_buf_dispose(&buffer) }
      guard let ptr = buffer.ptr else { return nil }
      let text = String(cString: ptr)
      return text.isEmpty ? nil : text
    }
    return nil
  }

  static func fileContents(at url: URL, path: String) -> String? {
    try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8)
  }

  // MARK: - History (the worktree's own commits)

  /// One commit in the History section.
  struct Commit: Equatable {
    let oid: String
    let summary: String
    /// Whether the branch's upstream already carries this commit — nil when the branch has no
    /// upstream, where "pushed" is not a question with an answer and the section says nothing.
    let isPushed: Bool?
    var shortOID: String { String(oid.prefix(7)) }
  }

  /// The branch's log, newest first — `git log --first-parent`, read a page at a time.
  ///
  /// It was `<base>..HEAD` once, which made the section vanish the moment the branch was pushed:
  /// on a checkout in sync with its remote there is nothing past the base, so the one thing the
  /// list is asked for most — what landed recently — was exactly what it would not show. The base
  /// is still read, but only to mark *where the task began*; the walk carries on past it into the
  /// history the branch was cut from, which is what scrolling the section reaches.
  struct History: Equatable {
    var commits: [Commit] = []
    /// The base the fork-point rule is labelled with, by short name. nil when no base could be
    /// found — a repository with only this branch.
    var base: String?
    /// How many of `commits` the base does not carry: where the fork-point rule goes. 0 on a
    /// checkout with nothing of its own, where no rule is drawn at all.
    var forkIndex = 0
    /// The walk stopped at `limit` — there is more history below, which is what the section pages
    /// in as it is scrolled.
    var truncated = false
    /// Every tag in the repository, by the commit it points at — annotated ones peeled, so both
    /// kinds answer as the commit a reader would look for. Repository-wide rather than page-wide,
    /// which is what makes paging free: the map already covers whatever the next page reaches.
    var tags: [String: [String]] = [:]
    /// A rebase, merge or cherry-pick this worktree is in the middle of, if any — see `Operation`.
    var operation: Operation?
  }

  /// Something git has started in this worktree and not finished: a rebase stopped on a conflict,
  /// a merge waiting to be committed, a bisect underway.
  ///
  /// It belongs to the history rather than beside it because it is the history that stops making
  /// sense without it. Mid-rebase, HEAD is detached partway through the replay, so `<base>..HEAD`
  /// is *empty* until the first commit lands and then grows back one row at a time — a list that
  /// silently empties, on a worktree whose files are full of conflict markers, with nothing on
  /// screen saying why.
  struct Operation: Equatable {
    enum Kind: Equatable {
      case rebase
      case merge
      case cherryPick
      case revert
      case bisect
      case applyMailbox
    }
    let kind: Kind
    /// The branch the operation is being run on. A rebase detaches HEAD, so this is the only
    /// place the worktree's own name survives while it runs.
    let branch: String?
    /// Which step of how many, when git records that — a rebase does, a merge has no steps.
    let step: Int?
    let total: Int?
  }

  /// How many commits a page of history holds. The first read is one page; scrolling to the end
  /// of the section asks for the next.
  static let historyPage = 50

  /// The branch's commits, newest first, at most `limit` of them.
  ///
  /// First-parent only: a task branch is nearly always linear, and a lane graph on top of it
  /// would be decoration rather than information — what the reader needs from the shape is where
  /// the task began, and that is one rule in the list rather than a second column of ancestry.
  /// Tags are read only when `tags` is nil, and the caller hands back what it already holds
  /// otherwise. A ref lives inside git's own directory, so a batch narrowed to paths in the
  /// working tree cannot have moved one — the same reasoning that already keeps the index from
  /// being re-read on a narrowed refresh. It matters because the scan is the one part of this
  /// read that grows with the *repository* rather than the page: measured against a checkout with
  /// 1462 tags and 4871 refs, 8.4ms on top of the 0.06ms the base lookups cost, and a refresh
  /// runs per FSEvents batch for every open worktree.
  static func history(at url: URL, limit: Int = historyPage, tags: [String: [String]]? = nil)
    -> History
  {
    guard let repo = openRepository(at: url) else { return History() }
    defer { git_repository_free(repo) }

    var head: OpaquePointer?
    guard git_repository_head(&head, repo) == 0, let head else { return History() }
    defer { git_reference_free(head) }
    guard let headTarget = git_reference_target(head) else { return History() }
    var headOID = headTarget.pointee

    var result = History()
    var walk: OpaquePointer?
    guard git_revwalk_new(&walk, repo) == 0, let walk else { return result }
    defer { git_revwalk_free(walk) }
    // Unsorted, which here is not "in no order": first-parent simplification off one tip leaves a
    // single chain, so the walk yields it newest-first by construction. Asking for a topological
    // sort instead makes libgit2 preload the *whole* history before it yields a row, which is
    // what a paged list cannot afford — measured on a synthesized 5000-commit repository, a
    // 50-row page cost 13.7ms sorted against 0.41ms unsorted, and the sorted number is a function
    // of the history's depth rather than the page's size.
    git_revwalk_sorting(walk, UInt32(GIT_SORT_NONE.rawValue))
    git_revwalk_simplify_first_parent(walk)
    guard git_revwalk_push(walk, &headOID) == 0 else { return result }

    // The base bounds nothing — it only says where this branch's own work stops and the history
    // it was cut from begins, which is the row the fork-point rule sits on.
    if let (name, oid) = baseBranch(repo, head: head) {
      result.base = name
      result.forkIndex = aheadCount(repo, head: head, base: oid, limit: limit)
    }

    result.operation = operation(in: repo)
    result.tags = tags ?? tagsByCommit(repo)

    // The upstream is only ever consulted for the pushed marker — never as the base. A pushed
    // task still has a history worth reading; that is when it is being reviewed.
    let unpushed = unpushedOIDs(repo, head: head, limit: limit)

    var oid = git_oid()
    while git_revwalk_next(&oid, walk) == 0 {
      guard result.commits.count < limit else {
        result.truncated = true
        break
      }
      var commit: OpaquePointer?
      guard git_commit_lookup(&commit, repo, &oid) == 0, let commit else { continue }
      defer { git_commit_free(commit) }
      let summary = git_commit_summary(commit).map { String(cString: $0) } ?? ""
      let hex = String(cString: git_oid_tostr_s(&oid))
      result.commits.append(
        Commit(oid: hex, summary: summary, isPushed: unpushed.map { !$0.contains(hex) }))
    }
    return result
  }

  /// How many commits `head` carries that `base` does not — `git rev-list --count base..HEAD`,
  /// first-parent and capped. Cheap for the same reason the old bounded list was: hiding the base
  /// prunes the walk rather than running it to the root.
  private static func aheadCount(
    _ repo: OpaquePointer, head: OpaquePointer, base: git_oid, limit: Int
  ) -> Int {
    guard let target = git_reference_target(head) else { return 0 }
    var headOID = target.pointee
    var base = base
    var walk: OpaquePointer?
    guard git_revwalk_new(&walk, repo) == 0, let walk else { return 0 }
    defer { git_revwalk_free(walk) }
    git_revwalk_sorting(walk, UInt32(GIT_SORT_NONE.rawValue))
    git_revwalk_simplify_first_parent(walk)
    guard git_revwalk_push(walk, &headOID) == 0 else { return 0 }
    git_revwalk_hide(walk, &base)

    var count = 0
    var oid = git_oid()
    while count < limit, git_revwalk_next(&oid, walk) == 0 { count += 1 }
    return count
  }

  /// The commits the upstream does not carry — `upstream..HEAD`, walked once. nil when the branch
  /// has no upstream, which is how the marker learns to say nothing at all.
  ///
  /// Asking per row instead (`git_graph_descendant_of` for each) cost time proportional to *rows ×
  /// history depth*: measured at 8ms for a full list on a 50k-commit repository, against the 1.3ms
  /// of everything else a refresh does — and a refresh runs per FSEvents batch for every open
  /// worktree, which is the shape that buried the machine back when these reads were subprocesses.
  /// One walk is exact for the same reason the list itself is first-parent: both are prefixes of
  /// the one chain leading back from HEAD, so `limit` entries here cover `limit` rows there.
  private static func unpushedOIDs(_ repo: OpaquePointer, head: OpaquePointer, limit: Int) -> Set<
    String
  >? {
    guard var upstream = upstreamOID(repo, head: head),
      let target = git_reference_target(head)
    else { return nil }
    var headOID = target.pointee
    var walk: OpaquePointer?
    guard git_revwalk_new(&walk, repo) == 0, let walk else { return nil }
    defer { git_revwalk_free(walk) }
    git_revwalk_sorting(walk, UInt32(GIT_SORT_NONE.rawValue))
    git_revwalk_simplify_first_parent(walk)
    guard git_revwalk_push(walk, &headOID) == 0 else { return nil }
    // A branch whose upstream is gone (deleted on the remote) hides nothing and would walk the
    // whole history; the cap below is what keeps that bounded either way.
    git_revwalk_hide(walk, &upstream)

    var found = Set<String>()
    var oid = git_oid()
    while found.count < limit, git_revwalk_next(&oid, walk) == 0 {
      found.insert(String(cString: git_oid_tostr_s(&oid)))
    }
    return found
  }

  /// What a next-step box's app actions stand on (`TurnWrapUp`): whether the worktree has
  /// anything to commit — untracked files included, as everywhere hukan reads a change — and
  /// whether the branch carries commits not yet published: ahead of its upstream when it has one,
  /// and otherwise ahead of the base branch the History section measures against.
  ///
  /// The changes are asked of git's status rather than of a diff against HEAD, which a repository
  /// with no commit yet has none of: its first commit is exactly what an unborn branch with files
  /// staged or lying untracked is waiting for.
  static func nextStepFacts(at url: URL) -> (changes: Bool, unpublished: Bool) {
    guard let repo = openRepository(at: url) else { return (false, false) }
    defer { git_repository_free(repo) }
    var options = git_status_options()
    git_status_options_init(&options, UInt32(GIT_STATUS_OPTIONS_VERSION))
    options.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
    options.flags =
      UInt32(GIT_STATUS_OPT_INCLUDE_UNTRACKED.rawValue)
      | UInt32(GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS.rawValue)
    var list: OpaquePointer?
    var changes = false
    if git_status_list_new(&list, repo, &options) == 0, let list {
      changes = git_status_list_entrycount(list) > 0
      git_status_list_free(list)
    }
    var head: OpaquePointer?
    guard git_repository_head(&head, repo) == 0, let head else { return (changes, false) }
    defer { git_reference_free(head) }
    if let upstream = upstreamOID(repo, head: head) {
      return (changes, aheadCount(repo, head: head, base: upstream, limit: 1) > 0)
    }
    guard let (_, base) = baseBranch(repo, head: head) else { return (changes, false) }
    return (changes, aheadCount(repo, head: head, base: base, limit: 1) > 0)
  }

  /// The branch this worktree's work is measured against: what the remote calls its default
  /// branch, falling back to a local `main`/`master` in a repository that has no remote. HEAD's
  /// own branch is never the base — it would hide everything and leave the section permanently
  /// empty.
  private static func baseBranch(_ repo: OpaquePointer, head: OpaquePointer) -> (String, git_oid)? {
    let headName = git_reference_name(head).map { String(cString: $0) }
    let candidates = [
      "refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master",
      "refs/heads/main", "refs/heads/master",
    ]
    for candidate in candidates {
      var reference: OpaquePointer?
      guard git_reference_lookup(&reference, repo, candidate) == 0, let reference else { continue }
      defer { git_reference_free(reference) }
      // origin/HEAD is symbolic (→ origin/main); resolve before reading a target off it.
      var resolved: OpaquePointer?
      guard git_reference_resolve(&resolved, reference) == 0, let resolved else { continue }
      defer { git_reference_free(resolved) }
      guard let name = git_reference_name(resolved).map({ String(cString: $0) }), name != headName,
        let target = git_reference_target(resolved)
      else { continue }
      let short = git_reference_shorthand(resolved).map { String(cString: $0) } ?? name
      return (short, target.pointee)
    }
    return nil
  }

  /// Every tag in the repository, by the hex oid of the commit it names.
  ///
  /// Glob-restricted iteration, which is not a detail: the same answer through `git_tag_foreach`
  /// costs 28ms on a checkout with 1462 tags, and through `git_reference_foreach` 25ms, against
  /// 8.4ms here — the first two walk every ref in the repository and look each one up again,
  /// where this walks the packed table's `refs/tags/` run once. An annotated tag is peeled to its
  /// commit, so both kinds of tag answer as the row a reader would find them on; a tag on a tree
  /// or a blob names no commit and is left out.
  private static func tagsByCommit(_ repo: OpaquePointer) -> [String: [String]] {
    var iterator: OpaquePointer?
    guard git_reference_iterator_glob_new(&iterator, repo, "refs/tags/*") == 0, let iterator else {
      return [:]
    }
    defer { git_reference_iterator_free(iterator) }

    var found: [String: [String]] = [:]
    var reference: OpaquePointer?
    while git_reference_next(&reference, iterator) == 0, let tag = reference {
      if let name = git_reference_shorthand(tag).map({ String(cString: $0) }),
        let commit = tagTarget(repo, of: tag)
      {
        found[commit, default: []].append(name)
      }
      git_reference_free(tag)
    }
    // Sorted so two tags on one commit read the same way twice — the row is drawn from this.
    // Numerically, which is the Finder's ordering rather than the dictionary's: plain sorting
    // puts `v0.10.0` above `v0.9.0`, and a release list that reads out of order is worse than
    // one that is not sorted at all.
    return found.mapValues { $0.sorted { $0.compare($1, options: .numeric) == .orderedAscending } }
  }

  /// The commit a tag ref names, peeling an annotated tag's object to get there.
  private static func tagTarget(_ repo: OpaquePointer, of tag: OpaquePointer) -> String? {
    guard var oid = git_reference_target(tag)?.pointee else { return nil }
    var object: OpaquePointer?
    guard git_object_lookup(&object, repo, &oid, GIT_OBJECT_ANY) == 0, let object else {
      return nil
    }
    defer { git_object_free(object) }
    if git_object_type(object) == GIT_OBJECT_COMMIT {
      return String(cString: git_oid_tostr_s(&oid))
    }
    var peeled: OpaquePointer?
    guard git_object_peel(&peeled, object, GIT_OBJECT_COMMIT) == 0, let peeled else { return nil }
    defer { git_object_free(peeled) }
    guard var target = git_object_id(peeled)?.pointee else { return nil }
    return String(cString: git_oid_tostr_s(&target))
  }

  /// The tip of HEAD's upstream branch, when it has one.
  private static func upstreamOID(_ repo: OpaquePointer, head: OpaquePointer) -> git_oid? {
    var upstream: OpaquePointer?
    guard git_branch_upstream(&upstream, head) == 0, let upstream else { return nil }
    defer { git_reference_free(upstream) }
    return git_reference_target(upstream)?.pointee
  }

  /// One file inside a commit — one row of the tab, and one section of its diff.
  ///
  /// git's own status letter rather than a word: the row is monospace, so a column of letters
  /// lines up where `Modified` and `Renamed` would not. A rename is one row rather than the
  /// delete-and-add pair a raw tree diff reports — `git_diff_find_similar` is what folds it back
  /// into one, and without it a directory move reads as twice the work it was and spends twice
  /// the budget saying so.
  struct CommitFile: Equatable {
    enum Status: String, Equatable {
      case added = "A"
      case modified = "M"
      case deleted = "D"
      case renamed = "R"
      case copied = "C"
      case typeChanged = "T"
    }
    let path: String
    /// Where the file came from, on a rename or a copy; nil otherwise.
    let oldPath: String?
    let status: Status
    /// nil where the count was not paid for: a commit wider than `commitFileCap`, where counting
    /// means diffing every file's content, and a binary, where lines are not the unit.
    let added: Int?
    let removed: Int?
    let isBinary: Bool
  }

  /// One commit as its tab reads it: what it says, and which files it touched. Not the diff —
  /// that is `fileDiff`, one file at a time, because a file is what a reader opens and so what
  /// the cost should be charged to. Reading a commit whole is what used to freeze the window for
  /// the best part of a second on a vendor drop, and no cap on the *commit* fixed that honestly:
  /// the caps counted changed lines, while what gets laid out is the patch, which carries every
  /// hunk's context too — measured at 4.5× the changed-line count on scattered edits.
  struct CommitDetail: Equatable {
    let oid: String
    let summary: String
    /// The message past its summary line, already trimmed. Empty for a one-line message.
    let body: String
    let author: String
    let date: Date
    let files: [CommitFile]
    /// The commit is wider than `commitFileCap`, so its files arrive with their status and no
    /// counts. The list itself stays free — the tree diff already knows its deltas — so even the
    /// 5000-file drop says what it touched, and charges for a file's lines only when one is
    /// opened.
    let countsOmitted: Bool
    var shortOID: String { String(oid.prefix(7)) }
  }

  /// Past this many files a commit's per-file counts are dropped rather than counted: counting
  /// means building every delta's patch, which on a 5000-file commit is 363ms. The file list
  /// survives it, because `git_diff_num_deltas` is free.
  private static let commitFileCap = 500

  /// Past either of these a file's diff is not built. Lines catch the generated file; bytes catch
  /// the minified one, which is two changed lines and three megabytes — and which no count-based
  /// cap ever sees coming.
  private static let filePatchLineCap = 20_000
  private static let filePatchByteCap = 1 << 20

  /// Past this a side is not read for colouring: parsing stays fast, but a megabyte of generated
  /// source is not what anyone is reading a diff of.
  private static let sourceByteCap = 1_000_000

  /// One commit's message and file list. Diffed against its first parent, which is the same
  /// simplification the history list makes; a root commit is diffed against nothing, so it reads
  /// as all additions.
  static func commit(at url: URL, oid: String) -> CommitDetail? {
    guard let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    var id = git_oid()
    guard git_oid_fromstr(&id, oid) == 0 else { return nil }
    var commit: OpaquePointer?
    guard git_commit_lookup(&commit, repo, &id) == 0, let commit else { return nil }
    defer { git_commit_free(commit) }
    guard let diff = commitDiff(repo, commit: commit) else { return nil }
    defer { git_diff_free(diff) }

    let deltas = Int(git_diff_num_deltas(diff))
    let counted = deltas <= commitFileCap
    var files: [CommitFile] = []
    for i in 0..<deltas {
      guard let delta = git_diff_get_delta(diff, i) else { continue }
      files.append(commitFile(delta, in: diff, at: i, counted: counted))
    }

    let summary = git_commit_summary(commit).map { String(cString: $0) } ?? ""
    let body = git_commit_body(commit).map { String(cString: $0) } ?? ""
    let author = git_commit_author(commit)?.pointee.name.map { String(cString: $0) } ?? ""
    return CommitDetail(
      oid: String(cString: git_oid_tostr_s(&id)),
      summary: summary,
      body: body.trimmingCharacters(in: .whitespacesAndNewlines),
      author: author,
      date: Date(timeIntervalSince1970: TimeInterval(git_commit_time(commit))),
      files: files,
      countsOmitted: !counted)
  }

  /// One file's diff, as the rows the tab draws — not as patch text.
  ///
  /// A row already knows which side it is on and which line number it carries there, which is
  /// what lets the gutter number both sides and the `+`/`-` column disappear into a coloured
  /// band. It also leaves `diff --git`, `index`, `---` and `+++` unbuilt: the section's header
  /// row says the path and the status, so those four lines per file would only say it again.
  struct FileDiff: Equatable {
    enum Kind: Equatable {
      case context, added, removed
    }
    enum Row: Equatable {
      /// A hunk's `@@ … @@` header, function context and all.
      case hunk(String)
      case line(old: Int?, new: Int?, kind: Kind, text: String)
    }
    /// Why there are no rows. The section still opens and says this, so a wall is one file wide
    /// rather than the whole commit's.
    enum Note: Equatable {
      case binary
      case tooLarge(lines: Int, bytes: Int)
      /// The commit no longer has that path — a list built before an amend, opened after it.
      case unreadable
    }
    var rows: [Row] = []
    var note: Note?
    /// The file's own text on each side, when it is text, small enough, and asked for. The colours
    /// in a diff come from parsing the *file*: a hunk starts mid-scope, so a grammar reading one
    /// alone gets its strings, comments and braces wrong at both ends.
    var newSource: String?
    var oldSource: String?
  }

  /// The diff of one path within `oid`, against the commit's first parent. `wantsSource` reads
  /// the two blobs the colouring needs — the caller leaves it off where no grammar covers the
  /// path, so a diff of something unhighlightable costs one patch and nothing else.
  static func fileDiff(at url: URL, oid: String, path: String, wantsSource: Bool) -> FileDiff? {
    guard let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    var id = git_oid()
    guard git_oid_fromstr(&id, oid) == 0 else { return nil }
    var commit: OpaquePointer?
    guard git_commit_lookup(&commit, repo, &id) == 0, let commit else { return nil }
    defer { git_commit_free(commit) }
    guard let diff = commitDiff(repo, commit: commit) else { return nil }
    defer { git_diff_free(diff) }

    for i in 0..<git_diff_num_deltas(diff) {
      guard let delta = git_diff_get_delta(diff, i) else { continue }
      let newPath = delta.pointee.new_file.path.map { String(cString: $0) }
      let oldPath = delta.pointee.old_file.path.map { String(cString: $0) }
      guard newPath == path || oldPath == path else { continue }
      var patch: OpaquePointer?
      guard git_patch_from_diff(&patch, diff, i) == 0, let patch else { return nil }
      defer { git_patch_free(patch) }
      var result = rows(of: patch)
      if wantsSource, result.note == nil {
        result.newSource = newPath.flatMap { source(repo, commit: commit, path: $0, new: true) }
        result.oldSource = oldPath.flatMap { source(repo, commit: commit, path: $0, new: false) }
      }
      return result
    }
    return nil
  }

  /// A commit against its first parent, renames folded back together. The caller frees it.
  private static func commitDiff(_ repo: OpaquePointer, commit: OpaquePointer) -> OpaquePointer? {
    var tree: OpaquePointer?
    guard git_commit_tree(&tree, commit) == 0, let tree else { return nil }
    defer { git_tree_free(tree) }
    var parentTree: OpaquePointer?
    var parent: OpaquePointer?
    if git_commit_parent(&parent, commit, 0) == 0, let parent {
      defer { git_commit_free(parent) }
      git_commit_tree(&parentTree, parent)
    }
    defer { if let parentTree { git_tree_free(parentTree) } }

    var options = git_diff_options()
    git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
    var diff: OpaquePointer?
    guard git_diff_tree_to_tree(&diff, repo, parentTree, tree, &options) == 0, let diff else {
      return nil
    }
    // Only where the diff is narrow enough for the similarity pass to be affordable — and a drop
    // that wide has nothing to find anyway.
    if git_diff_num_deltas(diff) <= commitFileCap {
      var find = git_diff_find_options()
      git_diff_find_options_init(&find, UInt32(GIT_DIFF_FIND_OPTIONS_VERSION))
      find.flags = UInt32(GIT_DIFF_FIND_RENAMES.rawValue)
      git_diff_find_similar(diff, &find)
    }
    return diff
  }

  /// One delta as a row: its path, its status, and — where the commit is narrow enough to pay for
  /// it — how many lines moved. `git_patch_from_diff` is what counts them, and it is also what
  /// tells the truth about a binary (the flag is set only once content has been looked at), so
  /// both answers come out of the one pass.
  private static func commitFile(
    _ delta: UnsafePointer<git_diff_delta>, in diff: OpaquePointer, at index: Int, counted: Bool
  ) -> CommitFile {
    let newPath = delta.pointee.new_file.path.map { String(cString: $0) } ?? ""
    let oldPath = delta.pointee.old_file.path.map { String(cString: $0) } ?? ""
    let status: CommitFile.Status
    switch delta.pointee.status {
    case GIT_DELTA_ADDED: status = .added
    case GIT_DELTA_DELETED: status = .deleted
    case GIT_DELTA_RENAMED: status = .renamed
    case GIT_DELTA_COPIED: status = .copied
    case GIT_DELTA_TYPECHANGE: status = .typeChanged
    default: status = .modified
    }
    var isBinary = delta.pointee.flags & UInt32(GIT_DIFF_FLAG_BINARY.rawValue) != 0
    var added: Int?
    var removed: Int?
    if counted {
      var patch: OpaquePointer?
      if git_patch_from_diff(&patch, diff, index) == 0, let patch {
        defer { git_patch_free(patch) }
        if let examined = git_patch_get_delta(patch) {
          isBinary = examined.pointee.flags & UInt32(GIT_DIFF_FLAG_BINARY.rawValue) != 0
        }
        var context = 0
        var additions = 0
        var deletions = 0
        if !isBinary, git_patch_line_stats(&context, &additions, &deletions, patch) == 0 {
          added = additions
          removed = deletions
        }
      }
    }
    let moved = status == .renamed || status == .copied
    return CommitFile(
      path: status == .deleted ? oldPath : newPath,
      oldPath: moved && oldPath != newPath ? oldPath : nil,
      status: status, added: added, removed: removed, isBinary: isBinary)
  }

  /// A patch's hunks and lines, or the note saying why they were not built.
  private static func rows(of patch: OpaquePointer) -> FileDiff {
    var result = FileDiff()
    if let delta = git_patch_get_delta(patch),
      delta.pointee.flags & UInt32(GIT_DIFF_FLAG_BINARY.rawValue) != 0
    {
      result.note = .binary
      return result
    }

    let hunks = git_patch_num_hunks(patch)
    var lines = 0
    for h in 0..<hunks {
      var hunk: UnsafePointer<git_diff_hunk>?
      var linesInHunk = 0
      guard git_patch_get_hunk(&hunk, &linesInHunk, patch, h) == 0 else { continue }
      lines += linesInHunk
    }
    // `git_patch_size` answers in bytes without building the text — which is the whole point,
    // since building it is the cost being refused.
    let bytes = Int(git_patch_size(patch, 1, 1, 0))
    guard lines <= filePatchLineCap, bytes <= filePatchByteCap else {
      result.note = .tooLarge(lines: lines, bytes: bytes)
      return result
    }

    result.rows.reserveCapacity(lines + Int(hunks))
    for h in 0..<hunks {
      var hunk: UnsafePointer<git_diff_hunk>?
      var linesInHunk = 0
      guard git_patch_get_hunk(&hunk, &linesInHunk, patch, h) == 0, let hunk else { continue }
      result.rows.append(.hunk(header(of: hunk.pointee)))
      for l in 0..<linesInHunk {
        var line: UnsafePointer<git_diff_line>?
        guard git_patch_get_line_in_hunk(&line, patch, h, l) == 0, let line else { continue }
        let text = content(of: line.pointee)
        switch UInt8(bitPattern: line.pointee.origin) {
        case UInt8(ascii: "+"):
          result.rows.append(
            .line(old: nil, new: Int(line.pointee.new_lineno), kind: .added, text: text))
        case UInt8(ascii: "-"):
          result.rows.append(
            .line(old: Int(line.pointee.old_lineno), new: nil, kind: .removed, text: text))
        case UInt8(ascii: " "):
          result.rows.append(
            .line(
              old: Int(line.pointee.old_lineno), new: Int(line.pointee.new_lineno),
              kind: .context, text: text))
        default:
          // `\ No newline at end of file`, and the binary markers — nothing a numbered row can
          // carry, and nothing a reader loses by not seeing.
          break
        }
      }
    }
    return result
  }

  /// A hunk's header, `@@ -12,7 +12,9 @@ func commit(…)` — a fixed C array, so it is read through
  /// its own storage rather than as a Swift tuple.
  private static func header(of hunk: git_diff_hunk) -> String {
    let text = withUnsafeBytes(of: hunk.header) { raw -> String in
      guard let base = raw.baseAddress else { return "" }
      return String(cString: base.assumingMemoryBound(to: CChar.self))
    }
    return text.trimmingCharacters(in: .newlines)
  }

  /// One diff line's text, without its newline: the row *is* the line, so the break is the
  /// document's to add.
  private static func content(of line: git_diff_line) -> String {
    guard let pointer = line.content, line.content_len > 0 else { return "" }
    var text = String(
      decoding: UnsafeRawBufferPointer(start: pointer, count: Int(line.content_len)),
      as: UTF8.self)
    if text.hasSuffix("\n") { text.removeLast() }
    if text.hasSuffix("\r") { text.removeLast() }
    return text
  }

  /// One side's whole file text out of a commit's tree — `new: false` reads the first parent's.
  private static func source(
    _ repo: OpaquePointer, commit: OpaquePointer, path: String, new: Bool
  ) -> String? {
    var tree: OpaquePointer?
    if new {
      guard git_commit_tree(&tree, commit) == 0 else { return nil }
    } else {
      var parent: OpaquePointer?
      guard git_commit_parent(&parent, commit, 0) == 0, let parent else { return nil }
      defer { git_commit_free(parent) }
      guard git_commit_tree(&tree, parent) == 0 else { return nil }
    }
    guard let tree else { return nil }
    defer { git_tree_free(tree) }

    var entry: OpaquePointer?
    guard git_tree_entry_bypath(&entry, tree, path) == 0, let entry else { return nil }
    defer { git_tree_entry_free(entry) }
    var blob: OpaquePointer?
    guard git_blob_lookup(&blob, repo, git_tree_entry_id(entry)) == 0, let blob else { return nil }
    defer { git_blob_free(blob) }
    let size = Int(git_blob_rawsize(blob))
    guard size > 0, size <= sourceByteCap, git_blob_is_binary(blob) == 0,
      let bytes = git_blob_rawcontent(blob)
    else { return nil }
    return String(decoding: UnsafeRawBufferPointer(start: bytes, count: size), as: UTF8.self)
  }

  /// Each delta of `diff` with its line counts — the same shape `changedFiles` reports, so a
  /// commit's files and a working tree's read alike.
  private static func fileStats(in diff: OpaquePointer) -> [ChangedFile] {
    var files: [ChangedFile] = []
    for i in 0..<git_diff_num_deltas(diff) {
      guard let delta = git_diff_get_delta(diff, i) else { continue }
      let path = delta.pointee.new_file.path.map { String(cString: $0) } ?? ""
      var added = 0
      var removed = 0
      var patch: OpaquePointer?
      if git_patch_from_diff(&patch, diff, i) == 0, let patch {
        var context = 0
        var additions = 0
        var deletions = 0
        if git_patch_line_stats(&context, &additions, &deletions, patch) == 0 {
          added = additions
          removed = deletions
        }
        git_patch_free(patch)
      }
      files.append(ChangedFile(path: path, added: added, removed: removed))
    }
    return files
  }

  // MARK: - Line-level changes (the gutter's change bars)

  /// One changed block between a base text and the current one, in both line spaces, carrying
  /// the lines themselves so the gutter can show what was replaced without asking git again.
  /// `oldLen == 0` is a pure addition (nothing removed to show); `newLen == 0` is a pure
  /// deletion, and its `newStart` is the line the removed text sat above.
  struct Hunk: Equatable {
    /// 0-based, in the base text.
    var oldStart = 0
    var oldLen = 0
    /// 0-based, in the current text.
    var newStart = 0
    var newLen = 0
    /// What the block reads as at the base, and what it reads as now.
    var oldLines: [String] = []
    var newLines: [String] = []
    /// Whether this exact change already sits in the index.
    var staged = false
  }

  /// What a file's gutter diffs against: its content at HEAD, and in the index. Read once per
  /// file (and again when git moves under it), so an edit re-diffs without touching the
  /// repository.
  struct FileBase: Equatable {
    var head: String?
    var index: String?

    var isEmpty: Bool { head == nil && index == nil }
  }

  /// One file's changes, line by line, for the gutter to draw.
  struct LineChanges: Equatable {
    enum Kind: Equatable {
      case added, modified
    }
    struct Bar: Equatable {
      var kind: Kind
      var staged: Bool
    }
    /// 1-based line → its change bar.
    var bars: [Int: Bar] = [:]
    /// Lines were deleted just below this 1-based line (0 = above the first) → whether that
    /// deletion is staged.
    var deletions: [Int: Bool] = [:]
    /// The blocks the bars came from, so a hover can show one.
    var hunks: [Hunk] = []
  }

  /// A file's base texts. `HEAD:<path>` for the committed side; the index entry's blob for the
  /// staged one. A file with no commit yet has neither, and the gutter stays empty rather than
  /// marking every line of a new file as added.
  static func fileBase(at url: URL, path: String) -> FileBase {
    guard let repo = openRepository(at: url) else { return FileBase() }
    defer { git_repository_free(repo) }
    return FileBase(head: headBlob(repo, path: path), index: indexBlob(repo, path: path))
  }

  private static func headBlob(_ repo: OpaquePointer, path: String) -> String? {
    var object: OpaquePointer?
    guard git_revparse_single(&object, repo, "HEAD:\(path)") == 0, let object else { return nil }
    defer { git_object_free(object) }
    guard git_object_type(object) == GIT_OBJECT_BLOB else { return nil }
    return blobText(object, path: path)
  }

  private static func indexBlob(_ repo: OpaquePointer, path: String) -> String? {
    var index: OpaquePointer?
    guard git_repository_index(&index, repo) == 0, let index else { return nil }
    defer { git_index_free(index) }
    guard var entry = git_index_get_bypath(index, path, 0)?.pointee else { return nil }
    var blob: OpaquePointer?
    guard git_blob_lookup(&blob, repo, &entry.id) == 0, let blob else { return nil }
    defer { git_blob_free(blob) }
    return blobText(blob, path: path)
  }

  /// A blob as a checkout would write it, not as the object database holds it. The gutter diffs
  /// this against the buffer, and the buffer is the file on disk — so a repository that stores
  /// LF and checks out CRLF (`*.bat text eol=crlf`, or `core.autocrlf`) had every line of a
  /// Windows batch file marked as modified the moment it was opened, while the ± beside it,
  /// which reads git's own filtered diff, rightly said nothing had changed. `git_blob_filter`
  /// runs exactly the filters the checkout ran, so the two readings agree again. Binary is
  /// answered before the filter rather than by it: the default flag makes `git_blob_filter`
  /// return success with an empty buffer for a binary blob, which would read as an empty file.
  private static func blobText(_ blob: OpaquePointer, path: String) -> String? {
    guard git_blob_is_binary(blob) == 0 else { return nil }
    var options = git_blob_filter_options()
    git_blob_filter_options_init(&options, UInt32(GIT_BLOB_FILTER_OPTIONS_VERSION))
    var buffer = git_buf()
    defer { git_buf_dispose(&buffer) }
    guard git_blob_filter(&buffer, blob, path, &options) == 0, let content = buffer.ptr else {
      return nil
    }
    return String(data: Data(bytes: content, count: buffer.size), encoding: .utf8)
  }

  /// The changed blocks between two texts, straight from libgit2 — `git_diff_buffers` diffs two
  /// strings with no repository behind them, which is what lets the gutter re-diff the *buffer*
  /// on every edit instead of only the file on disk.
  static func hunks(base: String, current: String) -> [Hunk] {
    guard base != current else { return [] }
    var collected: [Hunk] = []
    let old = Array(base.utf8)
    let new = Array(current.utf8)
    old.withUnsafeBufferPointer { oldBuffer in
      new.withUnsafeBufferPointer { newBuffer in
        var options = git_diff_options()
        git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
        // No context. git's default of three lines merges two changes that happen to sit near
        // each other into one hunk, and the gutter's unit is the change, not the neighbourhood:
        // merged, a staged edit and an unstaged one four lines apart would read as one block and
        // take one another's fill.
        options.context_lines = 0
        // Discarded deliberately: the closure's value is `git_diff_buffers`'s return code, and
        // there is nothing to do with a failure here — a diff that will not run leaves the
        // blocks empty, which is the same answer as a file with nothing changed in it.
        _ = withUnsafeMutablePointer(to: &collected) { payload in
          git_diff_buffers(
            oldBuffer.baseAddress, oldBuffer.count, nil,
            newBuffer.baseAddress, newBuffer.count, nil,
            &options, nil, nil,
            { _, header, payload in
              guard let header, let payload else { return 0 }
              // Seed the new-side anchor from the hunk header. For a block with nothing added
              // that is the whole answer: git numbers a pure deletion `+N,0`, meaning it sat
              // after line N — which is both the 1-based line above the gap and the 0-based
              // index of the line now below it, the same integer either way.
              payload.assumingMemoryBound(to: [Hunk].self).pointee.append(
                Hunk(newStart: Int(header.pointee.new_start)))
              return 0
            },
            { _, _, line, payload in
              guard let line, let payload else { return 0 }
              let hunks = payload.assumingMemoryBound(to: [Hunk].self)
              guard var hunk = hunks.pointee.last, let content = line.pointee.content else {
                return 0
              }
              let text =
                String(
                  data: Data(bytes: content, count: line.pointee.content_len), encoding: .utf8)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n")) ?? ""
              switch UInt8(bitPattern: line.pointee.origin) {
              case UInt8(ascii: "-"):
                if hunk.oldLines.isEmpty { hunk.oldStart = Int(line.pointee.old_lineno) - 1 }
                hunk.oldLines.append(text)
                hunk.oldLen += 1
              case UInt8(ascii: "+"):
                if hunk.newLines.isEmpty { hunk.newStart = Int(line.pointee.new_lineno) - 1 }
                hunk.newLines.append(text)
                hunk.newLen += 1
              default:
                return 0
              }
              hunks.pointee[hunks.pointee.count - 1] = hunk
              return 0
            }, payload)
        }
      }
    }
    return collected.filter { $0.oldLen > 0 || $0.newLen > 0 }
  }

  /// Which of `current`'s blocks are already staged: the change has to sit in the index
  /// *exactly* — same place in the base, same replacement text — or it is still working-tree
  /// only. A block staged and then edited again therefore reads unstaged, which is what it is.
  static func markStaged(_ current: [Hunk], against index: [Hunk]) -> [Hunk] {
    current.map { hunk in
      var hunk = hunk
      hunk.staged = index.contains {
        $0.oldStart == hunk.oldStart && $0.oldLen == hunk.oldLen && $0.newLines == hunk.newLines
      }
      return hunk
    }
  }

  /// The per-line bars a set of blocks draws as. A replaced run marks its whole new span as
  /// modified (any surplus removed lines fold into it, the way VS Code reads it), a block with
  /// nothing removed is an addition, and a block with nothing added is a deletion sitting on
  /// the boundary above the line that now follows it.
  static func lineChanges(from hunks: [Hunk]) -> LineChanges {
    var changes = LineChanges(hunks: hunks)
    for hunk in hunks {
      guard hunk.newLen > 0 else {
        changes.deletions[hunk.newStart] = hunk.staged
        continue
      }
      let kind: LineChanges.Kind = hunk.oldLen > 0 ? .modified : .added
      for line in hunk.newStart..<(hunk.newStart + hunk.newLen) {
        changes.bars[line + 1] = LineChanges.Bar(kind: kind, staged: hunk.staged)
      }
    }
    return changes
  }

  /// The gutter's whole reading for one file: the buffer against HEAD for what changed, the
  /// index against HEAD for what of it is staged.
  static func lineChanges(base: FileBase, current: String) -> LineChanges {
    guard let head = base.head else { return LineChanges() }
    let current = hunks(base: head, current: current)
    let staged = base.index.map { hunks(base: head, current: $0) } ?? []
    return lineChanges(from: markStaged(current, against: staged))
  }

  static func currentBranch(at url: URL) -> String? {
    guard let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    // A rebase replays onto a detached HEAD, whose shorthand is the literal "HEAD" — so a
    // worktree in the middle of one lost its name on the rail and in the top bar for as long as
    // the rebase ran. git knows which branch it is putting back; ask it.
    if git_repository_head_detached(repo) == 1, let branch = operation(in: repo)?.branch {
      return branch
    }
    // A repository with no commits yet has a HEAD naming a branch that does not exist, which
    // `git_repository_head` refuses — and the rail and the top bar then fell back to the
    // directory's name, reading `repo/repo`. The branch HEAD points at is still the answer.
    if git_repository_head_unborn(repo) == 1 { return unbornBranch(in: repo) }
    var head: OpaquePointer?
    guard git_repository_head(&head, repo) == 0, let head else { return nil }
    defer { git_reference_free(head) }
    guard let name = git_reference_shorthand(head) else { return nil }
    return String(cString: name)
  }

  /// The URL the checkout's `origin` remote fetches from, as configured — read from the config
  /// alone, nothing reached over the network. nil for a directory with no git, or no `origin`.
  static func originURL(at url: URL) -> String? {
    guard let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    var remote: OpaquePointer?
    guard git_remote_lookup(&remote, repo, "origin") == 0, let remote else { return nil }
    defer { git_remote_free(remote) }
    return git_remote_url(remote).map { String(cString: $0) }
  }

  private static func unbornBranch(in repo: OpaquePointer) -> String? {
    var head: OpaquePointer?
    guard git_reference_lookup(&head, repo, "HEAD") == 0, let head else { return nil }
    defer { git_reference_free(head) }
    guard let target = git_reference_symbolic_target(head) else { return nil }
    let name = String(cString: target)
    let prefix = "refs/heads/"
    return name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
  }

  /// Where this worktree's own git information actually lives — `rev-parse --git-dir`. For the
  /// main checkout that is the `.git` directory inside it, but a linked worktree's `.git` is a
  /// one-line pointer file and the real directory sits under the common dir
  /// (`…/.git/worktrees/<name>/`), holding that worktree's `HEAD` and `index`. Watching a
  /// worktree therefore takes more than watching the worktree; see `Workspace.syncWatchers()`.
  static func gitDirectory(at url: URL) -> URL? {
    guard let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    guard let path = git_repository_path(repo) else { return nil }
    return URL(fileURLWithPath: String(cString: path)).standardizedFileURL
  }

  /// The path every worktree of one repository has in common. Used as the repository's identity,
  /// with its last component as the display name. libgit2's common dir is `…/<main>/.git`, so
  /// its parent is that shared root — the same string `rev-parse --git-common-dir` produced.
  static func repository(at url: URL) -> String? {
    guard let repo = openRepository(at: url) else { return nil }
    defer { git_repository_free(repo) }
    guard let common = git_repository_commondir(repo) else { return nil }
    return URL(fileURLWithPath: String(cString: common))
      .deletingLastPathComponent().standardizedFileURL.path
  }

  /// The same identity, found by walking upward the way the CLI does. `git_repository_open`
  /// answers only at a root, which is all `repository(at:)`'s callers ever hand it — but an
  /// outside path (`hukan src/foo`, a `$EDITOR` file) arrives pointing anywhere inside a
  /// checkout, or inside a gitdir, and discovery is what `rev-parse` would have done there.
  /// nil where no repository contains the path.
  static func discoverRepository(containing url: URL) -> String? {
    var buf = git_buf()
    guard git_repository_discover(&buf, url.path, 0, nil) == 0 else { return nil }
    defer { git_buf_dispose(&buf) }
    guard let found = buf.ptr else { return nil }
    // Discovery answers the gitdir — `…/.git/`, or a linked worktree's under it — which
    // `repository(at:)` opens like any other handle and reads the common dir's parent from.
    return repository(at: URL(fileURLWithPath: String(cString: found)))
  }

  /// Every worktree of the repository — the main checkout first, then each linked one, the way
  /// `git worktree list` leads with the main worktree whichever one you opened. The main checkout
  /// is the common dir's parent; the linked ones come from git by name.
  ///
  /// The linked ones arrive in whatever order `git_worktree_list` reads `.git/worktrees/` in,
  /// which is the directory's and not the CLI's sort — so this is an enumeration and not an
  /// order. What the rail reads down is `Repository.add`'s.
  static func worktrees(at url: URL) -> [URL] {
    guard let repo = openRepository(at: url) else { return [] }
    defer { git_repository_free(repo) }

    var result: [URL] = []
    if let common = git_repository_commondir(repo) {
      let main = URL(fileURLWithPath: String(cString: common)).deletingLastPathComponent()
      result.append(main.standardizedFileURL)
    }
    var names = git_strarray()
    if git_worktree_list(&names, repo) == 0 {
      defer { git_strarray_dispose(&names) }
      for i in 0..<names.count {
        guard let name = names.strings[i] else { continue }
        var worktree: OpaquePointer?
        guard git_worktree_lookup(&worktree, repo, name) == 0, let worktree else { continue }
        defer { git_worktree_free(worktree) }
        if let path = git_worktree_path(worktree) {
          result.append(URL(fileURLWithPath: String(cString: path)).standardizedFileURL)
        }
      }
    }
    return result
  }

  /// Make a linked worktree for a side session (`start_session`'s `use_worktree`): a new branch
  /// `branch` cut from `base` — a local branch, or HEAD of the checkout at `url` when nil — checked
  /// out at `path`, registered under `name`. The one write hukan makes to a repository's worktrees,
  /// and made only on an agent's call: the desktop app makes the side session's checkout itself,
  /// and an agent told to `EnterWorktree` first would start its work where it was asked not to.
  /// Done in libgit2 like every other read, so the build stays free of a `git` it would run.
  /// Answers with the new worktree, or with why there is none.
  static func addWorktree(
    from url: URL, path: URL, name: String, branch: String, base: String?
  ) -> Result<URL, WorktreeError> {
    guard let repo = openRepository(at: url) else { return .failure(.init("not a git repository")) }
    defer { git_repository_free(repo) }
    func lastError(_ fallback: String) -> WorktreeError {
      .init(git_error_last().flatMap { $0.pointee.message.map { String(cString: $0) } } ?? fallback)
    }
    var object: OpaquePointer?
    let spec = base.map { "refs/heads/\($0)^{commit}" } ?? "HEAD^{commit}"
    guard git_revparse_single(&object, repo, spec) == 0, let object else {
      return .failure(.init(base.map { "no local branch named \($0)" } ?? "HEAD has no commit"))
    }
    defer { git_object_free(object) }
    var reference: OpaquePointer?
    guard git_branch_create(&reference, repo, branch, object, 0) == 0, let reference else {
      return .failure(lastError("could not create branch \(branch)"))
    }
    defer { git_reference_free(reference) }
    try? FileManager.default.createDirectory(
      at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    var options = git_worktree_add_options()
    git_worktree_add_options_init(&options, UInt32(GIT_WORKTREE_ADD_OPTIONS_VERSION))
    options.ref = reference
    var worktree: OpaquePointer?
    guard git_worktree_add(&worktree, repo, name, path.path, &options) == 0, let worktree else {
      let error = lastError("could not add the worktree at \(path.path)")
      // A branch nothing checks out is litter the failure would otherwise leave behind.
      git_branch_delete(reference)
      return .failure(error)
    }
    git_worktree_free(worktree)
    return .success(path.standardizedFileURL)
  }

  /// Whether the repository at `url` has a local branch called `name`.
  static func branchExists(_ name: String, at url: URL) -> Bool {
    guard let repo = openRepository(at: url) else { return false }
    defer { git_repository_free(repo) }
    var reference: OpaquePointer?
    guard git_branch_lookup(&reference, repo, name, GIT_BRANCH_LOCAL) == 0 else { return false }
    git_reference_free(reference)
    return true
  }

  struct WorktreeError: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  /// What git has underway in this worktree, if anything.
  ///
  /// The *kind* is `git_repository_state`, which is one read of the gitdir and no walk. The
  /// progress is read out of the gitdir's own files rather than through `git_rebase_open`,
  /// because that call opens a rebase in order to *drive* it — `git_rebase_next`, `commit`,
  /// `abort` — and hukan observes worktrees, it does not act on them. What it wants is the three
  /// numbers git already wrote down.
  ///
  /// Note the enum is not a label: git has run every rebase through the merge backend since 2.26,
  /// so it leaves an `interactive` marker in `rebase-merge/` even for a plain `git rebase main`
  /// — which makes libgit2 answer `REBASE_INTERACTIVE` for both. Saying "interactive rebase"
  /// because the enum did would be reporting git's plumbing rather than what is happening.
  private static func operation(in repo: OpaquePointer) -> Operation? {
    let kind: Operation.Kind
    switch git_repository_state_t(UInt32(git_repository_state(repo))) {
    case GIT_REPOSITORY_STATE_MERGE: kind = .merge
    case GIT_REPOSITORY_STATE_REVERT, GIT_REPOSITORY_STATE_REVERT_SEQUENCE: kind = .revert
    case GIT_REPOSITORY_STATE_CHERRYPICK, GIT_REPOSITORY_STATE_CHERRYPICK_SEQUENCE:
      kind = .cherryPick
    case GIT_REPOSITORY_STATE_BISECT: kind = .bisect
    case GIT_REPOSITORY_STATE_REBASE, GIT_REPOSITORY_STATE_REBASE_INTERACTIVE,
      GIT_REPOSITORY_STATE_REBASE_MERGE:
      kind = .rebase
    case GIT_REPOSITORY_STATE_APPLY_MAILBOX, GIT_REPOSITORY_STATE_APPLY_MAILBOX_OR_REBASE:
      kind = .applyMailbox
    default: return nil
    }

    // The worktree's own gitdir, which for a linked worktree is `…/.git/worktrees/<name>/` — the
    // same directory the watcher had to be taught about, so this state goes stale exactly as
    // rarely as the diffstat does.
    guard let path = git_repository_path(repo) else {
      return Operation(kind: kind, branch: nil, step: nil, total: nil)
    }
    let gitDirectory = URL(fileURLWithPath: String(cString: path))
    // Two layouts: the merge backend counts `msgnum` of `end`, the apply backend `next` of
    // `last`. Which one is running is which directory exists.
    for (directory, current, last) in [
      ("rebase-merge", "msgnum", "end"), ("rebase-apply", "next", "last"),
    ] {
      let base = gitDirectory.appendingPathComponent(directory)
      guard FileManager.default.fileExists(atPath: base.path) else { continue }
      func read(_ name: String) -> String? {
        try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)
          .trimmingCharacters(in: .whitespacesAndNewlines)
      }
      let branch = read("head-name").map {
        $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : $0
      }
      return Operation(
        kind: kind, branch: branch, step: read(current).flatMap(Int.init),
        total: read(last).flatMap(Int.init))
    }
    return Operation(kind: kind, branch: nil, step: nil, total: nil)
  }

  // MARK: - libgit2 plumbing

  /// Open the repository at `url`; the caller frees it with `git_repository_free`. nil when the
  /// directory carries no git information (the degenerate non-git case).
  private static func openRepository(at url: URL) -> OpaquePointer? {
    var repo: OpaquePointer?
    guard git_repository_open(&repo, url.path) == 0 else { return nil }
    return repo
  }

  /// The diff of `base`'s tree against the working tree with the index folded in — libgit2's
  /// stand-in for `git diff <base>`. The caller frees it with `git_diff_free`. nil when `base`
  /// has no tree yet (an unborn HEAD in a fresh repository), where `git diff HEAD` errored too.
  private static func headDiff(_ repo: OpaquePointer, base: String, paths: [String]? = nil)
    -> OpaquePointer?
  {
    var tree: OpaquePointer?
    guard git_revparse_single(&tree, repo, "\(base)^{tree}") == 0, let tree else { return nil }
    defer { git_object_free(tree) }
    var options = git_diff_options()
    git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
    // Untracked files are part of the change, and are the *only* thing a brand-new file is: a
    // diff without them made the file an agent had just written — or the files panel's own New
    // File — invisible everywhere hukan reads a change from, the tree included, until something
    // ran `git add`. `git diff HEAD` leaves them out and `git status` does not; this is the
    // second reading, since what hukan is answering is "what has moved in this worktree".
    // Recursing is what makes an untracked *directory* report its files rather than itself, and
    // the content flag is what gives those files line counts instead of 0/0. Ignored files stay
    // out, which is libgit2's default and the only part of this nobody wants changed.
    options.flags =
      UInt32(GIT_DIFF_INCLUDE_UNTRACKED.rawValue)
      | UInt32(GIT_DIFF_RECURSE_UNTRACKED_DIRS.rawValue)
      | UInt32(GIT_DIFF_SHOW_UNTRACKED_CONTENT.rawValue)
    // A pathspec is a list of fnmatch patterns by default, and libgit2 applies it by *filtering*
    // a diff it has already walked in full — neither of which is what a list of paths off
    // FSEvents wants. `DISABLE_PATHSPEC_MATCH` is both halves at once: the strings become literal
    // paths (a file actually named `g[a].txt` matches itself, and nothing else), and libgit2
    // hands them to the two iterators as a pathlist, so the working tree is walked only where
    // they point. Without the flag a narrowed read costs what the whole one costs.
    var spec = (paths ?? []).map { strdup($0) }
    defer {
      for path in spec { free(path) }
    }
    if !spec.isEmpty { options.flags |= UInt32(GIT_DIFF_DISABLE_PATHSPEC_MATCH.rawValue) }
    var diff: OpaquePointer?
    var result: Int32 = -1
    spec.withUnsafeMutableBufferPointer { buffer in
      if let strings = buffer.baseAddress {
        options.pathspec = git_strarray(strings: strings, count: buffer.count)
      }
      result = git_diff_tree_to_workdir_with_index(&diff, repo, tree, &options)
    }
    guard result == 0 else { return nil }
    return diff
  }

  /// The index against the working tree — the unstaged half of a file's changes. The caller
  /// frees it with `git_diff_free`.
  private static func indexToWorkdirDiff(_ repo: OpaquePointer) -> OpaquePointer? {
    var options = git_diff_options()
    git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
    var diff: OpaquePointer?
    guard git_diff_index_to_workdir(&diff, repo, nil, &options) == 0 else { return nil }
    return diff
  }

}
