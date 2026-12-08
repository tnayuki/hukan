import Cgfxstream
import Darwin
import Foundation

/// A Windows machine's GPU: this executable started with `launchArgument`, one process per machine,
/// beside its QEMU. QEMU from Homebrew can host no device of hukan's and Windows has no 3D driver
/// for a virtio-gpu, so the guest's Vulkan driver — Mesa's gfxstream driver with a platform of
/// hukan's (`Vendor/mesa-gfxstream-windows-guest.patch`) — speaks over a virtio-serial port instead,
/// and this replays what it sends through gfxstream on KosmicKrisp, as a Linux machine's renderer
/// does. A port has one opener at a time in Windows, so the guest agent holds it (GuestAgent's
/// `gpu.zig`) and every process using the GPU reaches it through the agent's named pipe: the agent
/// numbers the processes, and each is a client here, a gfxstream context of its own.
///
/// Nothing large crosses the port. QEMU keeps the guest's second NUMA node in a file it shares with
/// this process, the guest's driver takes its pages from there, and a
/// blob is the guest's own 2MB large pages, named by a nonce written at the start of each, which
/// this finds in that file: a blob gfxstream fills is laid over with those pages, and one that is
/// Vulkan memory is handed to gfxstream as their address here, which it imports as host memory
/// (`Vendor/gfxstream-hukan.patch`).
///
/// The wire format, little-endian (the guest's `HukanGpuProtocol.h`): a request is `op, length,
/// sequence, client, body`, an answer `status, length, sequence, client, body`. A client's requests
/// are carried out in order, one after another, and apart from every other client's, so one waiting
/// on the GPU holds up no other. A request that comes again under the sequence just answered is
/// answered again and not carried out twice: the agent asks again when it hears nothing, which is
/// what a machine saved between a request and its answer leaves it doing.
enum WindowsGPURelay {
  static let launchArgument = "--gpu-relay"
  static let portName = "dev.hukan.gpu"
  static let chunk = 2 << 20
  static let nonceSize = 32

  enum Op: UInt32 {
    case caps = 1
    case context = 2
    case createBlob = 3
    case exec = 4
    case wait = 5
    case unref = 6
    /// The client's process has gone: what it made goes with it.
    case end = 7
    /// The agent has started: every client before it has gone.
    case reset = 8
  }

  /// What a saved machine's renderer leaves in its state directory: gfxstream's snapshot beside
  /// `state`, and `saved` or `restored`, each holding the result, once that is done.
  static let stateFile = "hukan.json"
  static let savedFile = "saved"
  static let restoredFile = "restored"

  /// Started beside QEMU; ends with this process or when told to. `SIGUSR1` has it save into
  /// `state`, which it restores from first when `restoring`.
  static func launch(
    ram: String, state: URL, restoring: Bool, socket: String, log: URL
  ) -> Process? {
    let process = Process()
    process.executableURL = Bundle.main.executableURL
    process.arguments = [launchArgument, ram, state.path, restoring ? "restore" : "fresh", socket]
    // A renderer's log goes on from the last one's — the one that saved, or the one that failed,
    // which is what the log is read for — until it is some megabytes long.
    let size = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? Int
    if size.map({ $0 > 4 << 20 }) ?? true {
      FileManager.default.createFile(atPath: log.path, contents: nil)
    }
    if let handle = try? FileHandle(forWritingTo: log) {
      handle.seekToEndOfFile()
      process.standardOutput = handle
      process.standardError = handle
    }
    return (try? process.run()) != nil ? process : nil
  }

  private static var parentExit: DispatchSourceProcess?

