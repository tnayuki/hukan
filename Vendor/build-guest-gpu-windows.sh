#!/bin/sh
# Rebuild what a Windows on Arm guest's GPU is reached through, from pinned sources: the driver and
# the loader into GuestAgent/src/windows/gpu, which the guest agent carries and puts in place
# (GuestAgent/src/windows/gpu.zig), and DXVK into Resources/dxvk, which the app sends to a machine
# with a GPU only — tens of megabytes no other machine's agent should carry. A new driver needs no
# template.
#
#   libvulkan_gfxstream.dll   Mesa's gfxstream Vulkan driver, with hukan's Windows platform
#                             (Vendor/mesa-gfxstream-windows-guest.patch) — the same Mesa pin as the
#                             Linux guest's, read from Vendor/build-guest-gpu.sh — for arm64
#   libvulkan_gfxstream-x64.dll   the same driver for x64, for what Windows runs under emulation:
#                             a process loads drivers of its own architecture, and Mesa does not
#                             build as ARM64X (its entry points' weak symbols come out null on the
#                             x64 side), so there are two and the loader takes the one that loads
#   vulkan-1.dll              the Khronos Vulkan loader, which Windows does not ship and a GPU
#                             vendor's driver would have installed, as ARM64X: System32 has one of
#                             each name for both kinds of process
#   Resources/dxvk/*.dll      DXVK, Direct3D 8 to 11 on Vulkan, as ARM64X: one DLL each that native
#                             arm64 programs and x64 ones under emulation both load. Not put in
#                             System32 — Windows' own are what its desktop draws with — but beside
#                             a program that is to use them.
#
# Cross-compiled here with llvm-mingw, pinned. The loader is built without its assembly, which only
# forwards functions of extensions it does not know, and gfxstream's driver knows the ones it has.
#
# Like the other archives here this is committed; run it by hand to move a pin. Needs network,
# cmake, meson, ninja, glslang and git.
set -eu

LLVM_MINGW="20261202"
LLVM_MINGW_SHA256="cbf33e0d169989c45f250c01e22f6db85471def1c53474a9b408419de2f2e4fa"
VULKAN_VERSION="1.4.370"
VULKAN_HEADERS_SHA256="7d26bdd22ada1173c8c537d6bea68e31a2bad9a019419d4572f24a1614d98e87"
VULKAN_LOADER_SHA256="10450ebbc1a06dca207be7db6dae0e5a8b1c499a21bb0e26407b48e01ce550c5"
# DXVK builds its submodules too, so it is cloned at the tag and the commit checked.
DXVK_TAG="v3.2"
DXVK_COMMIT="1011dd97474a1c8c2608f3466429e4df45b36b7c"
# Detours (MIT), for the GPU shim's CreateProcessW hook. No releases to speak of; pinned by commit.
DETOURS_COMMIT="54a54ac3c6f016a81d0f294da6104a0942abb5b0"

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/../GuestAgent/src/windows/gpu"
DXVK_OUT="$HERE/../Resources/dxvk"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
eval "$(grep -E '^MESA_(COMMIT|SHA256)=' "$HERE/build-guest-gpu.sh")"

fetch() { # fetch URL SHA256 FILE
  curl -fsSL "$1" -o "$3"
  echo "$2  $3" | shasum -a 256 -c - >/dev/null
}

echo "==> llvm-mingw $LLVM_MINGW"
fetch "https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW/llvm-mingw-$LLVM_MINGW-ucrt-macos-universal.tar.xz" \
  "$LLVM_MINGW_SHA256" "$WORK/llvm-mingw.tar.xz"
mkdir -p "$WORK/llvm-mingw"
tar -xJf "$WORK/llvm-mingw.tar.xz" -C "$WORK/llvm-mingw" --strip-components 1
TOOLS="$WORK/llvm-mingw/bin"

echo "==> Meson, Mako and PyYAML"
python3 -m venv "$WORK/venv"
"$WORK/venv/bin/pip" install --quiet meson mako pyyaml packaging
export PATH="$WORK/venv/bin:$PATH"

cross() { # cross TRIPLE CPU_FAMILY FILE [extra lines]
  {
    printf "[binaries]\nc = '%s/%s-clang'\ncpp = '%s/%s-clang++'\nar = '%s/llvm-ar'\n" \
      "$TOOLS" "$1" "$TOOLS" "$1" "$TOOLS"
    printf "strip = '%s/llvm-strip'\nwindres = '%s/%s-windres'\npkg-config = 'false'\n" \
      "$TOOLS" "$TOOLS" "$1"
    printf "\n[properties]\nneeds_exe_wrapper = true\n"
    printf "\n[host_machine]\nsystem = 'windows'\ncpu_family = '%s'\ncpu = '%s'\nendian = 'little'\n" "$2" "$2"
  } > "$3"
}

