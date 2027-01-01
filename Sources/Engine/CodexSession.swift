import Foundation

/// The two sandbox levels offered by hukan. Escalation still needs the person's approval.
/// What the composer offers a Codex session: a sandbox, and who is asked when something has to
/// leave it.
enum CodexSandbox: String, CaseIterable {
  case workspaceWrite = "workspace-write"
  /// The same sandbox, with Codex's own reviewer deciding the escalations instead of the person.
  case autoReview = "workspace-write-auto-review"
  case readOnly = "read-only"

  /// The one an agent asked for by name. Handing the decisions to the reviewer is the person's to
  /// choose, so no agent can name it; a session started by one that has it inherits it.
  init?(agentChoice raw: String) {
    guard let choice = Self.agentChoices.first(where: { $0.rawValue == raw }) else { return nil }
    self = choice
  }
  static let agentChoices: [CodexSandbox] = [.workspaceWrite, .readOnly]

  /// Whichever of the two leaves less to happen unasked.
  func narrower(_ other: CodexSandbox) -> CodexSandbox {
    [.readOnly, .workspaceWrite].first { $0 == self || $0 == other } ?? self
  }

  var label: String {
    switch self {
    case .workspaceWrite: "Workspace write"
    case .autoReview: "Workspace write, auto-review"
    case .readOnly: "Read-only sandbox"
    }
  }

  /// Codex's `SandboxMode`.
  var mode: String {
    self == .readOnly ? Self.readOnly.rawValue : Self.workspaceWrite.rawValue
  }

  /// Codex's `ApprovalsReviewer`.
  var reviewer: String { self == .autoReview ? "auto_review" : "user" }

  var policy: [String: Any] {
    switch self {
    case .readOnly: return ["type": "readOnly", "networkAccess": false]
    case .workspaceWrite, .autoReview:
      return [
        "type": "workspaceWrite", "writableRoots": [String](), "networkAccess": false,
        "excludeTmpdirEnvVar": false, "excludeSlashTmp": false,
      ]
    }
  }
}

/// A row has a stable hukan id before Codex assigns a thread. In particular the sessionId
/// in a Codex response can name a whole tree of threads. Only thread.id is resumable.
struct CodexThread: Codable, Equatable {
  let id: String
  var cwd: String
  var path: String?
  var title: String?
}

/// A single thread and its one writer. Browsing a saved thread does not acquire the writer.
final class CodexSession: SessionRunner {
  typealias Object = CodexServer.Object
  struct Fork {
    let threadID: String
    var through: String?
    var before: String?
  }

  var sideFork: Fork? {
    guard let thread, let turnID, !stopping, !interrupted else { return nil }
    return Fork(threadID: thread.id, before: turnID)
  }

  let server: CodexServer
  private let directory: URL
  private let sideChat: Bool
  private var thread: CodexThread?
  private var move: Move?
  private var turnID: String?
  /// Freeze the model when submitting. A picker change while we stream
  /// applies to the next turn, even before this one's start reply arrives.
  private var resolvedModel: String?
  private var readingModels = false
  /// What "Default" means on this thread. Codex keeps a turn's model and effort for the turns
  /// after it, so leaving them out after an override keeps the override; "Default" is therefore
  /// sent as these. Read off a fresh thread's reply when hukan named no model — a resumed or
  /// forked one reports what its last turn ran on, which may be an override — else off the
  /// catalog of the thread's own provider.
  private var baseModel: String?
  private var baseEffort: String?
  private var provider: String?
  private var configRead = false
  private var catalog: [AgentModel] = []
  var defaultModel: String? { baseModel }
  private(set) var turnModel: String?
  private(set) var turnSandbox = CodexSandbox.readOnly
  /// The notification can precede the reply, even by an entire turn. Only the matching
  /// submission can claim that reply. An exit also needs to recover unacknowledged input.
  private var openingTurn: UUID?
  private(set) var isCompacting = false
  private var unconfirmed: [Submission] = []
  private var interrupted = false
  private var stopping = false
  private var unsent: [Submission] = []
  private var patches: [String: [Object]] = [:]
  private var children = CodexSubagents()
  private var checkingChildren = false
  private var childRevision = 0
  private var usesChatGPT = false
  private var usage = CodexUsage()
  private var lastUsageRead: Date?
  private var usageReadID: UUID?
  private var costReadID: UUID?
  private var updatesDuringRead = CodexUsage()

  private struct Move {
    let id = UUID()
    let path: String
    let completion: (WorkingDirectoryChange?) -> Void
  }

  private struct Submission {
    let id = UUID()
    let text: String
    let attachments: [Attachment]
    let isReport: Bool
    /// A command the person typed after `!`, run with `thread/shellCommand` rather than sent.
    var isShell = false
    /// Side sessions' notes the model is to read with this message (`carriedReports`).
    var reports: CarriedReports?
  }

