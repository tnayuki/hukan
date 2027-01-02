# Virtual machines

Settled decisions, moved out of CLAUDE.md so it stays loadable. Each bullet is a decision
and the reasoning behind it; read the file before changing the area it covers.

- **A session can have a macOS machine of its own, in this process, as a tab on its desk.** Built
  in on Virtualization.framework rather than driving UTM or tart: what the agent needs — a channel
  into the guest, a per-session copy, a saved state — is the part those tools do not hand over. A
  copy is an APFS clone of a template; closing its tab deletes it, after asking, and quitting saves
  it. **Suspend on the tab's right-click is the same save by hand**, Start in its place once the
  machine is stopped, because macOS runs two macOS guests at once, across every app, and without it
  the only way to free a slot was to delete a copy or quit. The agent's tools are the same verbs —
  `vm_create`, `vm_start`, `vm_suspend`, `vm_delete` — and a session may hold several machines. **Deleting its session deletes it too, and so does closing its repository or its window**,
  each asking first — the window apart from its unsaved-edit prompt, which a quit asks too while
  saving the machines. Keeping the copy for the repository's return was the earlier rule, since
  a reopened repository brings its sessions back to adopt their copies; dropped because a copy
  saved and left behind is out of sight until then, and a copy of tens of gigabytes is forgotten
  that way. A window closed without being asked — never by the person — saves them instead. **A machine tab keeps its
  id across a relaunch**, as a web tab does, through the window's saved state: it is the id the
  agent's `vm_*` calls name. A copy is adopted from the disk only once launching is over, for a
  reload that adopted it before restoration gave it a new tab, and the restored one under the
  agent's id then deferred to it. **Templates are made with
  nothing to answer**, SIP off through Recovery, because a permission prompt with nobody there is a
  wall: a template is for automation and holds nothing worth protecting.
  **Window ▸ Virtual Machines is the store, not a settings window**: every row is a thing on disk,
  nothing in it is a preference. Images and session machines are excluded from Time Machine;
  templates are not.
  **The images templates are made from are a cache, not rows.** New Template names a version —
  the latest macOS, an Ubuntu release, Windows in a language — and the image comes from the cache
  when it is there and is downloaded into it when not, on the build's own row, as the build's first
  part; a template is what was asked for, and an image only the means to it. A newer image replaces
  the older of its line — the other IPSW, the same Ubuntu series and edition, Windows in the same
  language — so the cache stays at one image a line and making a template again downloads nothing.
  What is left to do by hand is to let all of it go, the `…` beside `−`, with what it gives back,
  and not while a template is being made from one. An image nothing names — one put there by an
  older hukan, which also took files and addresses — is never replaced, only let go that way.
  **Only the latest macOS**: an older one was an address the person brought, since nothing lists
  them but third parties, and the cache has no place for an image nobody will fetch again.
  **A kind of machine is shown by a glyph, never a company's logo**: Windows by SF Symbols' four
  panes, which reads as Windows without being Microsoft's mark, and Linux by a penguin of hukan's
  own, drawn as a template in `MachineGlyphs` since SF Symbols has none. UTM bundles the logos
  themselves; that is tolerated rather than permitted, and the monochrome sidebar has no place for
  them anyway.
  **The agent reaches the guest through an agent of hukan's, over vsock**, and tools named for
  where they run: `vm_` acts on the machine from here, `guest_` runs inside it. Creating, first use,
  suspending, saving a template and deleting are each a card. The guest agent is replaced at boot when it
  differs from the one this build ships, so a change to it costs no template.
  **A guest's keyboard is ANSI whatever the Mac's is**, because Virtualization.framework offers
  no other: the type a guest records for a keyboard is not read for its virtual one, a USB one
  instead was tried and fared no better, and every tool built on the framework has the same wall.
  So on a JIS Mac the screen sends what a key prints rather than where it is — a symbol as the
  ANSI keys that type it — and 英数 and かな, which macOS ignores from an ANSI keyboard, are not
  sent at all but turned into the guest's agent selecting the input source. **A Linux guest gets
  a keyboard of its own instead**, which macOS cannot have: its agent makes one through uinput,
  so the guest is put on the jp layout, every key goes by position, and ¥ and ろ — the two keys
  VZ drops — are typed on that keyboard. The guest reads them as a PC's JIS keyboard does, which
  puts a backslash on ろ where a Mac puts an underscore. 英数 and かな still choose the input
  source, by typing GNOME's own Super+Space on it, which reaches Wayland as well as X11; Mozc's
  own on and off keys were the other road, and refused because 24.04's Mozc predates them. What a boot tells the
  guest — that Japanese input, and this Mac's time zone — is told every boot rather than once in
  the template, so a template outlives a change of keyboard or of place.