  /// `--gpu-relay <guest RAM file> <state directory> restore|fresh <port socket>`
  static func run() -> Never {
    let parent = getppid()
    guard parent != 1 else { exit(0) }
    let source = DispatchSource.makeProcessSource(
      identifier: parent, eventMask: .exit, queue: DispatchQueue.global())
    source.setEventHandler { exit(0) }
    parentExit = source
    source.resume()
    let arguments = Array(CommandLine.arguments.dropFirst(2))
    guard arguments.count == 4 else { fail("bad arguments \(CommandLine.arguments)") }
    let relay = Relay(
      ram: arguments[0], state: arguments[1], restoring: arguments[2] == "restore",
      socket: arguments[3])
    relay.start()
    dispatchMain()
  }

  static func note(_ message: String) {
    FileHandle.standardError.write(Data("\(Date()) [\(getpid())] relay: \(message)\n".utf8))
  }

  static func fail(_ why: String) -> Never {
    note(why)
    exit(1)
  }
}

/// The renderer itself: a queue per client, gfxstream behind one lock — it is one renderer per
/// process and not made to be entered from several threads at once — and waits outside it.
private final class Relay {
  private let ramPath: String
  private let socket: String
  private var ram: UnsafeMutablePointer<UInt8>!
  private var ramSize = 0
  private var ramDescriptor: Int32 = -1

  private let statePath: String
  private let restoring: Bool
  private var saving: DispatchSourceSignal?

  private let lock = NSLock()
  private var nextResource: UInt32 = 1

  /// A client's guest process, as a gfxstream context numbered as the client is.
  private struct Context: Codable {
    var id: UInt32
    var capset: UInt32
    var name: [UInt8]
  }

  /// A resource a client made: a blob, and the guest's large pages it is laid on, as offsets in
  /// the shared node — what gfxstream's snapshot does not hold.
  private struct Resource: Codable {
    var client: UInt32
    var memory: UInt32
    var flags: UInt32
    var blobID: UInt64
    var size: UInt64
    var offsets: [Int]
  }

  /// The last request a client sent, and the answer it was given.
  private struct Answer: Codable {
    var sequence: UInt32
    var status: Int32
    var body: [UInt8]
  }

  private struct State: Codable {
    var contexts: [UInt32: Context]
    var resources: [UInt32: Resource]
    var nextResource: UInt32
    var answers: [UInt32: Answer]
  }

  private var answers: [UInt32: Answer] = [:]
  /// Held for reading while a request is carried out and its answer kept, for writing while the
  /// state is saved: a saved request has its answer saved with it.
  private var gate = pthread_rwlock_t()

  private var contexts: [UInt32: Context] = [:]
  /// Each client's requests, carried out one after another; behind `lock`.
  private var queues: [UInt32: DispatchQueue] = [:]
  private var resources: [UInt32: Resource] = [:]
  /// Where a guest-memory blob's pages sit side by side here, for gfxstream's import.
  private var layouts: [UInt32: (UnsafeMutableRawPointer, Int)] = [:]

  private let fences = NSCondition()
  private var nextFence: UInt64 = 1
  private var signalled: Set<UInt64> = []

  private static var shared: Relay?
  /// Every request noted, with `HUKAN_GPU_TRACE` set.
  private static let tracing = getenv("HUKAN_GPU_TRACE") != nil
  private static let features = strdup("VulkanBatchedDescriptorSetUpdate:disabled")

  init(ram: String, state: String, restoring: Bool, socket: String) {
    pthread_rwlock_init(&gate, nil)
    ramPath = ram
    statePath = state
    self.restoring = restoring
    self.socket = socket
  }

