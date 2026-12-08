//! A GPU machine's Vulkan, for the root half: hukan relays a Windows guest's Vulkan to this Mac's
//! GPU through Mesa's gfxstream driver, with a platform of hukan's own (Vendor/build-guest-gpu-
//! windows.sh), over one virtio-serial port this holds for every process using the GPU (the
//! broker, below). The driver and the loader are carried in this binary, so a new driver needs no
//! template, and put in place at every start when they differ, on a machine with hukan's GPU port
//! only. DXVK, which Direct3D reaches it through, is tens of megabytes no other machine should
//! carry, so the app sends it to such a machine itself, into Program Files beside the driver.
//!
//!   - the driver, and its manifest, under Program Files, named in the Khronos loader's registry key
//!     — twice, arm64 and x64: a process loads a driver of its own architecture, and the loader
//!     passes over the manifest whose driver does not load
//!   - the loader, vulkan-1.dll, in System32, where a GPU vendor's driver would have put it, as
//!     ARM64X, which processes of both architectures load
//!   - the right to lock memory, for every user: the driver's memory is large pages, which only a
//!     process holding SeLockMemoryPrivilege gets. A right is read at logon, so one granted here
//!     reaches a user from their next.
//!
//! A file in use — the loader, while a program has it — is left as it is until a later start.

const std = @import("std");
const Io = std.Io;
const agent = @import("../agent.zig");
const w = @import("win32.zig");

const directory = "C:\\Program Files\\Hukan";
/// A driver's manifest, naming it by its path under `gpu`, with JSON's backslashes doubled.
fn manifest(comptime driver: []const u8) []const u8 {
    return "{ \"file_format_version\": \"1.0.1\", \"ICD\": { \"library_path\": \"" ++
        "C:\\\\Program Files\\\\Hukan\\\\gpu\\\\" ++ driver ++
        "\", \"api_version\": \"1.3.0\" } }\r\n";
}
const manifest_paths = [_][]const u8{
    directory ++ "\\gpu\\hukan_gfxstream_icd.json",
    directory ++ "\\gpu\\hukan_gfxstream_icd_x64.json",
};
const files = [_]struct { path: []const u8, data: []const u8 }{
    .{ .path = directory ++ "\\gpu\\libvulkan_gfxstream.dll", .data = @embedFile("gpu/libvulkan_gfxstream.dll") },
    .{ .path = directory ++ "\\gpu\\libvulkan_gfxstream-x64.dll", .data = @embedFile("gpu/libvulkan_gfxstream-x64.dll") },
    .{ .path = manifest_paths[0], .data = manifest("libvulkan_gfxstream.dll") },
    .{ .path = manifest_paths[1], .data = manifest("libvulkan_gfxstream-x64.dll") },
    .{ .path = "C:\\Windows\\System32\\vulkan-1.dll", .data = @embedFile("gpu/vulkan-1.dll") },
    // The GPU shim (gpushim.c), one per architecture: Direct3D reaches DXVK through it without DXVK
    // beside the program. Placed by the root half; loaded and injected by the user half.
    .{ .path = shim_path, .data = @embedFile("gpu/hukan_gpushim.dll") },
    .{ .path = directory ++ "\\gpu\\hukan_gpushim-x64.dll", .data = @embedFile("gpu/hukan_gpushim-x64.dll") },
};

/// The arm64 shim's path: what the user half loads into itself and injects into the shell's
/// explorer. The shim finds its x64 sibling beside it by name.
const shim_path = directory ++ "\\gpu\\hukan_gpushim.dll";

/// Whether hukan's GPU port is there: QEMU names it `dev.hukan.gpu` on a machine with a GPU, and
/// the virtio-serial driver links each port's name into the global namespace.
fn present() bool {
    var target: [256]u16 = undefined;
    return w.QueryDosDeviceW(std.unicode.utf8ToUtf16LeStringLiteral("dev.hukan.gpu"), &target, target.len) != 0;
}