- **A Linux machine runs in this process, like a macOS one, with Rosetta.** Virtualization.framework
  runs Linux on its generic platform, so everything a macOS machine has — the screen as a view,
  vsock to the agent, a saved state, a share moved with the session — comes with it, and QEMU is
  not needed; Rosetta is the reason to want Linux here at all, since the program to run in it is
  often an x86_64 one with no Arm build (Unity's editor is the case that asked for it). It is not
  Rosetta's general-purpose half, which macOS retires after 27: from 27 the translation for Linux
  guests is part of the system. **Rosetta is the template's choice, on unless turned off**: off,
  the template has no Rosetta share, no binfmt entry and no amd64 package sources, so apt fetches
  arm64 alone; it is decided when the template is made because the guest is set up for it then.
  **Rosetta ignores `MAP_32BIT`**, the flag x86_64 Linux answers with a mapping below 2GB, and
  Mono's JIT — so Unity's editor — aborts on the address it gets instead. So a template with
  Rosetta preloads a library of hukan's into every x86_64 process that places those mappings
  below 2GB itself — an address given with one too, since Mono hints at the end of its last code
  region for each one after the first, and a hint the kernel takes can land anywhere — and passes
  every other mapping to the kernel untouched: every process rather than
  a wrapper around Unity, because Unity is started by its Hub, by a desktop file and by scripts,
  and a fix that holds for one road and not the others is the failure moved somewhere harder to
  see. It is named through the loader's `$LIB`, so an arm64 process finds an empty library under
  the same name instead of a complaint that it is missing.
  **Ubuntu, from its desktop ISO, by its own installer run
  unattended**, as a macOS template is made from its IPSW and a Windows one from its ISO: a cloud
  image was tried first and refused, being a disk with no desktop on it, so every template cost a
  desktop's worth of downloads. Offered by LTS release rather than as "the latest", since which
  release a kept template is decides what runs on it, and read from Canonical's own lists rather
  than a table here. **The install runs with no network, and what the ISO lacks is fetched before
  it, once.** The installer fetched the kernel itself at first — and Japanese input — so a dropped
  connection failed a template minutes in, on an error screen the installer then waits on for
  good. What the ISO lacks is a fact about the ISO, not the release: 26.04.1's install layer
  carries its kernel and only needs keeping from upgrading it, while 24.04.5 has one only in the
  live system. So what is missing — that kernel, `ibus-mozc`, their dependencies — is read from
  Ubuntu's archive as the last part of the ISO's download, checked from Ubuntu's signing key down
  to each package, and kept per ISO beside the virtio-win drivers, which is the same shape:
  fetched once, then a template made with no network at all. Fetched with the ISO rather than
  with the template, since the download is already the moment that wants a connection, and the
  ISO is put in place only once they are all there: a fetch that fails or is cancelled takes the
  ISO with it, so no ISO is used that would have to go back to the network for a template. An ISO
  already in the cache without them has them fetched before the template is begun; the installer
  never fetches packages. **The packages are found by the ISO's checksum, kept on the ISO** as an
  extended attribute by the download, which hashes it anyway: hashing the ISO again to look them
  up costs seven seconds on a 3.8GB ISO, so the builder authenticates them without it. An ISO with
  no checksum on it reads as missing its packages, and is let go with the rest of the cache and
  downloaded again. Letting an ISO go lets its packages go, which were fetched for it alone. It reaches the installer as a repository
  on the answers disc, and the installer is given no network, so nothing it would refresh, update
  or look up can make a template depend on the connection again.
  **The server ISO is the second Ubuntu, for a machine that is only given commands** — a
  worktree's `docker compose` and its tests are the case that asked for it. The desktop ISO
  cannot stand in: its sources are `ubuntu-desktop-minimal` and `ubuntu-desktop` and nothing
  under them, so a desktop with GNOME left unstarted still writes 4.6GB where the server's
  `ubuntu-server` writes 1.34GB, and the ISOs themselves are no smaller one way or the other
  (3.83GB against 3.97 for 24.04.5). Which one an ISO is, is read off what it carries — the
  server's two casper layers, each manifest a diff against the one below — and recorded on the
  template as `server`; the name only steers the window before a template exists. One installer
  road serves both, branched where they differ: the source, codecs (the desktop installer's
  question alone), networkd for NetworkManager, no Japanese input, and none of the sign-in, GPU
  or lock setup. **The account lingers** instead of signing in, since the agent's user half was
  started by the desktop session and a template is finished only once both halves say hello;
  `loginctl enable-linger` runs from cloud-init once the account exists, which is the earliest
  it can. A server's screen tools are refused by hukan rather than left to fail inside the guest.
- **A Linux guest that restarts does so inside the running machine**, measured on GPU machines on
  macOS 27 — so what hukan tells a guest each boot, said once when the machine started, was not
  said again: this Mac's scale, held by a keeper the restart
  ended, fell back to 1×. The agent's hello carries the kernel's boot id, and a new one is the
  guest restarted, which has hukan tell it all again. A boot id rather than a hello going quiet
  for a while, which would be a guess at how long a restart takes.
- **A Linux template that fails says so, by its console, not by a clock**: each of hukan's
  scripts writes its exit status to the serial console the build keeps beside the template, and
  Ubuntu's installer writes its own failure there, so the console is read as it is written and the
  build stops at the first status other than 0, naming the script and the last command its trace
  shows, and keeps the console in `~/Library/Logs`, since the template's folder goes with the
  failure. It had waited an hour, and on a failed DKMS build twice sat on the installer's error
  screen with nothing said; an hour was also a guess at how long a slow install takes.
- **Nothing in a Linux guest updates by itself**, as in a Windows one: apt's daily refresh and
  unattended upgrades are off (a later file than Ubuntu's `20auto-upgrades`), no new release is
  offered, update-notifier — Software Updater's window, and a crash report's question, over the
  screen — does not start, and every snap is held, which snapd takes only while it runs, so at
  the template's first boot (Ubuntu's App Center is a snap, and there is no GNOME Software). apt
  and snap by hand work. Measured on 24.04: nothing ran by itself, and no window came up after an
  `apt-get update` by hand.
  **When the install layer lacks a kernel, the template gets `linux-virtual`**: the release's own
  kernel (GA), not the later one its point releases default to (HWE) — 24.04.5's installer would
  put 26.04's 7.0 on a 24.04 machine, and nothing recorded asked for it — through Ubuntu's meta
  package for a virtual machine. A meta package, so the machine's apt follows the kernel's
  security updates, which come as new packages a concrete image never gets; and that one, since
  `linux-generic` brings the firmware and extra drivers for real hardware: from 24.04's archive
  on 2026-11-19, `linux-virtual` is 21 packages and 123MB from scratch, `linux-image-generic` 34
  and 848MB. It carries the headers too, so a module built against the kernel follows it. An ISO
  whose install layer already includes a kernel (26.04.1) keeps that kernel.
  **Answers-disc debs use short names (`p0.deb`, …), and both indexes use those names.**
  `hdiutil makehybrid -iso -joliet` changes long names and embedded dots in its primary ISO9660
  namespace, which Linux uses here; Joliet or the host's `tar` view can hide that difference.
  A successful recursive copy merely copied those changed names, leaving APT's original filenames
  unresolved. Subiquity's [`AptConfigurer.setup_target`](https://github.com/canonical/subiquity/blob/main/subiquity/server/apt.py)
  binds `/cdrom` to `/target/cdrom`, and curtin's
  [`install_kernel`](https://github.com/canonical/curtin/blob/main/curtin/commands/curthooks.py)
  runs APT in that target: the missing files were already missing by
  their indexed names before either step. Existing snapshots are renamed when making the answers
  disc too. The early command checks every local deb's indexed path, size and SHA256 before success.
  **`autoinstall` reaches the kernel's command line through a boot disk of hukan's**
  carrying the ISO's own GRUB and a menu of its own, since the ISO's menu cannot be edited but by
  keys typed against a timeout. **Its disks are `.cached`, never `.automatic`**: on the automatic
  mode a Linux guest read back pages that were not what it wrote — journald failing, systemd
  killed by SIGILL, the installer aborting — and the same install cached went through clean.
  **GNOME on Wayland, for every release**: 26.04 has no X11 session, and one road for the agent's
  screen tools beats two — X11 was kept on 24.04 first because Unity's editor was supported there
  and the agent spoke X11, and Unity 6.x supports 24.04's Wayland, its editor an X11 app on
  Xwayland. **The agent is Zig**, a static binary with no libc, cross-compiled here; the
  protocol is shared with the macOS and Windows agents, one program for all three — not Swift,
  which cannot build the Windows one from this Mac (see docs/build.md). **Its screen tools go
  through a GNOME Shell extension of hukan's**, since a Wayland compositor lets no outside client
  read the screen, list windows or type, and the extension runs inside it: the screen through `Shell.Screenshot`, windows from mutter, keys and the pointer as
  Clutter virtual devices, over a socket in the user's runtime directory. Not a portal, which asks
  the person on the screen before each picture, and not uinput alone, which can press keys but not
  see. It travels inside the agent, so it needs no template: the root half writes it under
  `/usr/share/gnome-shell/extensions` when it differs, and the user half adds it to the account's
  enabled extensions; GNOME reads its extensions when it starts, so one written under a running
  desktop works from the next sign-in. A key the keymap lacks is dropped on Wayland, where X11
  took a spare keycode for it, so text past ASCII is committed through IBus's panel, which GNOME
  Shell is: the daemon hands it to whatever input context has focus — an X11 app's own on
  Xwayland, the shell's for a Wayland client — and an app with no input
  method gets ASCII only. Keys still carry ASCII, Return and Tab, since a key is what focuses the
  shell's search and what activates; a run of other characters is one commit, as an input method
  would send it (character by character, close together, a Wayland client kept only the last),
  and keys and commits each wait 50–80ms for the other, since they reach a client by different
  roads. The first text typed after the desktop starts can still arrive out of order. The clipboard stays spice-vdagent's,
  which carries it on Wayland as well — measured both ways on 24.04's GNOME 46. Checked end to
  end, through the agent, on 24.04's GNOME 46 and 26.04's GNOME 50. **The
  framework gives a Linux guest a screen and nothing to render with**, so without the GPU below
  drawing is llvmpipe on the CPU. The account takes this Mac's user id,
  so what either side writes in the shared worktree is the same user's.
- **A Linux desktop has a GPU, and it is gfxstream's Vulkan over KosmicKrisp, with the
  guest's own Zink on top.** From macOS 27 a process can implement a virtio device of its own
  (`VZCustomVirtioDeviceConfiguration`), so hukan implements a virtio-gpu that speaks gfxstream:
  the guest's stock kernel driver carries the Vulkan of Mesa's gfxstream driver down it, and
  gfxstream's host half (`Vendor/build-gfxstream.sh`) replays it on KosmicKrisp, Mesa's Vulkan on
  Metal. The guest's OpenGL is Ubuntu's own Zink on that Vulkan, chosen for the device by a drirc,
  so every program gets it with nothing in its environment: **OpenGL 4.6 core, and Vulkan**.
  **Not virgl**, which it was first: virglrenderer replays a guest's OpenGL on the host's — Zink
  over KosmicKrisp, in the renderer — and offered 4.3 of the 4.6 that host had, and the GPU's
  state lived in host GL contexts nothing can save, so such a machine could not be suspended.
  **Not macOS's own OpenGL**, which virgl ran on before that: it stops at 4.1, with no compute
  shaders, so Unity's GPU skinning and its sRGB writes in a linear-space project failed, and
  Unity's announced move to a 4.3 minimum would have stopped its editor starting at all; it is
  also an API Apple deprecated. **Not ANGLE**, the road UTM takes: it is GLES, which caps a guest's
  desktop GL below the 3.2 core Unity's editor needs. What Zink can honestly offer is what the
  Vulkan driver beneath has, and Metal has no geometry shaders or transform feedback: on MoltenVK,
  or on KosmicKrisp as released, that is GL 2.1. KosmicKrisp builds both from compute, as Asahi
  does for Apple's GPUs under Linux — geometry shaders on Mesa's main branch, transform feedback in
  a merge request applied here — and the one extension still missing for 4.6, RGB32 texel buffers,
  a format Metal lacks before Apple family 11, is patched into KosmicKrisp
  (`Vendor/mesa-kosmickrisp-rgb32-texel-buffer.patch`): such a view is bound as R32 over the same
  bytes, three times as wide, and the shader reads three texels.
  **The guest's Vulkan driver is hukan's, carried in the agent**: Ubuntu's Mesa has a gfxstream
  driver too, but one too old for Zink and without what a buffer shared with the desktop needs, so
  one built from a pinned Mesa commit (`Vendor/build-guest-gpu.sh`) is put in place by the agent's
  root half at each start, on a machine with the device only, and Ubuntu's manifest for its own is
  diverted, which apt keeps across upgrades. A new driver needs a new agent, not a new template.
  **It comes in two architectures**, since what Rosetta runs loads Mesa of its own: Unity's editor
  is x86_64, and with only an arm64 driver its Zink found no device and it drew on llvmpipe, at GL
  4.5. The manifest names the driver without a directory, so each architecture's loader takes the
  one in its own library directory.
  **A blob the guest maps is a Metal heap of KosmicKrisp's**, which it hands out only when built
  for the macOS platform; the renderer passes it to this process as a Mach memory entry, and the
  device maps it into its shared memory region at the place the guest chose. That region is
  mapped in the host's 16K pages and virtio_gpu places blobs on the guest's 4K, so a template made
  with a GPU builds a module with DKMS (`Resources/hukan-gpu-align`) that has virtio_gpu place them
  on 64K; DKMS builds it again for each kernel apt brings.
  **The renderer is a process of its own, one per machine**: this executable started again with
  `--gpu-renderer`. gfxstream's renderer is one per process, and the Vulkan driver it loads is
  KosmicKrisp, by path, with no Vulkan loader between them (a few calls of gfxstream's that went
  through the loader's table are patched, `Vendor/gfxstream-hukan.patch`, which says why hunk by
  hunk). The device in this process only forwards requests, over a socket; guest RAM goes to the
  renderer once, as a Mach memory entry handed over through a bootstrap name only it is told (the
  rendezvous Chromium uses). **Guest RAM is mapped anew at each device reset**: a guest rebooting
  in place is given its RAM elsewhere, and a mapping kept across the reset showed the new boot the
  last one's memory wherever the guest drew in its own — the boot splash and the cursor came up
  as noise; one kept for the life of the device was the fix for a restored machine that could not
  map it again, which it can once the first mapping is let go. Right after a reset the new RAM
  cannot be mapped for a moment, so the device asks again every 50 ms for up to five seconds and
  holds the guest's requests meanwhile, rather than answering them with errors. **The guest's screen is read back into two IOSurfaces**, taken in
  turn, which the tab's layer shows; a device reset takes the layer down, frame and cursor, until
  the new renderer's first frame, and VZ's screen beneath shows meanwhile — the old driver's last
  frame stayed up through the reboot otherwise. **VZ's own screen stays, for input and for a reset**:
  `VZVirtualMachineView` hands the keyboard and pointer to a guest only through a screen of VZ's,
  so it is kept, left alone by the guest — mutter is told by udev tags at each boot to take the
  GPU's card as its primary and ignore VZ's — and the GPU follows its size, which keeps fit, fixed
  and agent-set resolutions working unchanged. Socket writes are queued and nonblocking on both
  ends: a full socket must leave the queue free to read replies and handle a reset or stop. A
  reset replaces the renderer; releasing the VM owner also shuts its GPU down permanently, so a
  late DRIVER_OK cannot start it again. The renderer watches its parent's exit on its own.
  **The device answers the guest's capset questions itself** once it knows them: the guest's
  kernel waits five seconds for them and then boots on llvmpipe, and a boot resets the device
  several times, each a new renderer that took two to twelve seconds to start. The device asks
  each renderer for them as it starts and keeps them in memory, which a boot's first renderer, at
  the firmware's DRIVER_OK, has answered before the kernel asks; a file would have had to be told
  apart per build and per Mac.
  **A renderer that dies leaves the machine running**: its blobs stay in the region — the guest
  still has them mapped, and a guest touching a page taken out from under it stopped the whole
  machine with an internal Virtualization error — and what the guest was waiting on is answered
  with an error. The desktop stops drawing until the guest restarts, which brings a new renderer.
  **A guest's semaphore export is answered with one fence per device.** There is no sync fd on
  macOS, so the patch answers an export with a fence signalled from the start; it made a new one
  per export and never destroyed it, and each is a `MTLSharedEvent` of KosmicKrisp's, of which a
  process gets 65,510. After that every new one is nil and every wait fails at once, so the renderer
  aborted on a `VK_TIMEOUT` (or crashed in a wait) after some twenty minutes of drawing. One fence a
  device, never reset, passes any number of waits and goes with its device.
  **Such a machine suspends like any other.** gfxstream snapshots its Vulkan state, captured from
  the renderer's start, beside the machine's own state; the device saves which blobs were mapped
  where, and a restored machine resumes only once the new renderer has handed each of them over
  again and they are mapped. gfxstream does not save a timeline semaphore's value, which left a
  restored guest's frames waiting on one forever, so the patch saves and signals it. A restore
  needs the machine identifier and MAC address it was saved with, which a machine keeps.
  **Every desktop template made on macOS 27 has it; nothing asks.** It was a checkbox, off by
  default, from when such a machine could not be suspended; since it can, going without only
  leaves the desktop on llvmpipe, and a box forgotten means making the template again. A server has
  nothing to draw, and an older macOS has no custom virtio devices, so those go without. It is
  settled when the template is made and kept by its copies, since the guest is set up then, so
  templates from before stay as they are. The price: a template whose DKMS module will not build
  fails, with no box to clear.
- **A Windows machine runs in QEMU from Homebrew, because Virtualization.framework cannot run
  Windows.** It is the one kind of machine that is not in this process. QEMU is a dependency of
  the cask, as ripgrep is: hukan is built for one person, who uses Windows guests, so the size it
  adds is paid by the one person it is for. **A machine is held at the QEMU machine type it was
  made on** — `virt-11.1`, recorded with it, never the bare `virt`, which means whichever QEMU is
  installed now — because a saved state only loads into the hardware it was saved from, and a
  versioned type is QEMU's promise to keep building that hardware; a Homebrew upgrade must not
  strand a saved machine. A state that will not load all the same is thrown away on the spot and
  the machine boots from its disk, as a macOS one does, rather than left for someone to find.
  There is **no TPM**: Setup's checks are turned
  off by the answer file, and nothing a template is for needs one, which is one program fewer beside
  every machine. **Its screen is spoken to over a unix socket by a small client of hukan's own**,
  since RoyalVNCKit connects only to a host and a port and a listener on localhost is open to every
  process here; having one server to talk to is what keeps that client small. **Keys go by physical
  position, so a guest's layout has to match the Mac's keyboard**, and it is compared when a machine
  starts rather than settled in the template, so a Mac whose keyboard has changed needs no new one:
  the price is one automatic restart the first time they differ. **The worktree is shared over
  SMB, by a Samba the cask depends on and started for each connection the guest makes**, the way
  QEMU's own `smb=` does it, so nothing listens on this Mac; the configuration is hukan's, and what it shares is one link to the
  worktree, which is what lets a session's move reach a running guest — the link is repointed, and
  the guest's connections are ended so it reconnects onto the new one, samba having resolved the
  link once per connection — but only once nothing is open through them, since a connection cut
  under a write leaves the file half-written, so until then the guest goes on seeing the old one. **The link is the share's root, so the worktree is `W:\` and not a
  folder in it**: samba's wide links are all or nothing, and let out for a link at the top they
  let out every link in the worktree too — a repository carrying `host -> /` was this whole Mac to
  the guest. With the link as the root none are needed, and a link inside the worktree is followed
  only while it stays inside it.
  SPICE's WebDAV, UTM's road, needs a SPICE client and a QEMU built with it, which Homebrew's is
  not; virtiofs needs a daemon that runs only on Linux, and Windows has no 9p client.
- **A Windows machine has a GPU, and its Vulkan reaches gfxstream over virtio-serial**, not
  a virtio-gpu: QEMU from Homebrew can host no device of hukan's (no vhost-user) and has no 3D
  virtio-gpu of its own (no virglrenderer), and Windows has no 3D driver for one — virtio-win's
  `viogpu3d` is virgl's, OpenGL and Direct3D 10, unmerged since 2023, and a WDDM driver of hukan's
  would need test signing. A virtio-serial port needs neither: QEMU has it and the agent already
  runs on Windows' signed driver for it. The guest's driver is Mesa's gfxstream driver, whose
  Windows platform upstream is empty, filled in by hukan (`Vendor/mesa-gfxstream-windows-guest.patch`,
  `Vendor/build-guest-gpu-windows.sh`) and carried in the agent, which puts it in place at each
  start, with the Khronos loader in System32, as Linux's is. **Nothing large crosses a port**: a
  round trip measured 54µs at the median and a triangle drew at some 290 frames a second, but
  memory goes through **guest RAM QEMU keeps in a file it shares with the renderer** — `/dev/fd`
  and a POSIX shared memory object were tried and QEMU takes neither for RAM. **Only a quarter of
  it, the guest's second NUMA node**: macOS writes a shared file's pages back to disk as they are
  dirtied — a gigabyte dirtied was on disk ten seconds later, and a file unlinked first was too,
  later — so all of guest RAM shared was all of what Windows writes to memory written to the SSD
  as well. The guest's driver takes its pages from the last node (`VirtualAllocExNuma`), and
  Windows gives them from there. A blob is the guest's
  own 2MB large pages, physically contiguous, which a process gets only with SeLockMemoryPrivilege
  (the agent grants it to Users; it reaches a user at their next logon); each page starts with a
  nonce the renderer finds in the file at 2MB steps, in milliseconds, so no driver in the guest is
  needed to name a physical address. Vulkan memory is gfxstream's guest-handle flow, which Linux
  hosts serve with udmabuf: the guest's pages, laid side by side at one address in the renderer,
  imported by KosmicKrisp as host memory (`VK_EXT_external_memory_host`, 16K-aligned), so the GPU
  and the guest read and write the same bytes. **Tiled images get a device-local memory type of
  their own** — KosmicKrisp has one type, host-visible, and Metal will not put an optimally tiled
  image on imported memory — which the renderer asks gfxstream for (`GFXSTREAM_GUEST_PAGE_MEMORY`)
  and a Linux machine's does not, since its shared images must stay host-visible. The command ring,
  a blob gfxstream makes, has its memory laid over with the guest's pages instead, which only
  memory the CPU alone reads allows. **A swapchain is drawn by the CPU**: WSI copies each frame
  into a GDI bitmap and blits it to the window, as Mesa does for a driver with no display of its
  own — Windows' desktop composes it, on the CPU as always. **Only BGRA swapchains are offered**:
  WSI copies an image's bytes as they are into the bitmap, whose pixels are blue, green, red, and
  Unity's editor through DXVK — an RGBA back buffer, so an RGBA swapchain — came out with red and
  blue swapped; offered BGRA alone, DXVK draws its RGBA into BGRA on the GPU. **One port, held by the agent, for
  every process**: a virtio-serial port opens for one process at a time, so the root half of the
  agent holds the GPU's and takes processes on a named pipe (`\\.\pipe\hukan-gpu`, which any
  signed-in user may write to), numbering each; the renderer keeps a gfxstream context a number,
  carries out each number's requests in order on a queue of its own, so one waiting on the GPU
  holds up no other, and ends one when the agent says its pipe closed — which QEMU would never have
  said of a port. A port per process was tried first: fourteen of them, on two virtio-serial devices
  of their own, since Windows' driver fails to add an eighth port to a device (QEMU logs "Guest
  failure in adding port"); that capped the processes drawing at fourteen, which a program per
  window, or Windows' own processes on the GPU some day, would outrun. The pipe costs a round trip:
  65µs straight to the port at the median, 125µs through the agent, measured with nothing else
  drawing — and a frame's round trips are few, the commands themselves going through the ring in
  shared memory, and only waking the renderer, making a blob or waiting on one crossing the port.
  Direct3D 8 to 11 is DXVK, on that Vulkan, in `C:\Program Files\Hukan\dxvk` — not System32, whose
  Direct3D the desktop draws with. **A program reaches it through hukan's GPU shim** (`gpushim.c`,
  built with Microsoft Detours, carried in the agent and placed by its `gpu.zig` like the driver),
  not by DXVK being put beside the program: the shim, loaded into a process, loads DXVK's `d3d11.dll`
  and `dxgi.dll` by their full path, so the loader hands those back when the program later asks for
  them by name — the dynamic case — and, for a program that imports them statically (the loader
  binds those to System32 before any `DllMain` runs, too early for the preload to win the name),
  rewrites the import thunks of every loaded module to DXVK's functions, DXVK's own modules included
  so DXVK's `d3d11` points at DXVK's `dxgi` rather than the System32 one it bound to. It hooks
  `CreateProcessW` to carry itself into every child, in the child's own architecture — so an arm64
  shell carries the GPU to x64 programs too (`0xc000007b` otherwise). **The
  shim reaches the session by two injections the agent's user half makes**: into itself, so a
  program the agent runs (a `guest_exec`) inherits the hook, and into the shell's explorer — the one
  `GetShellWindow` names, by a remote thread calling `LoadLibraryW`, not a start-with-DLL since the
  shell is up before the agent — so what the person launches from the desktop, the Start menu or Run
  inherits it, children and grandchildren down. **Windows' own processes and the agent do not
  preload DXVK, only propagate it**: a process under `C:\Windows` draws with Windows' Direct3D, and
  the agent, always running, would otherwise hold DXVK's DLLs open and the app writes a new build of
  them through it. Where the shim does not preload, a program keeps Windows' own Direct3D; where it
  does, Direct3D is DXVK's, and a GPU that cannot be reached is DXVK's failure to report, not a
  silent return to Windows' — on a GPU machine the agent holds the port, so the renderer is there. **AppInit_DLLs, the obvious way in, does not fire for native arm64 processes** on
  Windows on Arm (only for x64 under emulation; measured, Secure Boot off and the DLL ARM64X), which
  is why the shim is injected rather than listed. **DXVK is sent by the app, to a machine with a GPU
  only**: at some 34MB it would have grown the agent tenfold, and the agent is read back at every
  boot of every Windows machine to be compared; a stamp of the bundle's DLLs left beside them says
  whether a guest has this build's. The shim, a few hundred KB, is small enough to ride in the agent.
  A shim the shell and the agent already hold mapped is not replaced when a hukan update changes it —
  Windows will not overwrite a mapped image, and prising it loose is not worth the trouble — so a
  changed shim takes over at the guest's next start, when nothing holds the old. DXVK needs
  `fillModeNonSolid`, which KosmicKrisp lacked until
  `Vendor/mesa-kosmickrisp-polygon-mode.patch`. **x64 programs get a driver of their own**: a
  process loads drivers of its architecture, so the loader is ARM64X — one System32 holds — and the
  driver comes twice, arm64 and x64, each named by a manifest of its own, the loader passing over
  the one that does not load. Mesa does not build as ARM64X: it did, but an x64 process calling it
  jumped to address zero, its entry points' weak symbols having come out null on that side. The x64
  driver runs under emulation with its program; a Direct3D 11 test drew 300 frames in 0.92s as x64
  and 0.87s as arm64. **Such a machine suspends with programs drawing**, as a Linux one does: with
  QEMU stopped, the app has the renderer save gfxstream's snapshot and what gfxstream does not hold —
  each process's context, each blob's pages as offsets in the shared node, and each process's last
  answer — and a resumed guest is let carry on only once a new renderer has restored them. gfxstream
  replays the guest's Vulkan as it restores, and memory that is a guest blob imports the blob's
  pages by an address registered when the blob is made, so each guest blob is made again first, in
  a context made again for it; the command ring it restores into memory of its own is laid over with
  the guest's pages again. Three things stood in the way, each measured: **a request on the port when
  the machine was saved lost its answer** and the guest's driver waited for it for ever, so a
  request carries a sequence, the agent asks it again after two seconds of silence, and the renderer
  answers it from its record when it was already carried out — an answer that stopped part way is
  dropped by the agent, and the stream taken up at the next; **a swapchain's blit replayed nothing** — WSI
  records the command buffer that copies a frame into the guest's memory once, when the swapchain is
  made, and gfxstream's snapshot does not bring a recorded command buffer's commands back — so the
  program went on drawing and the window showed its last frame, and swapchain images are linear ones
  in the guest's memory, with no blit (measured no slower: 375 against 203 frames a second at
  640×480); and a compute loop reading back every round through a save stayed correct throughout,
  fence or none, which is what placed the fault in the blit. **Every template made has the
  GPU**, as Linux's desktops do, on any macOS, since it is no device of Virtualization.framework's;
  one made without it stays so. The shared node still costs
  disk writes for what Windows puts there; a RAM disk would take them, for that much memory again.