  func start() {
    ramDescriptor = open(ramPath, O_RDWR)
    var info = stat()
    guard ramDescriptor >= 0, fstat(ramDescriptor, &info) == 0 else {
      WindowsGPURelay.fail("no guest RAM at \(ramPath)")
    }
    ramSize = Int(info.st_size)
    guard
      let mapped = mmap(nil, ramSize, PROT_READ | PROT_WRITE, MAP_SHARED, ramDescriptor, 0),
      mapped != MAP_FAILED
    else { WindowsGPURelay.fail("could not map guest RAM (\(ramSize) bytes)") }
    ram = mapped.assumingMemoryBound(to: UInt8.self)

    GPURenderer.configureDriver()
    // Tiled images get a memory type of their own: the guest's pages cannot hold one.
    setenv("GFXSTREAM_GUEST_PAGE_MEMORY", "1", 1)
    Self.shared = self
    var parameters: [stream_renderer_param] = [
      stream_renderer_param(key: UInt64(STREAM_RENDERER_PARAM_USER_DATA), value: 0),
      stream_renderer_param(
        key: UInt64(STREAM_RENDERER_PARAM_RENDERER_FLAGS),
        value: UInt64(STREAM_RENDERER_FLAGS_USE_VK_BIT.rawValue)),
      stream_renderer_param(
        key: UInt64(STREAM_RENDERER_PARAM_FENCE_CALLBACK),
        value: UInt64(
          UInt(bitPattern: unsafeBitCast(Self.fenceCallback, to: UnsafeRawPointer.self)))),
      stream_renderer_param(
        key: UInt64(STREAM_RENDERER_PARAM_DEBUG_CALLBACK),
        value: UInt64(
          UInt(bitPattern: unsafeBitCast(Self.debugCallback, to: UnsafeRawPointer.self)))),
      stream_renderer_param(
        key: UInt64(STREAM_RENDERER_PARAM_RENDERER_FEATURES),
        value: UInt64(UInt(bitPattern: Self.features))),
    ]
    guard stream_renderer_init(&parameters, UInt64(parameters.count)) == 0 else {
      WindowsGPURelay.fail("gfxstream did not start")
    }
    if restoring {
      let result = restore()
      WindowsGPURelay.note("restore -> \(result)")
      write(result, to: WindowsGPURelay.restoredFile)
      // Part of a restore is worse than none: the app starts a renderer from nothing in this
      // one's place, and the guest's processes find their device gone, as after any failure.
      if result != 0 { WindowsGPURelay.fail("a restore that failed is not served") }
    }
    signal(SIGUSR1, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: DispatchQueue.global())
    source.setEventHandler { [weak self] in self?.save() }
    source.resume()
    saving = source
    Thread.detachNewThread { [self] in serve() }
    if Self.tracing {
      Thread.detachNewThread { [self] in
        while true {
          dumpRings("tick")
          Thread.sleep(forTimeInterval: 2)
        }
      }
    }
    WindowsGPURelay.note("ready")
  }