/// Writes `data` to `path` unless it is already there. A DLL a running process still has mapped —
/// the shim in the shell and in this agent, after a hukan update that changed it — cannot be
/// overwritten and is left as it is; the new one takes its place at the guest's next start, when
/// nothing holds the old. Everything else is written as soon as it differs.
fn put(io: Io, path: []const u8, data: []const u8) void {
    const cwd = Io.Dir.cwd();
    const existing = std.heap.page_allocator.alloc(u8, data.len + 1) catch return;
    defer std.heap.page_allocator.free(existing);
    if (cwd.readFile(io, path, existing)) |found| {
        if (std.mem.eql(u8, found, data)) return;
    } else |_| {}
    if (std.fs.path.dirname(path)) |parent| cwd.createDirPath(io, parent) catch return;
    cwd.writeFile(io, .{ .sub_path = path, .data = data }) catch return;
}

/// The loader finds the drivers listed under this key, by their manifests' paths, with a value of 0.
fn registerDrivers() void {
    const key_name = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\Khronos\\Vulkan\\Drivers");
    var key: w.HKEY = undefined;
    if (w.RegCreateKeyExW(w.HKEY_LOCAL_MACHINE, key_name, 0, null, 0, w.KEY_SET_VALUE, null, &key, null) != 0) return;
    defer _ = w.RegCloseKey(key);
    const zero: w.DWORD = 0;
    inline for (manifest_paths) |path| {
        _ = w.RegSetValueExW(key, std.unicode.utf8ToUtf16LeStringLiteral(path), 0, w.REG_DWORD, std.mem.asBytes(&zero), @sizeOf(w.DWORD));
    }
}

