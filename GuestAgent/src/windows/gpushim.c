// hukan's GPU shim, built by Vendor/build-guest-gpu-windows.sh, carried in the guest agent and put
// in place by its gpu.zig, loaded into a process (and, through CreateProcess, its children) so
// Direct3D reaches DXVK without DXVK being placed beside the program or in System32. The agent's
// user half loads it into itself — so what the agent runs inherits the GPU — and into the shell's
// explorer — so what the person launches does. Two things:
//
//   - preload: DXVK's d3d11.dll and dxgi.dll are loaded by full path at attach, so the loader
//     returns them when the program later asks for "d3d11.dll" / "dxgi.dll" by name — the dynamic
//     case. DXVK on Vulkan reaches hukan's GPU.
//   - patch: a program that imports those DLLs statically is bound to System32's by the loader
//     before any DllMain runs, so the preload cannot win the name; the shim rewrites such a
//     program's import thunks to DXVK's functions instead (patchImports).
//   - propagate: CreateProcessW is detoured so every child is started with this same shim, in the
//     child's own architecture (an arm64 shell carries the GPU to x64 programs too), which is how a
//     shell, the desktop, a launcher carry the GPU to what they run.
//
// Processes under C:\Windows are left alone: the desktop's own Direct3D is Windows', composed as
// always; so is the agent, which only propagates.
//
// The preload loads DXVK under the loader lock, as placing DXVK beside a program would have the
// loader do anyway — DXVK's own DllMain is trivial and it pulls in only dxgi (preloaded first) and
// DLLs already mapped, so it does not reach for the lock in a way that would deadlock. One case is
// left: a process that both imports Direct3D statically (patched) and, in a plugin, loads it by
// name later — the name returns the System32 copy that the static import had already pulled in, so
// that plugin draws on Windows'. Rare enough to leave. docs/virtual-machines.md has the rest.
#include <windows.h>
#include <detours.h>
#include <psapi.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

static const wchar_t *kDxvkDir = L"C:\\Program Files\\Hukan\\dxvk\\";
static wchar_t gShimPath[MAX_PATH];
// The shim comes in two: hukan_gpushim.dll (arm64) and hukan_gpushim-x64.dll. A child is given the
// one of its own architecture — an arm64 DLL in an x64 child fails to load (0xc000007b) — so an
// arm64 shell carries the GPU to x64 programs too. Both derived from this DLL's own path.
static char gShimArm64[MAX_PATH];
static char gShimX64[MAX_PATH];

static void deriveShimPaths(void) {
    char self[MAX_PATH];
    WideCharToMultiByte(CP_ACP, 0, gShimPath, -1, self, MAX_PATH, NULL, NULL);
    size_t len = strlen(self);
    // stem = path without a trailing "-x64.dll" or ".dll"
    const char *x64suffix = "-x64.dll";
    size_t sx = strlen(x64suffix);
    size_t stem = len;
    if (len >= sx && _stricmp(self + len - sx, x64suffix) == 0) stem = len - sx;
    else if (len >= 4 && _stricmp(self + len - 4, ".dll") == 0) stem = len - 4;
    snprintf(gShimArm64, MAX_PATH, "%.*s.dll", (int)stem, self);
    snprintf(gShimX64, MAX_PATH, "%.*s-x64.dll", (int)stem, self);
}

