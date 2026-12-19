import Foundation

/// A command the person typed after `!`, run for an engine that offers no way to run one itself.
///
/// Claude Code's bash mode is its terminal UI's: over `claude -p` a line starting with `!` is a
/// message like any other, and the model answers it by running the command through its own Bash.
/// So hukan runs it here, as that mode does — outside any sandbox, since the person typed it — and
/// hands the engine the record of it (`ClaudeSession.recordUserShell`). Codex runs its own
/// (`thread/shellCommand`).
///
/// The shell is the person's login shell, started `-ilc` for the reason the engine is
/// (`ClaudeSession`): that is what gets the PATH their terminal has. Nothing is read from stdin,
/// so a command that asks for input reads end-of-file rather than waiting forever.
final class UserShell {
  struct Outcome {
    let stdout: String
    let stderr: String
    let status: Int32
    /// Stopped by `cancel`, not ended on its own.
    let cancelled: Bool
  }

  /// What the engine is given of each stream, as Claude Code's bash mode caps it: a build log or a
  /// `find` would otherwise go into every request from here on.
  static let outputLimit = 30_000
  /// What is kept of each stream while it runs — enough bytes for `outputLimit` characters of any
  /// script. The rest is read and counted, never held: `yes` would otherwise fill memory.
  static let byteLimit = outputLimit * 4
  /// How long the streams are given to close once the shell has exited. A process the command
  /// left in the background keeps them open for as long as it lives, and the command is over
  /// when the shell is.
  static let drainTime: TimeInterval = 0.5

  private final class Stream {
    var data = Data()
    var dropped = 0
    var open = true
  }

  private let process = Process()
  private let lock = NSLock()
  private let out = Stream()
  private let err = Stream()
  private let outPipe = Pipe()
  private let errPipe = Pipe()
  private var cancelled = false
  private var finished = false
  private var progressPending = false
  private let completion: (Outcome) -> Void
  private let progress: ((String) -> Void)?

  /// How often what has been printed so far is passed on while the command runs.
  static let progressInterval: TimeInterval = 0.25

  /// Start `command` in `directory`; `completion` is called once, on the main queue. `progress`
  /// is given what the command has printed so far — stdout then stderr — on the main queue, a few
  /// times a second while it prints: a login that prints a code and waits must be readable
  /// before it ends.
  init(
    _ command: String, in directory: URL, progress: ((String) -> Void)? = nil,
    completion: @escaping (Outcome) -> Void
  ) {
    self.completion = completion
    self.progress = progress
    process.executableURL = URL(
      fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
    process.arguments = ["-ilc", command]
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = outPipe
    process.standardError = errPipe
    for (pipe, stream) in [(outPipe, out), (errPipe, err)] {
      pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
        let data = handle.availableData
        guard let self else { return }
        self.lock.withLock {
          if data.isEmpty {
            handle.readabilityHandler = nil
            stream.open = false
          } else {
            let room = max(0, Self.byteLimit - stream.data.count)
            stream.data.append(data.prefix(room))
            stream.dropped += data.count - min(room, data.count)
          }
        }
        if data.isEmpty { self.finishIfDrained() } else { self.scheduleProgress() }
      }
    }
    process.terminationHandler = { [weak self] _ in
      self?.finishIfDrained()
      DispatchQueue.global().asyncAfter(deadline: .now() + Self.drainTime) { [weak self] in
        self?.finish()
      }
    }
    do {
      try process.run()
      // Its own process group, so a stop reaches what the command started and not only the
      // shell — `sleep`, a dev server, a test runner's workers.
      setpgid(process.processIdentifier, process.processIdentifier)
    } catch {
      lock.withLock { finished = true }
      let outcome = Outcome(
        stdout: "", stderr: error.localizedDescription, status: 127, cancelled: false)
      DispatchQueue.main.async { completion(outcome) }
    }
  }

  /// Stop the command and everything it started: a hangup, then a kill for whatever is still
  /// there a moment later. Reaches the group even once the shell has exited, since what it left
  /// in the background may be what is still holding the run open.
  func cancel() {
    let group = lock.withLock { () -> pid_t? in
      guard !finished else { return nil }
      cancelled = true
      return process.processIdentifier
    }
    guard let group, group > 0 else { return }
    kill(-group, SIGHUP)
    kill(-group, SIGTERM)
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
      kill(-group, SIGKILL)
    }
    // Not left waiting for the shell to notice: a stop frees the session at once.
    DispatchQueue.global().asyncAfter(deadline: .now() + Self.drainTime) { [weak self] in
      self?.finish()
    }
  }

  private func scheduleProgress() {
    guard progress != nil else { return }
    let schedule = lock.withLock { () -> Bool in
      guard !progressPending, !finished else { return false }
      progressPending = true
      return true
    }
    guard schedule else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.progressInterval) { [weak self] in
      guard let self else { return }
      let text = self.lock.withLock { () -> String? in
        self.progressPending = false
        guard !self.finished else { return nil }
        return [Self.text(self.out), Self.text(self.err)].filter { !$0.isEmpty }
          .joined(separator: "\n")
      }
      if let text { self.progress?(text) }
    }
  }

  /// Kill the command's group outright — the app is quitting and cannot wait for a hangup.
  func forceKill() {
    let group = lock.withLock { finished ? nil : process.processIdentifier }
    if let group, group > 0 { kill(-group, SIGKILL) }
  }

  private func finishIfDrained() {
    let drained = lock.withLock { !process.isRunning && !out.open && !err.open }
    if drained { finish() }
  }

  private func finish() {
    let outcome = lock.withLock { () -> Outcome? in
      guard !finished, !process.isRunning || cancelled else { return nil }
      finished = true
      outPipe.fileHandleForReading.readabilityHandler = nil
      errPipe.fileHandleForReading.readabilityHandler = nil
      return Outcome(
        stdout: Self.text(out), stderr: Self.text(err),
        status: process.isRunning ? SIGTERM : process.terminationStatus, cancelled: cancelled)
    }
    guard let outcome else { return }
    DispatchQueue.main.async { self.completion(outcome) }
  }

  private static func text(_ stream: Stream) -> String {
    let whole = String(decoding: stream.data, as: UTF8.self)
    guard whole.count > outputLimit || stream.dropped > 0 else { return whole }
    let more = max(0, whole.count - outputLimit)
    var note = "\n… output truncated ("
    note += more > 0 ? "\(more) more characters" : ""
    note += more > 0 && stream.dropped > 0 ? ", and " : ""
    note += stream.dropped > 0 ? "\(stream.dropped) more bytes" : ""
    return String(whole.prefix(outputLimit)) + note + ")"
  }
}