  /// Notes to put in the thread's history, and who to tell whether Codex took them.
  struct CarriedReports {
    /// Asked for as they go in, since a session may have left meanwhile: nil when none remain.
    let text: () -> String?
    let settled: (_ taken: Bool) -> Void
  }

  /// What goes in the thread ahead of the next message sent, starting no turn.
  var carriedReports: CarriedReports?

  var model = "default"
  var effort = "default"
  var sandbox = CodexSandbox.workspaceWrite
  var skills: [CodexSkill] = []
  var onReady: ((CodexThread, String?) -> Void)?
  var onModels: (([AgentModel]) -> Void)?
  /// What Default resolves to, once known — the model the next Default turn runs on.
  var onDefaultModel: ((String) -> Void)?
  var onUsage: ((CodexUsage) -> Void)?
  var onCost: ((CodexCostReport?) -> Void)?
  var onLoginRequired: (() -> Void)?
  var onFailure: ((String) -> Void)?
  /// `shell` marks a `!` command's line (`text` is the command), which goes back as one.
  var onRejected:
    (
      (
        _ text: String, _ attachments: [Attachment], _ message: String, _ steering: Bool,
        _ shell: Bool
      )
        -> Void
    )?
  var onEvent: ((_ method: String, _ params: Object) -> Void)?
  var onSubagents: (([CodexSubagents.Agent]) -> Void)?
  var onDecision: ((CodexDecision) -> Void)?
  var onTool: ((String, HukanMCP.Call, @escaping (HukanMCP.Outcome) -> Void) -> Void)?
  var onExit: ((Int32) -> Void)?

  init(directory: URL, process: Process = Process(), sideChat: Bool = false) {
    self.directory = directory
    self.sideChat = sideChat
    if sideChat { sandbox = .readOnly }
    server = CodexServer(directory: directory, process: process)
  }

  func start(resume: CodexThread?, fork: Fork?) throws {
    server.onExit = { [weak self] status in
      guard let self else { return }
      self.stopping = true
      self.endForkLift()
      self.recoverUnsent()
      self.finishMove(.rejected(reason: "stopped", message: "Codex stopped during the move."))
      self.onExit?(status)
    }
    server.onMessage = { [weak self] method, params, id in
      self?.receive(method, params, id: id)
    }
    try server.start { [weak self] result in
      guard let self, !self.stopping else { return }
      if case .failure(let failure) = result { return self.fail(failure.message) }
      self.server.request("account/read", ["refreshToken": false]) { [weak self] result in
        guard let self, !self.stopping else { return }
        switch result {
        case .failure(let failure): self.fail(failure.message)
        case .success(let account):
          self.usesChatGPT = (account["account"] as? Object)?["type"] as? String == "chatgpt"
          if !self.usesChatGPT { self.onUsage?(CodexUsage()) }
          if account["requiresOpenaiAuth"] as? Bool == true && account["account"] is NSNull {
            self.onLoginRequired?()
            self.terminate()
            return
          }
          if self.sideChat {
            guard let fork, resume == nil else {
              return self.fail("Missing the parent conversation.")
            }
            self.openAside(fork)
          } else {
            self.open(resume: resume, fork: fork)
          }
        }
      }
    }
  }

  private func openAside(_ fork: Fork) {
    server.request("config/read", ["cwd": directory.path, "includeLayers": false]) {
      [weak self] result in
      guard let self, !self.stopping else { return }
      guard case .success(let response) = result, let config = response["config"] as? Object else {
        return self.fail("Could not isolate tools for the Codex side chat.")
      }
      let servers = config["mcp_servers"] as? Object ?? [:]
      let overrides: Object = [
        "mcp_servers": servers.mapValues { _ in ["enabled": false] },
        "features": ["plugins": false, "apps": false, "multi_agent": false, "hooks": false],
        "web_search": "disabled", "history": ["persistence": "none"],
      ]
      self.open(resume: nil, fork: fork, asideConfig: overrides)
    }
  }