/// Grants SeLockMemoryPrivilege to BUILTIN\Users; granting it twice does nothing.
fn grantLargePages() void {
    var sid: ?*anyopaque = null;
    if (w.ConvertStringSidToSidW(std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-32-545"), &sid) == 0) return;
    defer _ = w.LocalFree(sid);
    var attributes: w.LSA_OBJECT_ATTRIBUTES = .{};
    var policy: ?*anyopaque = null;
    if (w.LsaOpenPolicy(null, &attributes, w.POLICY_CREATE_ACCOUNT | w.POLICY_LOOKUP_NAMES, &policy) != 0) return;
    defer _ = w.LsaClose(policy);
    const name = std.unicode.utf8ToUtf16LeStringLiteral("SeLockMemoryPrivilege");
    var right: w.LSA_UNICODE_STRING = .{
        .length = name.len * 2,
        .maximum_length = name.len * 2 + 2,
        .buffer = @constCast(name.ptr),
    };
    _ = w.LsaAddAccountRights(policy, sid, @ptrCast(&right), 1);
}

/// The root half, at start, off the start's own thread: what it writes is some tens of megabytes.
pub fn install(served: *const agent.Agent) void {
    const thread = std.Thread.spawn(.{}, installNow, .{served.io}) catch return;
    thread.detach();
}

fn installNow(io: Io) void {
    if (!present()) return;
    const serving = std.Thread.spawn(.{}, broker, .{}) catch null;
    if (serving) |thread| thread.detach();
    grantLargePages();
    for (files) |file| put(io, file.path, file.data);
    registerDrivers();
}

const shim_wide = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files\\Hukan\\gpu\\hukan_gpushim.dll");

/// The user half carries the GPU to the session: the shim into itself, so what the agent runs
/// (a guest_exec command, say) inherits it through the hooked CreateProcessW, and into the shell's
/// explorer, so what the person launches does. The shim is loaded into this process before the
/// caller goes on to serve — so a command is hooked, not racing a thread — waiting a bounded while
/// for the root half to place it (both start at logon) but serving even if it never arrives rather
/// than hanging. The shell, which may not be up yet and must not hold up serving, is left to a
/// thread. Loading the shim twice is harmless, and the shim already in explorer stays until it
/// restarts.
pub fn carry() void {
    if (!present()) return;
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        if (w.LoadLibraryW(shim_wide) != null) break;
        w.Sleep(100);
    }
    const thread = std.Thread.spawn(.{}, injectShellForever, .{}) catch return;
    thread.detach();
}

fn injectShellForever() void {
    var tries: u32 = 0;
    while (tries < 300) : (tries += 1) {
        if (injectShell(shim_wide)) break;
        w.Sleep(100);
    }
}

/// Loads the shim into the shell's explorer by a remote thread calling LoadLibraryW. The shell
/// window names the one explorer that owns the desktop, not a DCOM instance. False until it is up.
fn injectShell(wide: [*:0]const u16) bool {
    const shell = w.GetShellWindow() orelse return false;
    var pid: w.DWORD = 0;
    _ = w.GetWindowThreadProcessId(shell, &pid);
    if (pid == 0) return false;
    // The full set CreateRemoteThread is documented to need; query-limited alone is short on some
    // Windows builds, which would fail the injection the same way on every retry.
    const access = w.PROCESS_CREATE_THREAD | w.PROCESS_QUERY_INFORMATION | w.PROCESS_VM_OPERATION | w.PROCESS_VM_READ | w.PROCESS_VM_WRITE;
    const process = w.OpenProcess(access, 0, pid) orelse return false;
    defer _ = w.CloseHandle(process);
    const bytes = (std.mem.len(wide) + 1) * 2;
    const remote = w.VirtualAllocEx(process, null, bytes, w.MEM_COMMIT_RESERVE, w.PAGE_READWRITE) orelse return false;
    if (w.WriteProcessMemory(process, remote, @ptrCast(wide), bytes, null) == 0) {
        _ = w.VirtualFreeEx(process, remote, 0, w.MEM_RELEASE);
        return false;
    }
    const k32 = w.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return false;
    const load = w.GetProcAddress(k32, "LoadLibraryW") orelse return false;
    const thread = w.CreateRemoteThread(process, null, 0, load, remote, 0, null) orelse {
        _ = w.VirtualFreeEx(process, remote, 0, w.MEM_RELEASE);
        return false;
    };
    defer _ = w.CloseHandle(thread);
    // Free the path only once the thread is done with it; on a timeout leave it mapped rather than
    // pull it out from under a thread still reading it, and say the shim is not in yet so this is
    // tried again. Success is LoadLibraryW having returned a module (a non-zero exit code).
    if (w.WaitForSingleObject(thread, 10000) != w.WAIT_OBJECT_0) return false;
    var loaded: w.DWORD = 0;
    _ = w.GetExitCodeThread(thread, &loaded);
    _ = w.VirtualFreeEx(process, remote, 0, w.MEM_RELEASE);
    return loaded != 0;
}

// MARK: The broker

/// A port has one opener at a time, so this holds it, and every process using the GPU reaches it
/// through this pipe: the driver's half of hukan's protocol (HukanGpuProtocol.h) — a request
/// `op, length, sequence, body`, an answer `status, length, sequence, body` — goes over the pipe as
/// it is, and over the port with the number this gives the process added after the sequence, which
/// the renderer keeps each process's context by. A process that goes is ended on the host.
///
/// This asks again what it hears no answer to in two seconds, under the same sequence, which the
/// renderer answers again rather than carry out twice: a machine saved between a request and its
/// answer has the renderer start afresh from its saved state, with nothing it was sending arriving.
/// For the same reason an answer that stops part way is dropped, and the stream taken up at the
/// next.
const pipe_name = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\pipe\\hukan-gpu");
const port_name = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\Global\\dev.hukan.gpu");
/// SYSTEM and administrators in full; any signed-in user may read and write, which is all a client
/// does — the pipe's default would let them read only. Write is FILE_WRITE_DATA alone, 0x12008b
/// being FILE_GENERIC_READ and that: a pipe's FILE_APPEND_DATA is FILE_CREATE_PIPE_INSTANCE,
/// which GW carries, and would let any process serve instances of this pipe beside the agent's.
const pipe_security = std.unicode.utf8ToUtf16LeStringLiteral("D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x12008b;;;AU)");
const retry_ms = 2000;
/// The renderer refuses more; nothing the driver sends comes near it.
const most = 64 << 20;
const op_end = 7;
const op_reset = 8;

const Client = struct {
    id: u32,
    pipe: w.HANDLE,
    answered: w.HANDLE,
    /// Behind `clients_lock`: the sequence asked and not answered yet, and the answer once it is.
    waiting: bool = false,
    sequence: u32 = 0,
    status: u32 = 0,
    body: []u8 = &.{},
};

var port: w.HANDLE = w.invalid_handle;
var port_writing: w.SRWLOCK = .{};
var clients_lock: w.SRWLOCK = .{};
var clients: std.AutoHashMapUnmanaged(u32, *Client) = .empty;
var next_client: u32 = 1;
const gpa = std.heap.smp_allocator;

/// Runs one read or write on the port to its end, or for `timeout` and no longer: 0 once it has
/// waited that long.
fn portIo(comptime write: bool, buffer: []u8, timeout: w.DWORD) !usize {
    const event = w.CreateEventW(null, 1, 0, null) orelse return error.NoEvent;
    defer _ = w.CloseHandle(event);
    var operation: w.OVERLAPPED = .{ .event = event };
    const count: w.DWORD = @intCast(buffer.len);
    const started = if (write)
        w.WriteFile(port, buffer.ptr, count, null, &operation)
    else
        w.ReadFile(port, buffer.ptr, count, null, &operation);
    if (started == 0 and w.GetLastError() != w.ERROR_IO_PENDING) return error.PortFailed;
    if (w.WaitForSingleObject(event, timeout) == w.WAIT_TIMEOUT) _ = w.CancelIoEx(port, &operation);
    var done: w.DWORD = 0;
    if (w.GetOverlappedResult(port, &operation, &done, 1) == 0) {
        return if (timeout == w.INFINITE) error.PortFailed else 0;
    }
    return done;
}

/// Reads all of `buffer`: false if nothing came within `first_timeout`, or if it stopped part way
/// for longer than an answer takes.
fn portReadAll(buffer: []u8, first_timeout: w.DWORD) !bool {
    var got: usize = 0;
    while (got < buffer.len) {
        const n = try portIo(false, buffer[got..], if (got == 0) first_timeout else retry_ms);
        if (n == 0) return false;
        got += n;
    }
    return true;
}

fn portSend(message: []u8) void {
    w.AcquireSRWLockExclusive(&port_writing);
    defer w.ReleaseSRWLockExclusive(&port_writing);
    var sent: usize = 0;
    while (sent < message.len) {
        const n = portIo(true, message[sent..], w.INFINITE) catch return;
        if (n == 0) return;
        sent += n;
    }
}

/// Hands each answer to the client waiting on it; one for no one, or one asked twice, goes.
fn readAnswers() void {
    while (true) {
        var header: [16]u8 = undefined;
        const whole = portReadAll(&header, w.INFINITE) catch {
            w.Sleep(1000);
            continue;
        };
        if (!whole) continue;
        const length = std.mem.readInt(u32, header[4..8], .little);
        if (length > most) continue;
        const body = gpa.alloc(u8, length) catch continue;
        const complete = portReadAll(body, retry_ms) catch false;
        if (!complete) {
            gpa.free(body);
            continue;
        }
        const sequence = std.mem.readInt(u32, header[8..12], .little);
        const id = std.mem.readInt(u32, header[12..16], .little);
        w.AcquireSRWLockExclusive(&clients_lock);
        defer w.ReleaseSRWLockExclusive(&clients_lock);
        const client = clients.get(id) orelse {
            gpa.free(body);
            continue;
        };
        if (!client.waiting or client.sequence != sequence) {
            gpa.free(body);
            continue;
        }
        client.waiting = false;
        client.status = std.mem.readInt(u32, header[0..4], .little);
        client.body = body;
        _ = w.SetEvent(client.answered);
    }
}

/// Sends `message` — whose header is filled in here but for the op and the body's length — and
/// waits for its answer, asking again every two seconds of silence, for good or `tries` times.
/// The answer's body is the client's to free.
fn ask(client: *Client, message: []u8, sequence: u32, tries: ?u32) bool {
    std.mem.writeInt(u32, message[8..12], sequence, .little);
    std.mem.writeInt(u32, message[12..16], client.id, .little);
    w.AcquireSRWLockExclusive(&clients_lock);
    client.waiting = true;
    client.sequence = sequence;
    w.ReleaseSRWLockExclusive(&clients_lock);
    portSend(message);
    var asked: u32 = 1;
    while (true) {
        const woken = w.WaitForSingleObject(client.answered, retry_ms);
        w.AcquireSRWLockExclusive(&clients_lock);
        const still = client.waiting;
        const giving_up = still and woken == w.WAIT_TIMEOUT and tries != null and asked >= tries.?;
        if (giving_up) client.waiting = false;
        w.ReleaseSRWLockExclusive(&clients_lock);
        if (!still) return true;
        if (giving_up) return false;
        if (woken != w.WAIT_TIMEOUT) continue;
        portSend(message);
        asked += 1;
    }
}

fn pipeAll(comptime write: bool, pipe: w.HANDLE, buffer: []u8) bool {
    var done: usize = 0;
    while (done < buffer.len) {
        var n: w.DWORD = 0;
        const count: w.DWORD = @intCast(buffer.len - done);
        const ok = if (write)
            w.WriteFile(pipe, buffer.ptr + done, count, &n, null)
        else
            w.ReadFile(pipe, buffer.ptr + done, count, &n, null);
        if (ok == 0 or n == 0) return false;
        done += n;
    }
    return true;
}

/// One process, for as long as its end of the pipe is open: its requests in turn, each answered
/// before the next is read, the way the driver sends them.
fn serveClient(client: *Client) void {
    while (true) {
        var header: [12]u8 = undefined;
        if (!pipeAll(false, client.pipe, &header)) break;
        const length = std.mem.readInt(u32, header[4..8], .little);
        if (length > most) break;
        const message = gpa.alloc(u8, 16 + length) catch break;
        defer gpa.free(message);
        @memcpy(message[0..8], header[0..8]);
        if (!pipeAll(false, client.pipe, message[16..])) break;
        _ = ask(client, message, std.mem.readInt(u32, header[8..12], .little), null);
        var answer: [12]u8 = undefined;
        std.mem.writeInt(u32, answer[0..4], client.status, .little);
        std.mem.writeInt(u32, answer[4..8], @intCast(client.body.len), .little);
        std.mem.writeInt(u32, answer[8..12], client.sequence, .little);
        const sent = pipeAll(true, client.pipe, &answer) and pipeAll(true, client.pipe, client.body);
        gpa.free(client.body);
        client.body = &.{};
        if (!sent) break;
    }
    // Gone: what it made on the host goes too — unless the renderer has gone, and it with it.
    var end: [16]u8 = @splat(0);
    std.mem.writeInt(u32, end[0..4], op_end, .little);
    if (ask(client, &end, client.sequence +% 1, 5)) gpa.free(client.body);
    w.AcquireSRWLockExclusive(&clients_lock);
    _ = clients.remove(client.id);
    w.ReleaseSRWLockExclusive(&clients_lock);
    _ = w.DisconnectNamedPipe(client.pipe);
    _ = w.CloseHandle(client.pipe);
    _ = w.CloseHandle(client.answered);
    gpa.destroy(client);
}

/// A client numbered `id`, or the next number free when null.
fn register(pipe: w.HANDLE, id: ?u32) ?*Client {
    const answered = w.CreateEventW(null, 0, 0, null) orelse return null;
    const client = gpa.create(Client) catch {
        _ = w.CloseHandle(answered);
        return null;
    };
    w.AcquireSRWLockExclusive(&clients_lock);
    defer w.ReleaseSRWLockExclusive(&clients_lock);
    if (id) |own| {
        client.* = .{ .id = own, .pipe = pipe, .answered = answered };
    } else {
        // Zero is the broker's own number; one still in use is passed over.
        while (next_client == 0 or clients.contains(next_client)) next_client +%= 1;
        client.* = .{ .id = next_client, .pipe = pipe, .answered = answered };
        next_client +%= 1;
    }
    clients.put(gpa, client.id, client) catch {
        _ = w.CloseHandle(answered);
        gpa.destroy(client);
        return null;
    };
    return client;
}

/// Opens the port, tells the renderer every client before this one has gone, and takes processes
/// on the pipe for good.
fn broker() void {
    while (true) {
        port = w.CreateFileW(port_name, w.GENERIC_READ | w.GENERIC_WRITE, 0, null, w.OPEN_EXISTING, w.FILE_FLAG_OVERLAPPED, null);
        if (port != w.invalid_handle) break;
        w.Sleep(2000);
    }
    const reader = std.Thread.spawn(.{}, readAnswers, .{}) catch return;
    reader.detach();
    const own = register(w.invalid_handle, 0) orelse return;
    var reset: [16]u8 = @splat(0);
    std.mem.writeInt(u32, reset[0..4], op_reset, .little);
    // Under a sequence of this process's own: the renderer outlives an agent, and would answer the
    // last one's reset from its record rather than carry this one out.
    _ = ask(own, &reset, w.GetCurrentProcessId(), null);
    gpa.free(own.body);
    own.body = &.{};

    var descriptor: ?*anyopaque = null;
    if (w.ConvertStringSecurityDescriptorToSecurityDescriptorW(pipe_security, w.SDDL_REVISION_1, &descriptor, null) == 0) return;
    var security: w.SECURITY_ATTRIBUTES = .{ .descriptor = descriptor };
    // The first instance is made with FILE_FLAG_FIRST_PIPE_INSTANCE, so a process that took the
    // name first fails this rather than being served the GPU's clients.
    var first = true;
    while (true) {
        const flags = w.PIPE_ACCESS_DUPLEX | (if (first) w.FILE_FLAG_FIRST_PIPE_INSTANCE else 0);
        const mode = w.PIPE_TYPE_BYTE | w.PIPE_READMODE_BYTE | w.PIPE_WAIT | w.PIPE_REJECT_REMOTE_CLIENTS;
        const pipe = w.CreateNamedPipeW(pipe_name, flags, mode, w.PIPE_UNLIMITED_INSTANCES, 64 << 10, 64 << 10, 0, &security);
        if (pipe == w.invalid_handle) {
            w.Sleep(2000);
            continue;
        }
        first = false;
        if (w.ConnectNamedPipe(pipe, null) == 0 and w.GetLastError() != w.ERROR_PIPE_CONNECTED) {
            _ = w.CloseHandle(pipe);
            continue;
        }
        const client = register(pipe, null) orelse {
            _ = w.CloseHandle(pipe);
            continue;
        };
        const thread = std.Thread.spawn(.{}, serveClient, .{client}) catch {
            w.AcquireSRWLockExclusive(&clients_lock);
            _ = clients.remove(client.id);
            w.ReleaseSRWLockExclusive(&clients_lock);
            _ = w.DisconnectNamedPipe(pipe);
            _ = w.CloseHandle(pipe);
            _ = w.CloseHandle(client.answered);
            gpa.destroy(client);
            continue;
        };
        thread.detach();
    }
}
