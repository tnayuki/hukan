import Foundation

/// A skill is identified by the path the server supplied for this checkout. Names alone
/// are ambiguous when a repository and a plugin both define the same skill.
struct CodexSkill: Equatable {
  let name: String
  let path: String
  let description: String

  static func list(_ response: CodexServer.Object, at directory: URL) -> [Self]? {
    typealias Object = CodexServer.Object
    let root = directory.standardizedFileURL.resolvingSymlinksInPath().path
    guard let entries = response["data"] as? [Object],
      let entry = entries.first(where: {
        guard let cwd = $0["cwd"] as? String, cwd.hasPrefix("/") else { return false }
        return URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path == root
      }),
      let skills = entry["skills"] as? [Object]
    else { return nil }
    var names = Set<String>()
    return skills.compactMap { skill in
      guard skill["enabled"] as? Bool == true, let name = skill["name"] as? String,
        !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "$" }),
        let path = skill["path"] as? String, !path.isEmpty, names.insert(name).inserted
      else { return nil }
      let info = skill["interface"] as? Object
      let description =
        (info?["shortDescription"] ?? skill["shortDescription"]) as? String
        ?? skill["description"] as? String ?? ""
      return CodexSkill(name: name, path: path, description: description)
    }
  }
}

/// Listing and reading do not acquire the thread. Only a send or an explicit start may resume it.
enum CodexCatalog {
  typealias Object = CodexServer.Object
  struct ModelSource: Equatable {
    let provider: String
    let model: String?
  }

  struct Entry {
    let thread: CodexThread
    let updated: Date
    let instructed: Date?
    let hasName: Bool
    var modelSource: ModelSource?
    var archived = false
  }

  /// Fetch the complete roster before publishing it. A stopped thread's
  /// provider can differ from the window reader's configured default.
  static func models(
    server: CodexServer, provider: String? = nil, done: @escaping ([AgentModel]?) -> Void
  ) {
    var models: [AgentModel] = []
    var cursors = Set<String>()
    func page(_ cursor: String?) {
      var params: Object = [:]
      params["modelProvider"] = provider
      params["cursor"] = cursor
      server.request("model/list", params) { result in
        guard case .success(let response) = result, let data = response["data"] as? [Object]
        else { return done(nil) }
        for item in data {
          guard let value = item["model"] as? String, !value.isEmpty,
            item["hidden"] as? Bool != true
          else { continue }
          // An unreadable entry must not turn a partial list into grounds
          // for dropping the person's selected effort.
          let efforts: [String]? = (item["supportedReasoningEfforts"] as? [Object]).flatMap {
            entries in
            let ids = entries.compactMap { $0["reasoningEffort"] as? String }
            return ids.count == entries.count && !ids.contains("") ? ids : nil
          }
          models.append(
            AgentModel(
              value: value, displayName: item["displayName"] as? String ?? value,
              resolvedModel: value, supportedEfforts: efforts,
              isDefault: item["isDefault"] as? Bool,
              defaultEffort: item["defaultReasoningEffort"] as? String))
        }
        guard let next = response["nextCursor"] as? String else { return done(models) }
        guard !next.isEmpty, cursors.insert(next).inserted else { return done(nil) }
        page(next)
      }
    }
    page(nil)
  }

  static func list(
    server: CodexServer, roots: Set<String>, done: @escaping ([Entry]?) -> Void
  ) {
    guard !roots.isEmpty else { return done([]) }
    // The terminal can report "vscode" when served by the Codex daemon.
    // Exclude one-shot exec jobs and their automated reviews from the rail.
    let sources = ["cli", "vscode", "appServer"]
    var ids = Set<String>()
    var entries: [Entry] = []
    var cursors = Set<String>()
    let directories = roots.sorted()
    // One answer holds either the archived threads or the others, never both.
    func page(_ cursor: String?, archived: Bool) {
      var params: Object = [
        "cwd": directories, "sourceKinds": sources, "currentAccountOnly": true,
        "archived": archived, "useStateDbOnly": true, "modelProviders": [String](),
        "limit": 100, "sortKey": "updated_at",
      ]
      params["cursor"] = cursor
      server.request("thread/list", params) { reply in
        guard case .success(let value) = reply, let threads = value["data"] as? [Object]
        else { return done(nil) }
        for item in threads {
          guard let id = item["id"] as? String, !id.isEmpty,
            let cwd = item["cwd"] as? String, roots.contains(cwd),
            let source = item["source"] as? String, sources.contains(source),
            item["ephemeral"] as? Bool != true, item["parentThreadId"] as? String == nil,
            item["threadSource"] as? String != "tui_side_chat",
            item["threadSource"] as? String != "hukan-side-chat",
            item["threadSource"] as? String != "subagent",
            item["attachedToThreadId"] as? String == nil, ids.insert(id).inserted
          else { continue }
          let name = (item["name"] as? String).map(ClaudeSessionStore.titleLine)
          let preview = (item["preview"] as? String).map(ClaudeSessionStore.titleLine)
          let title = [name, preview].compactMap { $0 }.first { !$0.isEmpty }
          let thread = CodexThread(id: id, cwd: cwd, path: item["path"] as? String, title: title)
          let updated = (item["updatedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
          let instructed = (item["recencyAt"] as? Double).map(Date.init(timeIntervalSince1970:))
          let modelSource = (item["modelProvider"] as? String).map {
            ModelSource(provider: $0, model: item["model"] as? String)
          }
          entries.append(
            Entry(
              thread: thread, updated: updated ?? .distantPast,
              instructed: instructed, hasName: name?.isEmpty == false,
              modelSource: modelSource, archived: archived)
          )
        }
        guard let next = value["nextCursor"] as? String else {
          guard !archived else { return done(entries) }
          cursors.removeAll()
          return page(nil, archived: true)
        }
        guard !next.isEmpty, cursors.insert(next).inserted else { return done(nil) }
        page(next, archived: archived)
      }
    }
    page(nil, archived: false)
  }

  /// A different server reports notLoaded even for a live thread. On macOS F_GETLK sees
  /// Codex's exclusive writer lock without acquiring it. A crash leaves an unlocked file.
  static func hasWriter(_ file: URL) -> Bool {
    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var lock = flock()
    lock.l_type = Int16(F_RDLCK)
    lock.l_whence = Int16(SEEK_SET)
    return fcntl(fd, F_GETLK, &lock) == 0 && lock.l_type == F_WRLCK
  }

  static func writers(in directory: URL) -> Set<String> {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return Set(
      names.compactMap { file in
        guard file.hasSuffix(".lock"), !file.hasPrefix("."),
          hasWriter(directory.appendingPathComponent(file))
        else { return nil }
        return String(file.dropLast(5))
      })
  }
}