  /// `unarchived` is the second try, after `liftArchive`: true when the thread was archived until
  /// then, false when that was not what stood in the way.
  private func open(
    resume: CodexThread?, fork: Fork?, asideConfig: Object? = nil, unarchived: Bool? = nil
  ) {
    // Never inherit a Claude permission mode. Escalations come back to this window, unless the
    // person gave them to Codex's reviewer.
    var params: Object = [
      "cwd": directory.path, "approvalPolicy": "on-request", "approvalsReviewer": sandbox.reviewer,
      "sandbox": sandbox.mode,
    ]
    if model != "default" { params["model"] = model }
    let named = model != "default"
    let method: String
    if let fork {
      method = "thread/fork"
      params["threadId"] = fork.threadID
      params["lastTurnId"] = fork.through
      params["beforeTurnId"] = fork.before
      params["excludeTurns"] = true
      if let asideConfig {
        params["ephemeral"] = true
        params["approvalPolicy"] = "never"
        params["approvalsReviewer"] = CodexSandbox.readOnly.reviewer
        params["sandbox"] = CodexSandbox.readOnly.mode
        params["threadSource"] = "hukan-side-chat"
        params["config"] = asideConfig
        params["developerInstructions"] =
          "Answer the question from the conversation in a temporary, read-only side chat. "
          + "Do not carry out the parent task or call tools."
      }
    } else if let resume {
      method = "thread/resume"
      params["threadId"] = resume.id
      params["excludeTurns"] = true
    } else {
      method = "thread/start"
      params["dynamicTools"] = CodexTools.definitions
    }
    server.request(method, params) { [weak self] result in
      guard let self, !self.stopping else { return }
      if unarchived != nil { self.endForkLift() }
      switch result {
      case .failure(let failure):
        guard unarchived == nil, let id = resume?.id ?? fork?.threadID else {
          return self.fail(failure.message)
        }
        if fork != nil { self.beginForkLift(id) }
        self.liftArchive(id) { [weak self] lifted in
          guard let self else { return }
          self.forkLift?.lifted = lifted
          guard !self.stopping else { return }
          if !lifted { self.endForkLift() }
          // A resume is tried again either way: the window's reader may have just unarchived it.
          guard lifted || resume != nil else { return self.fail(failure.message) }
          self.open(resume: resume, fork: fork, asideConfig: asideConfig, unarchived: lifted)
        }
      case .success(let response):
        guard let payload = response["thread"] as? Object,
          let id = payload["id"] as? String, !id.isEmpty,
          resume == nil || id == resume?.id, id != fork?.threadID
        else { return self.fail("Codex returned an unexpected thread.") }
        if self.sideChat {
          guard payload["ephemeral"] as? Bool == true,
            payload["path"] == nil || payload["path"] is NSNull,
            response["approvalPolicy"] as? String == "never",
            let policy = response["sandbox"] as? Object, policy["type"] as? String == "readOnly",
            policy["networkAccess"] as? Bool == false
          else { return self.fail("Codex could not open a temporary read-only side chat.") }
        }
        let thread = CodexThread(
          id: id, cwd: self.directory.path, path: payload["path"] as? String ?? resume?.path,
          title: payload["name"] as? String ?? resume?.title)
        let model = response["model"] as? String
        self.provider = response["modelProvider"] as? String
        if !named, method == "thread/start", let model, !model.isEmpty {
          self.baseModel = model
          self.baseEffort = response["reasoningEffort"] as? String
        }
        if self.sideChat {
          self.verifyAside(thread, model: model)
        } else {
          self.ready(thread, model: model)
        }
      }
    }
  }

  /// A fork only reads the archived thread, so it goes back where the person put it. That is not
  /// left to this process, which can be stopped at any point of it: the window holding the thread
  /// is told before it is touched and again once it may be put back (`Workspace.forkLiftChanged`).
  static let forkLiftChanged = Notification.Name("CodexForkLiftChanged")
  struct ForkLift {
    let threadID: String
    var lifted = false
    var ended = false
  }
  private var forkLift: ForkLift?

  private func beginForkLift(_ id: String) {
    let lift = ForkLift(threadID: id)
    forkLift = lift
    NotificationCenter.default.post(name: Self.forkLiftChanged, object: lift)
  }

  private func endForkLift() {
    guard var lift = forkLift else { return }
    forkLift = nil
    lift.ended = true
    NotificationCenter.default.post(name: Self.forkLiftChanged, object: lift)
  }

  /// Codex neither resumes nor forks an archived thread, whoever archived it. Asked only once it
  /// has refused, and answered false for a thread that was not archived.
  private func liftArchive(_ id: String, done: @escaping (Bool) -> Void) {
    server.request("thread/unarchive", ["threadId": id]) { result in
      if case .success = result { done(true) } else { done(false) }
    }
  }

  /// A configured server can survive an empty override. Check the actual
  /// inventory on the fork before handing over even the first question.
  private func verifyAside(
    _ thread: CodexThread, model: String?, cursor: String? = nil, seen: Set<String> = []
  ) {
    var params: Object = ["threadId": thread.id, "detail": "toolsAndAuthOnly"]
    params["cursor"] = cursor
    server.request("mcpServerStatus/list", params) { [weak self] result in
      guard let self, !self.stopping else { return }
      guard case .success(let response) = result, let servers = response["data"] as? [Object],
        servers.allSatisfy({
          $0["runtimeStatus"] as? String == "disabled" && ($0["tools"] as? Object)?.isEmpty == true
        })
      else { return self.fail("Codex could not disable external tools for the side chat.") }
      if let next = response["nextCursor"] as? String {
        guard !next.isEmpty, !seen.contains(next) else {
          return self.fail("Could not verify side chat tools.")
        }
        return self.verifyAside(thread, model: model, cursor: next, seen: seen.union([next]))
      }
      self.ready(thread, model: model)
    }
  }

