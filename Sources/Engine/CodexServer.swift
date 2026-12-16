import Foundation

/// One local Codex app-server over stdio. JSON-RPC has two independent request id spaces.
/// Client requests use integers. Server ids are opaque and may be numbers or strings.
final class CodexServer {
  typealias Object = [String: Any]
  struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }
  typealias Reply = Result<Object, Failure>

  private let process: Process
  private let input = Pipe()
  private let output = Pipe()
  private let errors = Pipe()
  private let writer = DispatchQueue(label: "hukan.codex.write")
  private var nextID = 0
  private var pending: [Int: (Reply) -> Void] = [:]
  private var closing = false
  private(set) var lastError: String?
  var onMessage: ((_ method: String, _ params: Object, _ requestID: Any?) -> Void)?
  var onExit: ((Int32) -> Void)?

  init(directory: URL, process: Process = Process()) {
    self.process = process
    if process.executableURL == nil {
      CodexAvailability.configure(process, in: directory)
    }
  }

  var isRunning: Bool { process.isRunning }
  var processID: pid_t? { isRunning ? process.processIdentifier : nil }

  func start(ready: @escaping (Reply) -> Void) throws {
    process.standardInput = input
    process.standardOutput = output
    process.standardError = errors
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    let readers = DispatchGroup()
    process.terminationHandler = { [weak self] process in
      // Deliver the final complete line before the exit. An inherited pipe must not prevent
      // the window from closing if a subprocess outlives its server.
      DispatchQueue.global(qos: .utility).async { [weak self] in
        _ = readers.wait(timeout: .now() + 1)
        DispatchQueue.main.async { [weak self] in self?.exited(process.terminationStatus) }
      }
    }
    try process.run()
    DispatchQueue.global(qos: .utility).async(group: readers) { [weak self, errors] in
      var tail = Data()
      while true {
        let bytes = errors.fileHandleForReading.availableData
        if bytes.isEmpty { break }
        tail.append(bytes)
        tail = tail.suffix(4096)
      }
      let message = String(decoding: tail, as: UTF8.self).trimmingCharacters(
        in: .whitespacesAndNewlines)
      DispatchQueue.main.async { [weak self] in
        if !message.isEmpty { self?.lastError = message }
      }
    }
    DispatchQueue.global(qos: .userInitiated).async(group: readers) { [weak self, output] in
      var buffer = Data()
      let newline = Data([10])
      while true {
        let bytes = output.fileHandleForReading.availableData
        if bytes.isEmpty { break }
        // A history page can span many reads. Only the new bytes can contain a delimiter.
        var start = buffer.startIndex
        var scan = buffer.endIndex
        buffer.append(bytes)
        while let end = buffer.range(of: newline, in: scan..<buffer.endIndex) {
          let line = buffer[start..<end.lowerBound]
          start = end.upperBound
          scan = start
          // A login profile can print a banner before the first reply.
          guard let message = try? JSONSerialization.jsonObject(with: line) as? Object else {
            continue
          }
          DispatchQueue.main.async { [weak self] in self?.receive(message) }
        }
        if start > buffer.startIndex { buffer.removeSubrange(..<start) }
      }
    }
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    request(
      "initialize",
      [
        "clientInfo": ["name": "hukan", "title": "hukan", "version": version],
        "capabilities": ["experimentalApi": true],
      ]
    ) { [weak self] result in
      if case .success = result { self?.write(["method": "initialized"]) }
      ready(result)
    }
  }

  func request(_ method: String, _ params: Object, reply: @escaping (Reply) -> Void) {
    guard !closing else { return reply(.failure(Failure(message: "Codex has stopped."))) }
    nextID += 1
    let id = nextID
    pending[id] = reply
    write(["id": id, "method": method, "params": params])
    // A response acknowledges a request. Even turn/start returns before generation begins.
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
      self?.pending.removeValue(forKey: id)?(
        .failure(Failure(message: "Codex timed out waiting for \(method).")))
    }
  }

  func respond(to id: Any, result: Object) {
    write(["id": id, "result": result])
  }

  func reject(_ id: Any, reason: String) {
    write(["id": id, "error": ["code": -32601, "message": reason]])
  }

  private func receive(_ message: Object) {
    guard !closing else { return }
    if let method = message["method"] as? String {
      onMessage?(method, message["params"] as? Object ?? [:], message["id"])
      return
    }
    guard let id = message["id"] as? Int, let reply = pending.removeValue(forKey: id) else {
      return
    }
    if let error = message["error"] as? Object {
      reply(
        .failure(Failure(message: error["message"] as? String ?? "Codex rejected the request.")))
    } else if let result = message["result"] as? Object {
      reply(.success(result))
    } else {
      reply(.failure(Failure(message: "Unexpected reply from Codex.")))
    }
  }

  private func write(_ message: Object) {
    guard !closing else { return }
    writer.async { [weak self, input] in
      do {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
      } catch {
        DispatchQueue.main.async { [weak self] in self?.terminate() }
      }
    }
  }

  private func exited(_ status: Int32) {
    closing = true
    let unanswered = pending.values
    pending.removeAll()
    let exit = onExit
    onExit = nil
    exit?(status)
    for reply in unanswered {
      reply(.failure(Failure(message: "Codex stopped before replying.")))
    }
  }

  func closeInput() {
    guard !closing else { return }
    closing = true
    writer.async { [input] in try? input.fileHandleForWriting.close() }
  }

  func terminate() {
    closeInput()
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [process] in
      guard process.isRunning else { return }
      process.terminate()
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      }
    }
  }

  func forceTerminate() { if isRunning { process.terminate() } }
  func forceKill() { if let processID { kill(processID, SIGKILL) } }
}