echo "==> Mesa $MESA_COMMIT"
fetch "https://gitlab.freedesktop.org/mesa/mesa/-/archive/$MESA_COMMIT/mesa-$MESA_COMMIT.tar.gz" \
  "$MESA_SHA256" "$WORK/mesa.tar.gz"
mkdir -p "$WORK/mesa"
tar -xzf "$WORK/mesa.tar.gz" -C "$WORK/mesa" --strip-components 1
patch -d "$WORK/mesa" -p1 --quiet < "$HERE/mesa-gfxstream-windows-guest.patch"
for arch in aarch64 x86_64; do
  cross "$arch-w64-mingw32" "$arch" "$WORK/mesa-cross-$arch.txt"
  meson setup "$WORK/mesa-build-$arch" "$WORK/mesa" --cross-file "$WORK/mesa-cross-$arch.txt" \
    -Dbuildtype=release -Dvulkan-drivers=gfxstream -Dgallium-drivers= -Dplatforms=windows \
    -Dllvm=disabled -Dzstd=disabled -Dexpat=disabled -Dshader-cache=disabled -Degl=disabled \
    -Dgles1=disabled -Dgles2=disabled -Dopengl=false -Dglx=disabled -Dvideo-codecs= >/dev/null
  ninja -C "$WORK/mesa-build-$arch" src/gfxstream/guest/vulkan/libvulkan_gfxstream.dll >/dev/null
done

echo "==> Vulkan loader $VULKAN_VERSION"
fetch "https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/v$VULKAN_VERSION.tar.gz" \
  "$VULKAN_HEADERS_SHA256" "$WORK/headers.tar.gz"
fetch "https://github.com/KhronosGroup/Vulkan-Loader/archive/refs/tags/v$VULKAN_VERSION.tar.gz" \
  "$VULKAN_LOADER_SHA256" "$WORK/loader.tar.gz"
mkdir -p "$WORK/headers" "$WORK/loader"
tar -xzf "$WORK/headers.tar.gz" -C "$WORK/headers" --strip-components 1
tar -xzf "$WORK/loader.tar.gz" -C "$WORK/loader" --strip-components 1
cmake -S "$WORK/headers" -B "$WORK/headers-build" -DCMAKE_INSTALL_PREFIX="$WORK/prefix" >/dev/null
cmake --install "$WORK/headers-build" >/dev/null
cat > "$WORK/toolchain.cmake" <<EOF
set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_PROCESSOR ARM64)
set(CMAKE_C_COMPILER $TOOLS/arm64ec-w64-mingw32-clang)
set(CMAKE_CXX_COMPILER $TOOLS/arm64ec-w64-mingw32-clang++)
set(CMAKE_RC_COMPILER $TOOLS/arm64ec-w64-mingw32-windres)
set(CMAKE_C_FLAGS_INIT -marm64x)
set(CMAKE_CXX_FLAGS_INIT -marm64x)
set(CMAKE_SHARED_LINKER_FLAGS_INIT -marm64x)
set(CMAKE_FIND_ROOT_PATH $WORK/llvm-mingw/arm64ec-w64-mingw32)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
EOF
cmake -S "$WORK/loader" -B "$WORK/loader-build" -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$WORK/toolchain.cmake" -DCMAKE_BUILD_TYPE=Release \
  -DVULKAN_HEADERS_INSTALL_DIR="$WORK/prefix" -DCMAKE_PREFIX_PATH="$WORK/prefix" \
  -DUSE_GAS=OFF -DUSE_MASM=OFF -DBUILD_TESTS=OFF >/dev/null
ninja -C "$WORK/loader-build" >/dev/null

echo "==> DXVK $DXVK_TAG"
git clone --quiet --recursive --depth 1 --shallow-submodules --branch "$DXVK_TAG" \
  https://github.com/doitsujin/dxvk.git "$WORK/dxvk" 2>/dev/null
[ "$(git -C "$WORK/dxvk" rev-parse HEAD)" = "$DXVK_COMMIT" ] ||
  { echo "DXVK $DXVK_TAG is not $DXVK_COMMIT" >&2; exit 1; }
sed "s|'arm64ec-w64-mingw32-|'$TOOLS/arm64ec-w64-mingw32-|" "$WORK/dxvk/build-arm64x.txt" \
  > "$WORK/dxvk-cross.txt"