  private func ready(_ thread: CodexThread, model: String?) {
    self.thread = thread
    resolvedModel = model
    readingModels = !sideChat
    onReady?(thread, model)
    guard !stopping else { return }
    submit()
    guard !sideChat else { return }
    readDefaults(cwd: thread.cwd) { [weak self] in
      guard let self, !self.stopping else { return }
      CodexCatalog.models(server: self.server, provider: self.provider) { [weak self] models in
        guard let self, !self.stopping else { return }
        if let models {
          self.catalog = models
          // Only when the configuration was read and named no model: a failed read says nothing,
          // and the catalog's default need not be the configured one.
          if self.baseModel == nil, self.configRead,
            let fallback = models.first(where: { $0.isDefault == true })
          {
            self.baseModel = fallback.value
          }
          if self.baseEffort == nil, let base = self.baseModel {
            self.baseEffort = models.first(where: { $0.matches(base) })?.defaultEffort
          }
        }
        // Before the roster, so its effort check reads the model the next turn runs on; and
        // whether or not the catalog came back, since that turn runs on it either way.
        if let base = self.baseModel { self.onDefaultModel?(base) }
        if let models { self.onModels?(models) }
        self.readingModels = false
        self.submit()
      }
    }
    refreshUsage()
  }

  /// A resumed or forked thread reports its last turn's model, not the configured one, so the
  /// configuration as seen from the checkout says what Default is. The catalog's own default is
  /// only the last resort: it need not be what the configuration picks.
  private func readDefaults(cwd: String, then: @escaping () -> Void) {
    guard baseModel == nil else { return then() }
    server.request("config/read", ["cwd": cwd]) { [weak self] result in
      guard let self else { return }
      // Each read on its own: an effort may be configured with no model, and is still the one a
      // fresh thread would run at.
      if case .success(let response) = result, let config = response["config"] as? Object,
        (config["model_provider"] as? String).map({ $0 == self.provider }) ?? true
      {
        self.configRead = true
        if let model = config["model"] as? String, !model.isEmpty { self.baseModel = model }
        if let effort = config["model_reasoning_effort"] as? String, !effort.isEmpty {
          self.baseEffort = effort
        }
      }
      then()
    }
  }

  /// The server may need a network read for this. Coalesce bursts of window reloads,
  /// and let live notifications keep the numbers current while a turn runs.
  func refreshUsage(force: Bool = false) {
    guard usesChatGPT, let thread, !stopping, usageReadID == nil else { return }
    if !force, let lastUsageRead, Date().timeIntervalSince(lastUsageRead) < 60 { return }
    let id = UUID()
    usageReadID = id
    lastUsageRead = Date()
    CodexUsage.read(from: server, threadID: thread.id) { [weak self] answer in
      guard let self, !self.stopping, self.usageReadID == id else { return }
      self.usageReadID = nil
      if var answer {
        // The reply can be older than a notification that overtook it on the pipe.
        answer.merge(self.updatesDuringRead)
        self.usage = answer
        self.onUsage?(answer)
      }
      self.updatesDuringRead = CodexUsage()
    }
  }

  private func accountChanged(_ params: Object) {
    let mode = params["authMode"] as? String
    usesChatGPT = mode == "chatgpt" || mode == "chatgptAuthTokens"
    usageReadID = nil
    costReadID = nil
    updatesDuringRead = CodexUsage()
    if !usesChatGPT || params["reason"] as? String != "workspaceRoutingReady" {
      usage = CodexUsage()
      onUsage?(usage)
      onCost?(nil)
    }
    refreshUsage(force: true)
  }

  private func refreshCost() {
    guard usesChatGPT, !sideChat, !stopping, let thread, let onCost else { return }
    let id = UUID()
    costReadID = id
    CodexCostReport.read(from: server, threadID: thread.id) { [weak self] report in
      guard let self, !self.stopping, self.costReadID == id else { return }
      self.costReadID = nil
      if let report { onCost(report) }
    }
  }

  private func fail(_ message: String) {
    onFailure?(message)
    terminate()
  }

  func renameSession(to title: String, completion: @escaping (Bool) -> Void) {
    guard let thread else { return completion(false) }
    server.request("thread/name/set", ["threadId": thread.id, "name": title]) { result in
      if case .success = result { completion(true) } else { completion(false) }
    }
  }