// The machine type in a program's PE header, or 0 if it cannot be read.
static WORD targetMachine(const wchar_t *exe) {
    HANDLE f = CreateFileW(exe, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (f == INVALID_HANDLE_VALUE) return 0;
    WORD machine = 0;
    DWORD read = 0;
    IMAGE_DOS_HEADER dos;
    if (ReadFile(f, &dos, sizeof dos, &read, NULL) && read == sizeof dos &&
        dos.e_magic == IMAGE_DOS_SIGNATURE &&
        SetFilePointer(f, dos.e_lfanew, NULL, FILE_BEGIN) != INVALID_SET_FILE_POINTER) {
        struct {
            DWORD sig;
            IMAGE_FILE_HEADER file;
        } nt;
        if (ReadFile(f, &nt, sizeof nt, &read, NULL) && read == sizeof nt &&
            nt.sig == IMAGE_NT_SIGNATURE)
            machine = nt.file.Machine;
    }
    CloseHandle(f);
    return machine;
}

// The exe a CreateProcess call will run: the application name if given, else the first token of the
// command line, resolved on PATH. Empty if it cannot be told.
static void resolveTarget(LPCWSTR app, LPCWSTR cmd, wchar_t *out, size_t outLen) {
    wchar_t raw[MAX_PATH] = {0};
    if (app && app[0]) {
        wcsncpy(raw, app, MAX_PATH - 1);
    } else if (cmd && cmd[0]) {
        const wchar_t *p = cmd;
        while (*p == L' ') p++;
        size_t i = 0;
        if (*p == L'"') {
            p++;
            while (*p && *p != L'"' && i < MAX_PATH - 1) raw[i++] = *p++;
        } else {
            while (*p && *p != L' ' && i < MAX_PATH - 1) raw[i++] = *p++;
        }
        raw[i] = 0;
    }
    out[0] = 0;
    if (!raw[0]) return;
    wchar_t *filePart = NULL;
    if (!SearchPathW(NULL, raw, L".exe", (DWORD)outLen, out, &filePart)) wcsncpy(out, raw, outLen - 1);
}

static BOOL underWindows(const wchar_t *exe) {
    wchar_t win[MAX_PATH];
    UINT n = GetWindowsDirectoryW(win, MAX_PATH);
    if (!n || !exe) return FALSE;
    return _wcsnicmp(exe, win, n) == 0;
}

// A process this shim should not preload DXVK into — only carry it to children. The desktop's own
// processes (under C:\Windows) draw with Windows' Direct3D, and the agent is pure propagation: a
// non-D3D process that preloaded DXVK would hold its DLLs open, and the agent, always running, is
// what the app writes DXVK through — it must not be holding the files when a new build is delivered.
static BOOL preloadInThisProcess(void) {
    wchar_t exe[MAX_PATH] = {0};
    GetModuleFileNameW(NULL, exe, MAX_PATH);
    if (underWindows(exe)) return FALSE;
    const wchar_t *base = wcsrchr(exe, L'\\');
    base = base ? base + 1 : exe;
    if (_wcsicmp(base, L"hukan-guest-agent.exe") == 0) return FALSE;
    return TRUE;
}

// DXVK's DLLs, dxgi before d3d11 so d3d11's own dxgi import binds to DXVK's. Each is loaded by full
// path and kept, so the loader hands it back when a program loads "d3d11.dll" by name (the dynamic
// case) and so its exports are there to point a static importer's bound thunks at (patchImports).
static const struct {
    const wchar_t *name;
    const char *ansi;
} kDxvkDlls[] = {
    {L"dxgi.dll", "dxgi.dll"},         {L"d3d11.dll", "d3d11.dll"}, {L"d3d10core.dll", "d3d10core.dll"},
    {L"d3d9.dll", "d3d9.dll"},         {L"d3d8.dll", "d3d8.dll"},
};
enum { kDxvkCount = sizeof kDxvkDlls / sizeof kDxvkDlls[0] };
static HMODULE gDxvk[kDxvkCount];

static void preloadDxvk(void) {
    for (int i = 0; i < kDxvkCount; i++) {
        wchar_t path[MAX_PATH];
        wcscpy(path, kDxvkDir);
        wcscat(path, kDxvkDlls[i].name);
        gDxvk[i] = LoadLibraryExW(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    }
}

// The DXVK module standing in for an imported DLL by name, or null if that DLL is not one of ours.
static HMODULE dxvkFor(const char *dll) {
    for (int i = 0; i < kDxvkCount; i++)
        if (_stricmp(dll, kDxvkDlls[i].ansi) == 0) return gDxvk[i];
    return NULL;
}

// Rewrites one loaded module's import table: where it imports a Direct3D DLL of ours, each bound
// thunk is pointed at DXVK's function of the same name. A statically imported DLL is bound by the
// loader before any DllMain runs, so preloading cannot win its name — this redirects what is
// already bound. DXVK's own modules are rewritten too: a program that already loaded System32's
// dxgi left DXVK's d3d11 bound to it, and this points that back at DXVK's dxgi, or the device comes
// up on Windows' dxgi and enumerates Windows' adapter (WARP).
static void patchModule(HMODULE base) {
    BYTE *bytes = (BYTE *)base;
    IMAGE_DOS_HEADER *dos = (IMAGE_DOS_HEADER *)bytes;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return;
    IMAGE_NT_HEADERS *nt = (IMAGE_NT_HEADERS *)(bytes + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return;
    IMAGE_DATA_DIRECTORY dir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
    if (!dir.VirtualAddress) return;
    for (IMAGE_IMPORT_DESCRIPTOR *desc = (IMAGE_IMPORT_DESCRIPTOR *)(bytes + dir.VirtualAddress);
         desc->Name; desc++) {
        HMODULE dxvk = dxvkFor((const char *)(bytes + desc->Name));
        if (!dxvk) continue;
        // The original-thunk table names each import. Without it (a module with bound imports) the
        // first thunk already holds resolved addresses, not names, so the identities cannot be read
        // here — leave such an import rather than read an address as a name pointer and fault.
        if (!desc->OriginalFirstThunk) continue;
        IMAGE_THUNK_DATA *from = (IMAGE_THUNK_DATA *)(bytes + desc->OriginalFirstThunk);
        IMAGE_THUNK_DATA *iat = (IMAGE_THUNK_DATA *)(bytes + desc->FirstThunk);
        for (; from->u1.AddressOfData; from++, iat++) {
            FARPROC fn;
            if (IMAGE_SNAP_BY_ORDINAL(from->u1.Ordinal))
                fn = GetProcAddress(dxvk, (LPCSTR)(ULONG_PTR)IMAGE_ORDINAL(from->u1.Ordinal));
            else
                fn = GetProcAddress(dxvk, ((IMAGE_IMPORT_BY_NAME *)(bytes + from->u1.AddressOfData))->Name);
            if (!fn) continue;
            DWORD old;
            if (VirtualProtect(&iat->u1.Function, sizeof(iat->u1.Function), PAGE_READWRITE, &old)) {
                iat->u1.Function = (ULONGLONG)(ULONG_PTR)fn;
                VirtualProtect(&iat->u1.Function, sizeof(iat->u1.Function), old, &old);
            }
        }
    }
}

// Every module loaded so far — the executable and any DLL it statically pulled in — redirected to
// DXVK. A module loaded later and binding Direct3D statically is rare and not caught here; the
// dynamic path (loading "d3d11.dll" by name) still reaches DXVK through the preload.
static void patchImports(void) {
    HMODULE modules[256];
    DWORD needed = 0;
    if (!K32EnumProcessModules(GetCurrentProcess(), modules, sizeof modules, &needed)) return;
    DWORD count = needed / sizeof(HMODULE);
    if (count > 256) count = 256;
    for (DWORD i = 0; i < count; i++) patchModule(modules[i]);
}

static BOOL(WINAPI *RealCreateProcessW)(LPCWSTR, LPWSTR, LPSECURITY_ATTRIBUTES, LPSECURITY_ATTRIBUTES,
                                        BOOL, DWORD, LPVOID, LPCWSTR, LPSTARTUPINFOW,
                                        LPPROCESS_INFORMATION) = CreateProcessW;

static BOOL WINAPI MyCreateProcessW(LPCWSTR app, LPWSTR cmd, LPSECURITY_ATTRIBUTES pa,
                                    LPSECURITY_ATTRIBUTES ta, BOOL inherit, DWORD flags, LPVOID env,
                                    LPCWSTR dir, LPSTARTUPINFOW si, LPPROCESS_INFORMATION pi) {
    // Give the child the shim of its own architecture. A child whose architecture cannot be told,
    // or which is neither arm64 nor x64 (a 32-bit x86 program, say — DXVK here is arm64 and x64
    // only), is started plainly: never break a launch to carry the GPU.
    wchar_t exe[MAX_PATH];
    resolveTarget(app, cmd, exe, MAX_PATH);
    const char *shim = NULL;
    switch (exe[0] ? targetMachine(exe) : 0) {
        case IMAGE_FILE_MACHINE_ARM64: shim = gShimArm64; break;
        case IMAGE_FILE_MACHINE_AMD64: shim = gShimX64; break;
        default: shim = NULL; break;
    }
    if (shim && GetFileAttributesA(shim) != INVALID_FILE_ATTRIBUTES) {
        LPCSTR dlls[1] = {shim};
        if (DetourCreateProcessWithDllsW(app, cmd, pa, ta, inherit, flags, env, dir, si, pi, 1, dlls,
                                         RealCreateProcessW))
            return TRUE;
    }
    return RealCreateProcessW(app, cmd, pa, ta, inherit, flags, env, dir, si, pi);
}

BOOL WINAPI DllMain(HINSTANCE self, DWORD reason, LPVOID reserved) {
    if (DetourIsHelperProcess()) return TRUE;
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(self);
        GetModuleFileNameW(self, gShimPath, MAX_PATH);
        deriveShimPaths();
        DetourRestoreAfterWith();
        if (preloadInThisProcess()) {
            preloadDxvk();
            patchImports();
        }
        DetourTransactionBegin();
        DetourUpdateThread(GetCurrentThread());
        DetourAttach((PVOID *)&RealCreateProcessW, (PVOID)MyCreateProcessW);
        DetourTransactionCommit();
    } else if (reason == DLL_PROCESS_DETACH) {
        DetourTransactionBegin();
        DetourUpdateThread(GetCurrentThread());
        DetourDetach((PVOID *)&RealCreateProcessW, (PVOID)MyCreateProcessW);
        DetourTransactionCommit();
    }
    return TRUE;
}