meson setup "$WORK/dxvk-build" "$WORK/dxvk" --cross-file "$WORK/dxvk-cross.txt" \
  --buildtype release -Dstrip=true >/dev/null
ninja -C "$WORK/dxvk-build" >/dev/null

echo "==> Detours $DETOURS_COMMIT and the GPU shim"
# Detours is small and tags rarely, so it is cloned whole and the commit checked out and verified.
git clone --quiet https://github.com/microsoft/Detours.git "$WORK/detours" 2>/dev/null
git -C "$WORK/detours" checkout --quiet "$DETOURS_COMMIT"
# -fms-extensions: Detours' disassembler uses MSVC integer suffixes (ui64). -Wno-everything: it is
# upstream code built with a different compiler's warnings in mind.
detours_units="detours disasm modules image creatwth disolx86 disolx64 disolia64 disolarm disolarm64"
for arch in aarch64 x86_64; do
  for unit in $detours_units; do
    "$TOOLS/$arch-w64-mingw32-clang++" -c -O2 -fms-extensions -DWIN32_LEAN_AND_MEAN \
      -D_WIN32_WINNT=0x0A00 -Wno-everything "$WORK/detours/src/$unit.cpp" \
      -o "$WORK/detours-$arch-$unit.o"
  done
  "$TOOLS/llvm-ar" rcs "$WORK/libdetours-$arch.a" "$WORK"/detours-"$arch"-*.o
done

echo "==> Placing into GuestAgent/src/windows/gpu and Resources/dxvk"
rm -rf "$OUT" "$DXVK_OUT"
mkdir -p "$OUT" "$DXVK_OUT"
cp "$WORK/mesa-build-aarch64/src/gfxstream/guest/vulkan/libvulkan_gfxstream.dll" \
  "$WORK/loader-build/loader/vulkan-1.dll" "$OUT/"
cp "$WORK/mesa-build-x86_64/src/gfxstream/guest/vulkan/libvulkan_gfxstream.dll" \
  "$OUT/libvulkan_gfxstream-x64.dll"
# The shim is compiled with the C++ driver so Detours' new/delete resolve, and linked static so a
# guest has no libc++ to find. One per architecture: a child is given the shim of its own, and the
# arm64 one is what the agent loads and injects. The .def exports DetourFinishHelperProcess at
# ordinal 1, which Detours' helper path launches when it cannot rewrite a child's imports directly.
SHIM_SRC="$HERE/../GuestAgent/src/windows/gpushim.c"
SHIM_DEF="$HERE/../GuestAgent/src/windows/gpushim.def"
"$TOOLS/aarch64-w64-mingw32-clang++" -O2 -static -shared -I "$WORK/detours/src" \
  -o "$OUT/hukan_gpushim.dll" "$SHIM_SRC" "$SHIM_DEF" "$WORK/libdetours-aarch64.a"
"$TOOLS/x86_64-w64-mingw32-clang++" -O2 -static -shared -I "$WORK/detours/src" \
  -o "$OUT/hukan_gpushim-x64.dll" "$SHIM_SRC" "$SHIM_DEF" "$WORK/libdetours-x86_64.a"
for dll in d3d8/d3d8 d3d9/d3d9 d3d10/d3d10core d3d11/d3d11 dxgi/dxgi; do
  cp "$WORK/dxvk-build/src/$dll.dll" "$DXVK_OUT/"
done
"$TOOLS/llvm-strip" "$OUT"/*.dll "$DXVK_OUT"/*.dll

. "$HERE/licenses.sh"
tar -xzf "$WORK/mesa.tar.gz" -C "$WORK" "mesa-$MESA_COMMIT/licenses/MIT" "mesa-$MESA_COMMIT/licenses/Apache-2.0"
cat "$WORK/mesa-$MESA_COMMIT/licenses/MIT" "$WORK/mesa-$MESA_COMMIT/licenses/Apache-2.0" > "$WORK/LICENSE"
write_license mesa-guest "$MESA_COMMIT" https://gitlab.freedesktop.org/mesa/mesa "$WORK/LICENSE"
write_license vulkan-loader "$VULKAN_VERSION" https://github.com/KhronosGroup/Vulkan-Loader "$WORK/loader/LICENSE.txt"
write_license dxvk "${DXVK_TAG#v}" https://github.com/doitsujin/dxvk "$WORK/dxvk/LICENSE"
write_license detours "$DETOURS_COMMIT" https://github.com/microsoft/Detours "$WORK/detours/LICENSE"

echo "==> Done:"
du -h "$OUT"/*.dll "$DXVK_OUT"/*.dll