  private static let fenceCallback:
    @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<stream_renderer_fence>?) -> Void =
      { _, fence in
        guard let relay = Relay.shared, let id = fence?.pointee.fence_id else { return }
        relay.fences.lock()
        relay.signalled.insert(id)
        relay.fences.broadcast()
        relay.fences.unlock()
      }

  private static let debugCallback:
    @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<stream_renderer_debug>?) -> Void =
      { _, debug in
        guard let debug = debug?.pointee, let message = debug.message,
          debug.debug_type <= UInt32(STREAM_RENDERER_DEBUG_WARN)
        else { return }
        WindowsGPURelay.note("gfxstream: \(String(cString: message))")
      }

  // MARK: The port

  /// The socket QEMU made for the port, written to by every client's queue in turn.
  private final class Link {
    let descriptor: Int32
    private let writing = NSLock()
    private var open = true

    init(_ descriptor: Int32) { self.descriptor = descriptor }

    func send(_ message: [UInt8]) {
      writing.lock()
      defer { writing.unlock() }
      var offset = 0
      while open, offset < message.count {
        let sent = message.withUnsafeBytes {
          Darwin.write(descriptor, $0.baseAddress! + offset, message.count - offset)
        }
        if sent <= 0 { break }
        offset += sent
      }
    }

    func close() {
      writing.lock()
      defer { writing.unlock() }
      open = false
      Darwin.close(descriptor)
    }
  }

  /// QEMU made the socket and keeps it while it runs. The agent at the port's guest end says when a
  /// client's process has gone, and when it has started afresh, which ends every client before it.
  private func serve() {
    while true {
      let descriptor = connect(socket)
      guard descriptor >= 0 else {
        Thread.sleep(forTimeInterval: 0.5)
        continue
      }
      let link = Link(descriptor)
      while let request = readRequest(descriptor) {
        if Self.tracing {
          WindowsGPURelay.note("client \(request.client): op \(request.op) #\(request.sequence)")
        }
        queue(for: request.client).async { [self] in answer(request, on: link) }
      }
      // QEMU has ended, or stopped for a save this has already made; this process is ended next.
      // Its clients are not: ended here, the log said every process went at every save.
      link.close()
      WindowsGPURelay.note("the port closed")
    }
  }

  private struct Request {
    var op: UInt32
    var sequence: UInt32
    var client: UInt32
    var body: [UInt8]
  }

  private func queue(for client: UInt32) -> DispatchQueue {
    lock.withLock {
      if let queue = queues[client] { return queue }
      let queue = DispatchQueue(label: "gpu-client-\(client)")
      queues[client] = queue
      return queue
    }
  }

  private func answer(_ request: Request, on link: Link) {
    pthread_rwlock_rdlock(&gate)
    var answer = lock.withLock { answers[request.client] }
    if answer?.sequence != request.sequence {
      let (status, reply) = handle(request)
      answer = Answer(sequence: request.sequence, status: status, body: reply)
      lock.withLock { answers[request.client] = answer }
    }
    pthread_rwlock_unlock(&gate)
    guard let answer else { return }
    var message = [UInt8]()
    message.put32(UInt32(bitPattern: answer.status))
    message.put32(UInt32(answer.body.count))
    message.put32(answer.sequence)
    message.put32(request.client)
    message += answer.body
    link.send(message)
  }

  private func connect(_ path: String) -> Int32 {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return -1 }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    if connected != 0 {
      close(descriptor)
      return -1
    }
    return descriptor
  }

  private func readFully(_ descriptor: Int32, _ count: Int) -> [UInt8]? {
    var buffer = [UInt8](repeating: 0, count: count)
    var offset = 0
    while offset < count {
      let got = buffer.withUnsafeMutableBytes {
        read(descriptor, $0.baseAddress! + offset, count - offset)
      }
      if got <= 0 { return nil }
      offset += got
    }
    return buffer
  }

  private func readRequest(_ descriptor: Int32) -> Request? {
    guard let header = readFully(descriptor, 16) else { return nil }
    let length = Int(header.u32(4))
    guard length < 64 << 20, let body = readFully(descriptor, length) else { return nil }
    return Request(op: header.u32(0), sequence: header.u32(8), client: header.u32(12), body: body)
  }

  // MARK: Requests

  private func handle(_ request: Request) -> (Int32, [UInt8]) {
    let body = request.body
    let client = request.client
    switch WindowsGPURelay.Op(rawValue: request.op) {
    case .caps:
      guard body.count >= 4 else { return (-1, []) }
      return caps(body.u32(0))
    case .context:
      guard body.count >= 4, client != 0 else { return (-1, []) }
      return (context(client: client, capset: body.u32(0), name: Array(body[4...])), [])
    case .createBlob:
      return createBlob(client: client, body: body)
    case .exec:
      guard body.count >= 16 else { return (-1, []) }
      return (submit(client: client, Array(body[16...])), [])
    case .wait:
      return (waitIdle(client: client), [])
    case .unref:
      guard body.count >= 4 else { return (-1, []) }
      // Only the client's own: any signed-in user's process reaches the agent's pipe.
      let resource = body.u32(0)
      guard lock.withLock({ resources[resource]?.client == client }) else { return (-1, []) }
      unref(resource)
      return (0, [])
    case .end:
      endContext(client: client)
      // Its queue is gone once this is done; asked again, the end is answered on a new one.
      lock.withLock { _ = queues.removeValue(forKey: client) }
      return (0, [])
    case .reset:
      endEveryContext()
      lock.withLock {
        answers = answers.filter { $0.key == client }
        queues = queues.filter { $0.key == client }
      }
      return (0, [])
    case nil:
      WindowsGPURelay.note("unknown op \(request.op) from client \(client)")
      return (-1, [])
    }
  }

  private func caps(_ capset: UInt32) -> (Int32, [UInt8]) {
    lock.lock()
    defer { lock.unlock() }
    var version: UInt32 = 0
    var size: UInt32 = 0
    stream_renderer_get_cap_set(capset, &version, &size)
    var answer = [UInt8]()
    // VirtGpuParamId: 3D, capset fix, blobs, host-visible, (cross device), context init, the
    // capsets there are (gfxstream's Vulkan, 3), and host handles made from guest memory (9).
    let parameters: [UInt64] = [1, 1, 1, 1, 0, 1, 1 << 3, 0, 0, 1]
    for parameter in parameters { answer.put64(parameter) }
    var capsetBytes = [UInt8](repeating: 0, count: Int(size))
    stream_renderer_fill_caps(capset, version, &capsetBytes)
    return (0, answer + capsetBytes)
  }

  private func context(client: UInt32, capset: UInt32, name: [UInt8]) -> Int32 {
    endContext(client: client)
    lock.lock()
    defer { lock.unlock() }
    let result = name.withUnsafeBufferPointer {
      $0.withMemoryRebound(to: CChar.self) {
        stream_renderer_context_create(client, UInt32(name.count), $0.baseAddress, capset)
      }
    }
    if result == 0 { contexts[client] = Context(id: client, capset: capset, name: name) }
    WindowsGPURelay.note(
      "client \(client): \(String(decoding: name, as: UTF8.self)) \(result == 0 ? "began" : "failed (\(result))")"
    )
    return result
  }

  /// A client's process has gone, or asked afresh for its context: what it made goes with it.
  /// The context goes before the resources: memory gfxstream imported from a blob's pages has to
  /// stay mapped until the Vulkan objects using it are gone with it. They are detached from it
  /// first, which unmaps nothing, or each unref looks for the context gone and says so.
  private func endContext(client: UInt32) {
    let owned: [UInt32] = lock.withLock {
      let owned = resources.filter { $0.value.client == client }.map(\.key)
      if let context = contexts.removeValue(forKey: client) {
        for resource in owned {
          stream_renderer_ctx_detach_resource(Int32(context.id), Int32(resource))
        }
        stream_renderer_context_destroy(context.id)
        WindowsGPURelay.note("client \(client): ended")
      }
      return owned
    }
    for resource in owned { unref(resource) }
  }

  private func endEveryContext() {
    let clients = lock.withLock { Set(contexts.keys).union(resources.values.map(\.client)) }
    for client in clients { endContext(client: client) }
  }

  private func submit(client: UInt32, _ command: [UInt8]) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    guard let id = contexts[client]?.id else { return -1 }
    var bytes = command
    return bytes.withUnsafeMutableBufferPointer {
      var submitted = stream_renderer_command(
        ctx_id: id, cmd_size: UInt32($0.count), cmd: $0.baseAddress, num_in_fences: 0, fences: nil)
      return stream_renderer_submit_cmd(&submitted)
    }
  }

  /// Answers once gfxstream has caught up with what the client sent before.
  private func waitIdle(client: UInt32) -> Int32 {
    fences.lock()
    let id = nextFence
    nextFence += 1
    fences.unlock()
    let created: Int32 = lock.withLock {
      guard let context = contexts[client]?.id else { return -1 }
      var fence = stream_renderer_fence(
        flags: UInt32(STREAM_RENDERER_FLAG_FENCE | STREAM_RENDERER_FLAG_FENCE_RING_IDX),
        fence_id: id, ctx_id: context, ring_idx: 0)
      return stream_renderer_create_fence(&fence)
    }
    guard created == 0 else { return created }
    fences.lock()
    while !signalled.contains(id) { fences.wait() }
    signalled.remove(id)
    fences.unlock()
    return 0
  }

  private func createBlob(client: UInt32, body: [UInt8]) -> (Int32, [UInt8]) {
    guard body.count >= 32 else { return (-1, []) }
    let memory = body.u32(0)
    let flags = body.u32(4)
    let blobID = body.u64(8)
    let size = body.u64(16)
    let chunks = Int(body.u32(24))
    let commandSize = Int(body.u32(28))
    let noncesAt = 32
    let commandAt = noncesAt + chunks * WindowsGPURelay.nonceSize
    guard body.count >= commandAt + commandSize else { return (-1, []) }
    if commandSize > 0,
      submit(client: client, Array(body[commandAt..<commandAt + commandSize])) != 0
    {
      return (-1, [])
    }
    let pages = (Int(size) + 16383) & ~16383
    var offsets: [Int] = []
    for index in 0..<chunks where index * WindowsGPURelay.chunk < pages {
      let nonce = Array(body[noncesAt + index * 32..<noncesAt + (index + 1) * 32])
      guard let offset = find(nonce) else {
        WindowsGPURelay.note("client \(client): a blob's pages are not in guest RAM")
        return (-1, [])
      }
      offsets.append(offset)
    }

    lock.lock()
    defer { lock.unlock() }
    guard let context = contexts[client]?.id else { return (-1, []) }
    let resource = nextResource
    nextResource += 1
    var blob = stream_renderer_create_blob(
      blob_mem: memory, blob_flags: flags, blob_id: blobID, size: size)
    if memory == UInt32(STREAM_BLOB_MEM_GUEST) {
      // The guest's pages side by side at one address, for gfxstream to import as Vulkan memory.
      guard let base = mmap(nil, pages, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0),
        base != MAP_FAILED, lay(offsets, over: base, pages: pages, starting: .empty)
      else { return (-1, []) }
      var handle = stream_renderer_handle(
        os_handle: Int64(Int(bitPattern: base)),
        handle_type: UInt32(STREAM_HANDLE_TYPE_MEM_HOST_POINTER))
      guard stream_renderer_create_blob(context, resource, &blob, nil, 0, &handle) == 0 else {
        munmap(base, pages)
        return (-1, [])
      }
      stream_renderer_ctx_attach_resource(Int32(context), Int32(resource))
      resources[resource] = Resource(
        client: client, memory: memory, flags: flags, blobID: blobID, size: size, offsets: offsets)
      layouts[resource] = (base, pages)
      return (0, [UInt8](resource.littleEndianBytes))
    }
    guard stream_renderer_create_blob(context, resource, &blob, nil, 0, nil) == 0 else {
      return (-1, [])
    }
    stream_renderer_ctx_attach_resource(Int32(context), Int32(resource))
    resources[resource] = Resource(
      client: client, memory: memory, flags: flags, blobID: blobID, size: size, offsets: offsets)
    guard !offsets.isEmpty else { return (0, [UInt8](resource.littleEndianBytes)) }
    guard layRing(resource, offsets) else {
      WindowsGPURelay.note(
        "client \(client): blob \(resource) could not be laid on the guest's pages")
      return (-1, [])
    }
    return (0, [UInt8](resource.littleEndianBytes))
  }

  /// A blob gfxstream fills, the command ring: its memory here is laid over with the guest's pages,
  /// which take what gfxstream put there. Only memory nothing but the CPU reads can be swapped under
  /// gfxstream like this, and the ring is that; the address stays, so its threads go on with it.
  private func layRing(_ resource: UInt32, _ offsets: [Int]) -> Bool {
    var address: UnsafeMutableRawPointer?
    var length: UInt64 = 0
    guard stream_renderer_resource_map(resource, &address, &length) == 0, let address,
      Int(bitPattern: address) & 16383 == 0
    else { return false }
    return lay(offsets, over: address, pages: (Int(length) + 16383) & ~16383, starting: .copied)
  }

  /// What the guest's chunks hold once laid: nothing, what was at the address before, or what they
  /// already held (a restored machine's).
  private enum Start { case empty, copied, kept }

  /// Maps the guest's chunks at `offsets` over `base`, one after another.
  private func lay(
    _ offsets: [Int], over base: UnsafeMutableRawPointer, pages: Int, starting: Start
  ) -> Bool {
    for (index, offset) in offsets.enumerated() {
      let at = index * WindowsGPURelay.chunk
      let span = min(WindowsGPURelay.chunk, pages - at)
      switch starting {
      case .empty: memset(ram + offset, 0, span)
      case .copied: memcpy(ram + offset, base + at, span)
      case .kept: break
      }
      guard
        mmap(
          base + at, span, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, ramDescriptor,
          off_t(offset))
          != MAP_FAILED
      else { return false }
    }
    return true
  }

  /// Where in guest RAM the large page beginning with `nonce` is.
  private func find(_ nonce: [UInt8]) -> Int? {
    nonce.withUnsafeBytes { wanted in
      stride(from: 0, to: ramSize - WindowsGPURelay.chunk + 1, by: WindowsGPURelay.chunk).first {
        memcmp(ram + $0, wanted.baseAddress!, WindowsGPURelay.nonceSize) == 0
      }
    }
  }

  private func unref(_ resource: UInt32) {
    lock.lock()
    defer { lock.unlock() }
    guard let owned = resources.removeValue(forKey: resource) else { return }
    if let context = contexts[owned.client] {
      stream_renderer_ctx_detach_resource(Int32(context.id), Int32(resource))
    }
    stream_renderer_resource_unref(resource)
    if let (base, pages) = layouts.removeValue(forKey: resource) { munmap(base, pages) }
  }

  // MARK: Save and restore

  /// Into the state directory, while QEMU is stopped and nothing new comes from the guest: gfxstream's
  /// snapshot, and what it does not hold beside it. Done under the lock, so no client's request is
  /// half way through gfxstream.
  private func save() {
    let started = Date()
    try? FileManager.default.removeItem(atPath: statePath)
    try? FileManager.default.createDirectory(atPath: statePath, withIntermediateDirectories: true)
    pthread_rwlock_wrlock(&gate)
    defer { pthread_rwlock_unlock(&gate) }
    if Self.tracing { dumpRings("save") }
    var result: Int32 = lock.withLock {
      var result = stream_renderer_snapshot(statePath)
      if result == 0 {
        let state = State(
          contexts: contexts, resources: resources, nextResource: nextResource, answers: answers)
        if (try? JSONEncoder().encode(state).write(to: file(WindowsGPURelay.stateFile))) == nil {
          result = -1
        }
      }
      return result
    }
    if contexts.isEmpty { result = 0 }
    WindowsGPURelay.note(
      "save -> \(result) in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(contexts.count) contexts"
    )
    write(result, to: WindowsGPURelay.savedFile)
  }

  /// Before the port is served. gfxstream replays the guest's Vulkan as it restores, and memory a
  /// guest blob is imports the blob's pages by address — an address registered when the blob is
  /// made — so each guest blob is made again first, on its pages where QEMU has put them back, in
  /// a context made again for it; gfxstream's restore replaces those with its own and the
  /// registration stays for its import. The ring blobs it restores into memory of its own, which
  /// is laid over with the guest's pages again.
  private func restore() -> Int32 {
    guard let data = try? Data(contentsOf: file(WindowsGPURelay.stateFile)),
      let state = try? JSONDecoder().decode(State.self, from: data)
    else { return -1 }
    // Nothing was drawing: nothing to restore.
    guard !state.contexts.isEmpty else { return 0 }
    lock.lock()
    defer { lock.unlock() }
    for context in state.contexts.values {
      _ = context.name.withUnsafeBufferPointer {
        $0.withMemoryRebound(to: CChar.self) {
          stream_renderer_context_create(
            context.id, UInt32(context.name.count), $0.baseAddress, context.capset)
        }
      }
    }
    for (id, resource) in state.resources where resource.memory == UInt32(STREAM_BLOB_MEM_GUEST) {
      let pages = (Int(resource.size) + 16383) & ~16383
      guard let context = state.contexts[resource.client],
        let base = mmap(nil, pages, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0), base != MAP_FAILED,
        lay(resource.offsets, over: base, pages: pages, starting: .kept)
      else { return -1 }
      layouts[id] = (base, pages)
      var blob = stream_renderer_create_blob(
        blob_mem: resource.memory, blob_flags: resource.flags, blob_id: resource.blobID,
        size: resource.size)
      var handle = stream_renderer_handle(
        os_handle: Int64(Int(bitPattern: base)),
        handle_type: UInt32(STREAM_HANDLE_TYPE_MEM_HOST_POINTER))
      guard stream_renderer_create_blob(context.id, id, &blob, nil, 0, &handle) == 0 else {
        return -1
      }
    }
    let result = stream_renderer_restore(statePath)
    guard result == 0 else { return result }
    for (id, resource) in state.resources
    where resource.memory != UInt32(STREAM_BLOB_MEM_GUEST) && !resource.offsets.isEmpty {
      guard layRing(id, resource.offsets) else { return -1 }
    }
    contexts = state.contexts
    resources = state.resources
    nextResource = state.nextResource
    answers = state.answers
    return 0
  }

  /// With `HUKAN_GPU_TRACE`: each command ring's positions, as gfxstream sees them at the address
  /// it reads and as the guest's page holds them.
  private func dumpRings(_ when: String) {
    lock.lock()
    defer { lock.unlock() }
    for (id, resource) in resources
    where resource.memory != UInt32(STREAM_BLOB_MEM_GUEST) && !resource.offsets.isEmpty {
      var address: UnsafeMutableRawPointer?
      var length: UInt64 = 0
      guard stream_renderer_resource_map(id, &address, &length) == 0, let address else { continue }
      let guest = UnsafeMutableRawPointer(ram + resource.offsets[0])
      func fields(_ base: UnsafeMutableRawPointer) -> String {
        [0, 4096, 8192].map { ring in
          let write = base.load(fromByteOffset: ring + 8, as: UInt32.self)
          let read = base.load(fromByteOffset: ring + 64, as: UInt32.self)
          return "w\(write)/r\(read)"
        }.joined(separator: " ")
      }
      WindowsGPURelay.note(
        "\(when) ring \(id): host \(fields(address)) guest \(fields(guest)) same=\(memcmp(address, guest, 12288) == 0)"
      )
    }
  }

  private func file(_ name: String) -> URL {
    URL(fileURLWithPath: statePath).appendingPathComponent(name)
  }

  /// Says a save or restore is done, and how it went, for the app waiting on it.
  private func write(_ result: Int32, to name: String) {
    try? FileManager.default.createDirectory(atPath: statePath, withIntermediateDirectories: true)
    try? Data(String(result).utf8).write(to: file(name))
  }
}

extension Array where Element == UInt8 {
  fileprivate func u32(_ at: Int) -> UInt32 {
    self[at..<at + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) }
  }

  fileprivate func u64(_ at: Int) -> UInt64 {
    UInt64(u32(at)) | UInt64(u32(at + 4)) << 32
  }

  fileprivate mutating func put32(_ value: UInt32) {
    append(contentsOf: value.littleEndianBytes)
  }

  fileprivate mutating func put64(_ value: UInt64) {
    put32(UInt32(truncatingIfNeeded: value))
    put32(UInt32(truncatingIfNeeded: value >> 32))
  }
}

extension UInt32 {
  fileprivate var littleEndianBytes: [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: self >> (8 * $0)) }
  }
}