- **Every machine plays on the Mac's sound output, and none hears its microphone**: an input would
  have macOS ask the person for theirs, for a guest an agent drives. macOS and Linux guests get
  Virtualization.framework's virtio sound device. **A Windows guest gets HD Audio**
  (`intel-hda` with `hda-output`), which Windows on Arm carries a driver for: a 440Hz tone recorded
  from QEMU came out whole. USB audio works in Windows too, and can be plugged into a running
  machine, but QEMU cannot save one, so a machine with it could not be suspended. **A machine gets
  its sound as it boots, and its manifest says so** (`sound`): a saved state resumes only into the
  devices it was saved with, and Virtualization.framework answers any other set by refusing the
  state, which would have thrown away every machine suspended before there was sound. Those resume
  without, and have it from their next boot.
- **Nothing in a Windows guest updates by itself**: a machine an agent drives was otherwise
  restarted, or shown a prompt over its work, by nobody's choice; checking for updates by hand
  still works. Group Policy's values are written in WinPE, into the registry of a Windows that has
  never started: "Configure Automatic Updates: Disabled" (`NoAutoUpdate`), which Pro honours,
  stops Windows Update's own scans and installs but **not the drivers Windows fetches for its
  devices** — measured: a driver update came down and was installed 38 seconds after a boot, by
  the Device Driver Retrieval Client. So Windows Update is also not searched for a device's
  driver (`SearchOrderConfig`), nor its metadata fetched, nor drivers taken with quality updates;
  and the Store's apps are not downloaded. Written before the first boot because that boot is
  when Windows first looks for its devices' drivers. Measured again with them, nothing was scanned
  or fetched by itself, though Settings still says it checks daily and shows no "managed by your
  organization": what it says is not what it does. **Edge updates itself apart from all that**, and
  brings Copilot in with it: over 5GB written in the first eight minutes of every copy, the old
  version kept beside the new. Its updater's own policies are ignored unless the machine is managed
  (its log says "Machine is not Enterprise Managed"), so what starts it is stopped at the first
  logon: its two scheduled tasks disabled, its service left to be started on demand — opening Edge's
  About page still updates it. Measured with them, a copy grew 0.37GB in that time. What is left is
  the Store's setup acquisition, which installs a few apps and runtimes (Widgets, Start Experiences,
  Windows App Runtime) a couple of minutes into each copy's first boot, and so is not stopped.
