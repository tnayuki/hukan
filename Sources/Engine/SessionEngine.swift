import Foundation

/// A composer attachment. Each engine decides how to send it on the wire.
struct Attachment: Equatable {
  let path: String
  let isImage: Bool
}

/// A picker entry supplied by the current CLI. Send its value back to the
/// engine and display its label verbatim. The resolved id matches the model
/// recorded in history, including Claude's context-window suffixes.
struct AgentModel: Codable, Equatable {
  let value: String
  let displayName: String
  let resolvedModel: String
  /// In the CLI's menu order. A missing list is unknown (including older
  /// window state), while an empty list explicitly offers no overrides.
  var supportedEfforts: [String]?
  /// Codex's catalog only: whether the account's configuration would pick this model on its own,
  /// and the effort it runs at when none is named.
  var isDefault: Bool? = nil
  var defaultEffort: String? = nil

  /// Whether a bare model id — the resolved id the transcript records, or the engine's reported
  /// model — refers to this entry. `resolvedModel` carries a `[1m]` context-window suffix
  /// (`claude-opus-4-8[1m]`) that the transcript's id (`claude-opus-4-8`) does not, so a plain `==`
  /// silently misses; compare with the suffix stripped from both. `value` still matches exactly
  /// (it is an alias like `opus[1m]`, never a resolved id).
  func matches(_ id: String) -> Bool {
    value == id || Self.withoutContextSuffix(resolvedModel) == Self.withoutContextSuffix(id)
  }

  /// A resolved id minus its `[1m]`-style context-window suffix.
  static func withoutContextSuffix(_ id: String) -> String {
    guard let bracket = id.firstIndex(of: "[") else { return id }
    return String(id[..<bracket])
  }
}

enum SessionEngine: String, Codable, CaseIterable {
  case claude
  case codex

  var name: String { self == .claude ? "Claude Code" : "Codex" }
  var other: Self { self == .claude ? .codex : .claude }

  static func requested(_ value: Any?) -> SessionEngine? {
    guard let value else { return .claude }
    guard let raw = value as? String else { return nil }
    return SessionEngine(rawValue: raw)
  }

  /// Only creation and starting a stopped session need the executable. An open connection
  /// continues to work if the user changes PATH or removes the CLI.
  var unavailableReason: String? {
    self == .claude ? nil : CodexAvailability.shared.status.reason
  }
}

/// A move is complete once the engine reports the new working directory. Claude can
/// additionally ask for trust or report a transcript left in its old project slot.
enum WorkingDirectoryChange: Equatable {
  case moved(path: String, changed: Bool, transcriptRelocated: Bool)
  case needsTrust(directory: String)
  case rejected(reason: String, message: String)
}

/// The process actions a desk can perform regardless of the protocol on the pipes.
protocol SessionRunner: AnyObject {
  var isRunning: Bool { get }
  var processID: pid_t? { get }
  var lastError: String? { get }
  func send(_ text: String, attachments: [Attachment])
  func renameSession(to title: String, completion: @escaping (Bool) -> Void)
  func setWorkingDirectory(
    _ path: String, trustedDirectory: String?,
    completion: @escaping (WorkingDirectoryChange?) -> Void)
  func interrupt()
  func closeInput()
  func terminate()
  func forceTerminate()
  func forceKill()
}

extension ClaudeSession: SessionRunner {}

/// The probe and the real launch use the same login shell as Claude. A probe never starts
/// a thread, reads account details or submits a prompt. Keep the last answer during a refresh.
final class CodexAvailability {
  enum Status: Equatable {
    case checking, missing, unsupported, available, timedOut

    var reason: String? {
      switch self {
      case .checking: return "Checking for Codex CLI…"
      case .missing: return "Codex CLI was not found on PATH."
      case .unsupported: return "Could not run codex app-server. Check your Codex CLI installation."
      case .timedOut: return "Checking for Codex CLI timed out."
      case .available: return nil
      }
    }
  }

  static let shared = CodexAvailability()
  static let didChange = Notification.Name("hukan.codexAvailabilityDidChange")
  private(set) var status: Status = .checking
  private var probing = false
  private var generation = 0

  static func configure(_ process: Process, in directory: URL, probe: Bool = false) {
    process.executableURL = URL(
      fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
    process.currentDirectoryURL = directory
    let script = """
      command -v codex >/dev/null 2>&1 || exit 127
      exec codex app-server\(probe ? " --help" : "")
      """
    process.arguments = ["-ilc", script]
  }

  func refresh() {
    guard !probing else { return }
    probing = true
    let generation = self.generation
    let process = Process()
    Self.configure(process, in: FileManager.default.homeDirectoryForCurrentUser, probe: true)
    DispatchQueue.global(qos: .utility).async {
      let result = Self.probe(process)
      DispatchQueue.main.async {
        self.probing = false
        guard self.generation == generation else { return }
        self.update(result)
      }
    }
  }

  /// A real launch can know more than the last probe, particularly with per-directory PATHs.
  func update(_ result: Status) {
    generation += 1
    guard result != status else { return }
    status = result
    NotificationCenter.default.post(name: Self.didChange, object: self)
  }

  static func probe(_ process: Process, timeout: TimeInterval = 10) -> Status {
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    do { try process.run() } catch { return .unsupported }
    guard exited.wait(timeout: .now() + timeout) == .success else {
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      return .timedOut
    }
    switch process.terminationStatus {
    case 0: return .available
    case 127: return .missing
    default: return .unsupported
    }
  }
}