  /// A sample reads the loaded conversation at a particular turn. It never
  /// appends the title request or an assistant reply to that conversation.
  func suggestTitle(through turn: String, completion: @escaping (String?) -> Void) {
    guard let thread, isThreadIdle else { return completion(nil) }
    let prompt =
      "Suggest a short title for this conversation in the user's language. "
      + "Return only the title, one line of at most 60 characters, without quotes or markup."
    server.request(
      "thread/sample",
      [
        "threadId": thread.id, "expectedTurnId": turn, "disableMcp": true, "prompt": prompt,
      ]
    ) { [weak self] response in
      guard let self, self.isThreadIdle, self.thread?.id == thread.id,
        case .success(let sample) = response, sample["sourceTurnId"] as? String == turn,
        let text = sample["text"] as? String
      else { return completion(nil) }
      let title = ClaudeSessionStore.titleLine(from: text)
      completion(title.isEmpty ? nil : title)
    }
  }

  var isThreadIdle: Bool {
    thread != nil && !stopping && move == nil && openingTurn == nil && turnID == nil
      && unsent.isEmpty
  }

  /// The RPC is acknowledged with an empty object. Only turn/started supplies
  /// the id, and it may arrive before the acknowledgement.
  func compact() {
    guard let thread, isThreadIdle, !sideChat else { return }
    let opening = UUID()
    openingTurn = opening
    turnModel = resolvedModel
    isCompacting = true
    let reject: (String) -> Void = { [weak self] message in
      guard let self, self.openingTurn == opening, !self.stopping else { return }
      self.openingTurn = nil
      self.isCompacting = false
      self.interrupted = false
      self.onEvent?("compact/failed", ["message": message])
      self.submit()
    }
    server.request("thread/compact/start", ["threadId": thread.id]) { [weak self] reply in
      guard let self, self.openingTurn == opening else { return }
      if case .failure(let error) = reply { return reject(error.message) }
      DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
        reject("Codex did not start compaction.")
      }
    }
  }

  /// Codex can accept a nonexistent cwd. Check it first, then keep the writer and
  /// change the thread's default environment without sending a turn.
  func setWorkingDirectory(
    _ path: String, trustedDirectory: String? = nil,
    completion: @escaping (WorkingDirectoryChange?) -> Void
  ) {
    guard let thread, isThreadIdle else {
      return completion(.rejected(reason: "busy", message: "Codex is not ready to move."))
    }
    var isDirectory: ObjCBool = false
    guard path.hasPrefix("/"),
      FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      return completion(.rejected(reason: "not_found", message: "Directory not found: \(path)"))
    }
    let request = Move(path: path, completion: completion)
    move = request
    server.request("thread/settings/update", ["threadId": thread.id, "cwd": path]) {
      [weak self] result in
      guard let self, self.move?.id == request.id else { return }
      switch result {
      case .failure(let error):
        self.finishMove(.rejected(reason: "codex", message: error.message))
      case .success:
        // The empty reply can precede the change. Give the settings notification
        // time to arrive before falling back to a metadata-only read.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
          self?.checkMove(request.id)
        }
      }
    }
  }

  private func checkMove(_ id: UUID) {
    guard move?.id == id, let thread else { return }
    server.request("thread/read", ["threadId": thread.id, "includeTurns": false]) {
      [weak self] reply in
      guard let self, self.move?.id == id else { return }
      if case .success(let response) = reply, let saved = response["thread"] as? Object,
        saved["id"] as? String == thread.id, self.confirmMove(saved["cwd"] as? String)
      {
        return
      }
      self.finishMove(
        .rejected(reason: "unconfirmed", message: "Codex did not confirm the new folder."))
    }
  }

  @discardableResult
  private func confirmMove(_ cwd: String?) -> Bool {
    guard let move, let cwd, cwd.hasPrefix("/"),
      cwd == move.path
        || URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
          == URL(fileURLWithPath: move.path).resolvingSymlinksInPath().path
    else { return false }
    thread?.cwd = cwd
    finishMove(.moved(path: cwd, changed: true, transcriptRelocated: true))
    return true
  }

  private func finishMove(_ change: WorkingDirectoryChange) {
    guard let move else { return }
    self.move = nil
    move.completion(change)
    // An instruction typed while moving is for the destination. On failure
    // return it for explicit review instead of running it in the old checkout.
    if case .moved = change {
      submit()
    } else {
      let held = unsent
      unsent = []
      returnToQueue(held, message: "Message held because the session did not move.")
      if held.contains(where: \.isReport) {
        onEvent?("turn/completed", ["turn": ["status": "failed"]])
      }
    }
  }

  func send(_ text: String, attachments: [Attachment]) {
    var submission = Submission(text: text, attachments: attachments, isReport: false)
    submission.reports = carriedReports
    carriedReports = nil
    unsent.append(submission)
    submit()
  }

  /// Run a command the person typed after `!` in the thread's checkout. Codex opens a turn of its
  /// own for it — no model call — streams the output as a `commandExecution` item whose source is
  /// `userShell`, and files the result in the thread, where the model reads it with the next
  /// message. It runs outside the sandbox, as Codex's own `!` does. Waits for a running turn.
  func runShell(_ command: String) {
    var submission = Submission(text: command, attachments: [], isReport: false)
    submission.isShell = true
    unsent.append(submission)
    submit()
  }

  func sendReport(_ text: String) {
    unsent.append(Submission(text: text, attachments: [], isReport: true))
    submit()
  }

  static func input(_ text: String, attachments: [Attachment], skills: [CodexSkill] = [])
    -> [Object]
  {
    var blocks: [Object] = text.isEmpty ? [] : [["type": "text", "text": text]]
    if text.hasPrefix("$"), let token = text.split(whereSeparator: \.isWhitespace).first,
      let skill = skills.first(where: { $0.name == token.dropFirst() })
    {
      blocks.append(["type": "skill", "name": skill.name, "path": skill.path])
    }
    for attachment in attachments {
      if attachment.isImage, let image = ClaudeSession.imageBlock(path: attachment.path),
        let source = image["source"] as? Object, let media = source["media_type"] as? String,
        let data = source["data"] as? String
      {
        blocks.append(["type": "image", "url": "data:\(media);base64,\(data)"])
      } else {
        blocks.append(["type": "text", "text": attachment.path])
      }
    }
    return blocks
  }

  /// Only explicitly expedited input is sent while a turn is running. Ordinary type-ahead
  /// stays in AgentSession. Wait for the exact id before steering or interrupting.
  private func submit() {
    guard let thread, !stopping, move == nil, openingTurn == nil, !isCompacting, !interrupted,
      !unsent.isEmpty
    else { return }
    let steering = turnID != nil
    // Recheck a saved override against the newly resolved model before its
    // first turn. A failed model/list still releases the queued submission.
    // "Default" waits for the catalog too, unless the open already said what it is.
    if !steering && readingModels
      && (effort != "default" || model != "default" || baseModel == nil || baseEffort == nil)
    {
      return
    }
    if steering && (unsent[0].isReport || unsent[0].isShell) { return }
    if !steering, let reports = unsent[0].reports { return inject(reports, in: thread.id) }
    let message = unsent.removeFirst()
    message.reports?.settled(false)  // steered into a running turn: no place to put them first
    unconfirmed.append(message)
    if message.isShell {
      // The turn it opens is announced by `turn/started`, which `started` takes as this one's.
      openingTurn = message.id
      server.request(
        "thread/shellCommand", ["threadId": thread.id, "command": message.text]
      ) { [weak self] result in
        guard let self, !self.stopping, case .failure(let failure) = result,
          let index = self.unconfirmed.firstIndex(where: { $0.id == message.id })
        else { return }
        self.unconfirmed.remove(at: index)
        self.openingTurn = nil
        self.interrupted = false
        self.returnToQueue([message] + self.unsent, message: failure.message)
        self.unsent = []
      }
      return
    }
    var params: Object = [
      "threadId": thread.id,
      "input": Self.input(message.text, attachments: message.attachments, skills: skills),
    ]
    if let turnID {
      params["expectedTurnId"] = turnID
    } else {
      // Keep each new turn in the last confirmed checkout, even if a timed-out
      // settings change reached Codex after hukan had already refused the move.
      params["cwd"] = thread.cwd
      let chosenModel = model == "default" ? baseModel : model
      turnModel = chosenModel ?? resolvedModel
      if let chosenModel { params["model"] = chosenModel }
      // The configured effort goes with the configured model, picked by name or as Default.
      let chosenEffort =
        effort != "default"
        ? effort
        : chosenModel == baseModel && baseEffort != nil
          ? baseEffort
          : catalog.first(where: { chosenModel.map($0.matches) == true })?.defaultEffort
      if let chosenEffort { params["effort"] = chosenEffort }
      params["sandboxPolicy"] = sandbox.policy
      // Said every turn: Codex keeps the last one named for the turns after it.
      params["approvalsReviewer"] = sandbox.reviewer
      turnSandbox = sandbox
      if sideChat {
        params["environments"] = [Object]()
        params["sandboxPolicy"] = CodexSandbox.readOnly.policy
        params["approvalsReviewer"] = CodexSandbox.readOnly.reviewer
        params["approvalPolicy"] = "never"
        turnSandbox = .readOnly
      }
      if message.isReport {
        params["input"] = [Object]()
        params["toolOutput"] = ["name": "peer_report", "output": message.text]
      }
      openingTurn = message.id
    }
    server.request(steering ? "turn/steer" : "turn/start", params) { [weak self] result in
      guard let self, !self.stopping,
        let index = self.unconfirmed.firstIndex(where: { $0.id == message.id })
      else { return }
      switch result {
      case .failure(let failure):
        self.unconfirmed.remove(at: index)
        if !steering {
          self.openingTurn = nil
          self.interrupted = false
          self.returnToQueue(self.unsent, message: "Message was not sent.")
          self.unsent = []
        }
        if message.isReport {
          self.onFailure?(failure.message)
          self.onEvent?("turn/completed", ["turn": ["status": "failed"]])
        } else {
          self.onRejected?(
            message.text, message.attachments, failure.message, steering, message.isShell)
        }
      case .success(let result):
        if steering {
          self.unconfirmed.remove(at: index)
        } else {
          guard let turn = result["turn"] as? Object, let id = turn["id"] as? String, !id.isEmpty
          else {
            return self.fail("Codex returned no turn id.")
          }
          self.started(id)
        }
      }
    }
    if steering { submit() }
  }

  /// Put the first waiting message's notes in the thread, then send it. The message goes out
  /// whether or not Codex took them: what the person typed does not wait on a note.
  private func inject(_ reports: CarriedReports, in threadID: String) {
    unsent[0].reports = nil
    guard let text = reports.text() else { return submit() }
    openingTurn = unsent[0].id
    server.request(
      "thread/inject_items",
      [
        "threadId": threadID,
        "items": [
          [
            "type": "message", "role": "user",
            "content": [["type": "input_text", "text": text]],
          ]
        ],
      ]
    ) { [weak self] result in
      guard let self, !self.stopping else { return }
      self.openingTurn = nil
      if case .success = result { reports.settled(true) } else { reports.settled(false) }
      // Stopped meanwhile: `interrupt` gave the message back to the queue, and no turn of it will
      // open to be stopped. What is waiting now was sent after the stop, and goes.
      if self.interrupted {
        self.interrupted = false
        if self.unsent.isEmpty {
          self.onEvent?("turn/completed", ["turn": ["status": "interrupted"]])
          return
        }
      }
      self.submit()
    }
  }

  private func started(_ id: String) {
    guard turnID == nil, let openingTurn, !id.isEmpty else { return }
    turnID = id
    resolvedModel = turnModel
    unconfirmed.removeAll { $0.id == openingTurn }
    self.openingTurn = nil
    onEvent?("turn/started", ["turnId": id])
    if interrupted { interrupt() } else { submit() }
  }

  private func receive(_ method: String, _ params: Object, id: Any?) {
    guard !stopping else { return }
    // These are account notifications, with no thread or turn id. A request must
    // still pass the ordinary thread and turn checks below.
    if id == nil, params["threadId"] == nil, !sideChat {
      if method == "account/updated" {
        accountChanged(params)
        return
      }
      if method == "account/rateLimits/updated", usesChatGPT {
        let update = CodexUsage(params)
        guard !update.pools.isEmpty else { return }
        if usageReadID != nil { updatesDuringRead.merge(update) }
        usage.merge(update)
        onUsage?(usage)
        return
      }
    }
    if id == nil, !sideChat, let thread, method != "item/agentMessage/delta" {
      let before = children.running
      children.observe(method, params, parent: thread.id, turn: turnID)
      if children.running != before { reportChildren() }
    }
    guard let thread, params["threadId"] as? String == thread.id else {
      if let id { server.reject(id, reason: "No matching hukan session.") }
      return
    }
    if method == "thread/settings/updated", id == nil {
      confirmMove((params["threadSettings"] as? Object)?["cwd"] as? String)
      return
    }
    if method == "turn/started", id == nil, let turn = params["turn"] as? Object,
      let id = turn["id"] as? String
    {
      started(id)
      return
    }
    if let eventTurn = params["turnId"] as? String, eventTurn != turnID {
      if let id { server.reject(id, reason: "This turn is no longer active.") }
      return
    }
    if let id {
      guard !interrupted, let active = turnID, params["turnId"] as? String == active else {
        return server.reject(id, reason: "No matching active turn.")
      }
      // Forked threads can inherit dynamic tools from the parent even when
      // MCP is disabled. No host call or escalation is available on this tab.
      if sideChat {
        if method == "item/tool/call" {
          return server.respond(to: id, result: CodexTools.result(.error("No tools in side chat.")))
        }
        return server.reject(id, reason: "No approval or input requests in side chat.")
      }
      if method == "item/tool/call", let call = CodexTools.call(params), let onTool,
        let key = CodexDecision.key(for: id)
      {
        // The running turn's sandbox: the picker's setting is for the next turn.
        guard CodexTools.allowed(call, sandbox: turnSandbox) else {
          return server.respond(
            to: id,
            result: CodexTools.result(
              .error("This action is unavailable in the read-only sandbox.")))
        }
        onTool(key, call) { [weak self] outcome in
          guard let self, self.turnID == active, !self.interrupted, !self.stopping else { return }
          self.server.respond(to: id, result: CodexTools.result(outcome))
        }
        return
      }
      let changes = (params["itemId"] as? String).flatMap { patches[$0] }
      guard let decision = CodexDecision(id: id, method: method, params: params, changes: changes)
      else {
        return server.reject(id, reason: "This request cannot be handled by hukan.")
      }
      onDecision?(decision)
      return
    }
    if let item = params["item"] as? Object, item["type"] as? String == "fileChange",
      let key = item["id"] as? String
    {
      patches[key] = method == "item/started" ? item["changes"] as? [Object] : nil
    }
    if method == "model/rerouted", let next = params["toModel"] as? String {
      turnModel = next
    }
    if method == "thread/tokenUsage/updated" { costReadID = nil }
    if method == "turn/completed" {
      guard let turn = params["turn"] as? Object, let id = turn["id"] as? String, id == turnID
      else { return }
      turnID = nil
      isCompacting = false
      checkChildrenWhenIdle()
      patches.removeAll()
      interrupted = false
    }
    onEvent?(method, params)
    if method == "turn/completed" {
      submit()
      if isThreadIdle { refreshCost() }
    }
  }

  private func reportChildren() {
    childRevision += 1
    onSubagents?(children.running)
    checkChildrenWhenIdle()
  }

  /// Some servers send only the parent's collaboration calls. Once the parent
  /// stops issuing calls, reconcile the outstanding children on this writer.
  /// A catalogue reader would see them all as unloaded.
  private func checkChildrenWhenIdle() {
    guard turnID == nil, !checkingChildren, !children.running.isEmpty, !stopping else { return }
    checkingChildren = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
      guard let self, !self.stopping else { return }
      guard self.turnID == nil, !self.children.running.isEmpty else {
        self.checkingChildren = false
        return
      }
      let revision = self.childRevision
      let ids = self.children.running.map(\.id)
      var pending = ids.count
      var finished = Set<String>()
      for id in ids {
        self.server.request("thread/read", ["threadId": id, "includeTurns": false]) {
          [weak self] result in
          guard let self, !self.stopping else { return }
          if case .success(let response) = result, let child = response["thread"] as? Object,
            child["id"] as? String == id, child["parentThreadId"] as? String == self.thread?.id,
            let status = (child["status"] as? Object)?["type"] as? String,
            ["idle", "systemError", "notLoaded"].contains(status)
          {
            finished.insert(id)
          }
          pending -= 1
          guard pending == 0 else { return }
          self.checkingChildren = false
          if self.childRevision == revision, self.turnID == nil, !finished.isEmpty {
            for id in finished { self.children.takeStatus(["type": "idle"], for: id) }
            self.reportChildren()
          } else {
            self.checkChildrenWhenIdle()
          }
        }
      }
    }
  }

  func interrupt() {
    interrupted = true
    returnToQueue(unsent, message: "Message was not sent.")
    unsent = []
    if openingTurn == nil && turnID == nil {
      interrupted = false
      onEvent?("turn/completed", ["turn": ["status": "interrupted"]])
      return
    }
    guard let thread, let turnID else { return }
    requestInterrupt(thread: thread.id, turn: turnID, attempt: 0)
  }

  /// `turn/start`'s reply carries the id before the turn is live on the server, so an interrupt
  /// sent at once can be told there is no active turn. That is the turn not having begun yet, not
  /// a broken engine: ask again for a moment, and stop once the turn has ended on its own.
  private func requestInterrupt(thread: String, turn: String, attempt: Int) {
    server.request("turn/interrupt", ["threadId": thread, "turnId": turn]) {
      [weak self] result in
      guard let self, !self.stopping, self.turnID == turn, case .failure(let failure) = result
      else { return }
      if attempt < 20, failure.message.localizedCaseInsensitiveContains("no active turn") {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
          guard let self, !self.stopping, self.turnID == turn else { return }
          self.requestInterrupt(thread: thread, turn: turn, attempt: attempt + 1)
        }
        return
      }
      self.fail(failure.message)
    }
  }

  private func recoverUnsent() {
    returnToQueue(unsent, message: "Message was not sent.")
    unsent = []
    returnToQueue(
      unconfirmed,
      message: "Codex stopped before confirming delivery. Check the history before resending.")
    unconfirmed = []
    openingTurn = nil
  }

  private func returnToQueue(_ messages: [Submission], message: String) {
    for submission in messages { submission.reports?.settled(false) }
    // The host prepends each recovered input to any later type-ahead.
    for submission in messages.reversed() where !submission.isReport {
      onRejected?(submission.text, submission.attachments, message, false, submission.isShell)
    }
  }

  var isRunning: Bool { server.isRunning }
  var processID: pid_t? { server.processID }
  var lastError: String? { server.lastError }
  func closeInput() {
    stopping = true
    server.closeInput()
  }
  func terminate() {
    stopping = true
    server.terminate()
  }
  func forceTerminate() { server.forceTerminate() }
  func forceKill() { server.forceKill() }
}