- **A Windows guest shows no notifications**, every app's toasts included, and Windows is told not
  to offer its own: "finish setting up your device", tips, suggestions and Start's recommendations.
  Each came up over an agent's work and into its screenshots. They are the account's settings, so
  the first logon's script writes them as the account, not WinPE. Toasts were measured: with
  `ToastEnabled` 0 one still showed until the notification service (`WpnUserService`) restarted,
  and then none did; the script restarts nothing, since the template shuts down after it and each
  copy signs in anew. **Windows Security's do not heed it** — that Defender is off, some four
  minutes into a boot, with every other toast stopped — so its policy (`DisableNotifications`) goes
  in from WinPE with the updates'. The suggestions were set but not waited out.
- **Windows is downloaded as Microsoft's ESD and made into an ISO here**, because an ISO has no
  address to fetch it from: Microsoft's page issues one per visit, for a day, and refuses scripted
  visitors. The ESD is what the Media Creation Tool fetches, from Microsoft's CDN at a fixed
  address with its SHA-256 in a catalog Microsoft signs. **The catalog is read when hukan is built,
  not when it runs**: `Vendor/update-windows-catalog.sh` writes the ARM64 consumer image of each
  language into `WindowsCatalog.swift`, so a newer Windows comes with a newer hukan — which costs
  nothing a template notices, since it installs with no network and Windows Update, run by
  hand, moves it on from there. The script asks Microsoft's update service where the newest catalog
  is, as the Media Creation Tool has since 25H2 — the fixed link it read before stopped at 24H2, and
  Windows on R's index, used for a while in its place, stayed at 25H2 after 26H2 was out — and takes
  a catalog only once its Authenticode signature checks out against Microsoft's root, pinned by
  fingerprint. The app itself never asks that service anything. **The ESD comes over plain http**, the only way Microsoft serves
  it, and is held to the catalog's checksum before anything is made from it; `Info.plist` lets
  that one host through App Transport Security. **The ISO is put back together by wimlib**, a
  dependency of the cask, as Microsoft's tool does it on Windows: Setup's files, WinPE and Setup in
  `boot.wim` with Setup marked to boot, the editions in an `install.esd` left solidly compressed —
  DISM applies it as it does a WIM — and UDF beside ISO9660, since it is over 4GB. **`hdiutil`
  writes the boot entry's sector count as 4**, 2KB of a 1.7MB boot image, and the firmware finds an
  empty FAT and drops to its shell; Microsoft's ISOs give the whole image there, and so does the
  ISO once it is made. **It boots without waiting for a key** (`efisys_noprompt.bin`), since nobody
  is there to press one, and the screen is not read for a prompt: no ISO another way comes in.
  **The ISO is taken out of the machine at the guest's first restart**, WinPE's reboot once
  Windows is on the disk, or every restart Setup makes after would boot it again and start the
  install over. Putting the disk ahead of the ISO in the boot order was tried first: the first
  restart reached the disk, and Setup's next one had rewritten the firmware's order and came back
  to the ISO. **A template that fails says so, by what the guest reports, not by a clock**: WinPE,
  which has no way to the host but its own restart, powers off at a failed step instead, so QEMU
  leaving without that first restart is an install that never laid Windows down. The first
  logon's script reports each failed step and its own end on a virtio-serial port of the build's,
  written to a file beside the template — its serial driver is the first thing it installs — and
  a guest that powers off with a step failed, or without the end reported, is a failure. virt's
  PL011 was tried first: Windows on Arm loads a driver for it but makes no COM port of it. Windows
  Setup stopping on its own error screen between the two is the one failure not told, and stays
  for whoever is watching the screen to stop with −; a time limit would be a guess.
