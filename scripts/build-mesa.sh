#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/bin:${PATH}"

CHANNEL="${1:-}"
SOURCE_REF="${2:-}"
COMMIT="${3:-}"
BUILD_ID="${4:-}"
LLVM_MAJOR="${5:-22}"
MESA_UPSTREAM_URL="${MESA_UPSTREAM_URL:-https://gitlab.freedesktop.org/mesa/mesa.git}"
WAYLAND_PROTOCOLS_URL="https://gitlab.freedesktop.org/wayland/wayland-protocols.git"
WAYLAND_PROTOCOLS_MIN="1.49"
WAYLAND_PROTOCOLS_BUILD_TAG="1.50"

if [[ "$CHANNEL" != "stable" && "$CHANNEL" != "main" ]]; then
  echo "Invalid channel: $CHANNEL" >&2
  exit 1
fi
if [[ ! "$COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Invalid commit: $COMMIT" >&2
  exit 1
fi
if [[ ! "$LLVM_MAJOR" =~ ^[0-9]+$ ]]; then
  echo "Invalid LLVM major version: $LLVM_MAJOR" >&2
  exit 1
fi
if [[ "$CHANNEL" == "stable" ]]; then
  if [[ ! "$SOURCE_REF" =~ ^mesa-[0-9]+\.[0-9]+\.[0-9]+$ || "$BUILD_ID" != "$SOURCE_REF" ]]; then
    echo "Invalid stable source reference or build ID: $SOURCE_REF / $BUILD_ID" >&2
    exit 1
  fi
else
  if [[ "$SOURCE_REF" != "$COMMIT" || "$BUILD_ID" != "mesa-main-${COMMIT:0:12}" ]]; then
    echo "Invalid main source reference or build ID: $SOURCE_REF / $BUILD_ID" >&2
    exit 1
  fi
fi

OUTPUT_DIR="${GITHUB_WORKSPACE:-$PWD}"
WORK_ROOT="${RUNNER_TEMP:-/tmp}/mesa-build-${BUILD_ID}"
SRC="$WORK_ROOT/src/mesa"
BUILD="$WORK_ROOT/build"
PKG="$WORK_ROOT/pkg"
PKG_PREFIX="$PKG/opt/mesa-llvmpipe/current"
ARCHIVE="${BUILD_ID}-aarch64.tar.gz"
ARCHIVE_PATH="$OUTPUT_DIR/$ARCHIVE"
LLVM_CONFIG="/usr/bin/llvm-config-${LLVM_MAJOR}"

# ビルドに必要なパッケージだけを導入する（ランナーは毎回使い捨て）
BUILD_PKGS=(
  build-essential gcc g++ binutils file pkg-config meson ninja-build git ca-certificates
  bison flex "llvm-${LLVM_MAJOR}-dev" glslang-tools
  libglvnd-dev libdrm-dev libexpat1-dev zlib1g-dev libzstd-dev libunwind-dev
  libudev-dev libsensors-dev x11proto-dev
  python3-mako python3-yaml python3-packaging python3-setuptools python3-ply
  libwayland-dev libwayland-bin libwayland-egl-backend-dev libxkbcommon-dev
  libx11-dev libx11-xcb-dev libxext-dev libxcb1-dev libxcb-glx0-dev libxcb-shm0-dev
  libxcb-randr0-dev libxcb-dri2-0-dev libxcb-dri3-dev libxcb-present-dev
  libxcb-sync-dev libxcb-xfixes0-dev libxshmfence-dev libxxf86vm-dev libxfixes-dev
  libxrandr-dev libxcb-keysyms1-dev mesa-utils vulkan-tools
)
# Ubuntu 26.04 の公式リポジトリに無い LLVM 23 以降は apt.llvm.org から取得する
if (( LLVM_MAJOR >= 23 )); then
  LLVM_KEY=/etc/apt/keyrings/apt.llvm.org.asc
  sudo -n install -d -m 755 /etc/apt/keyrings
  curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | sudo -n tee "$LLVM_KEY" >/dev/null
  gpg --show-keys --with-colons "$LLVM_KEY" \
    | grep '^fpr:::::::::6084F3CF814B57C1CF12EFD515CF4D18AF4F7421:' >/dev/null
  echo "deb [signed-by=$LLVM_KEY] https://apt.llvm.org/resolute/ llvm-toolchain-resolute-${LLVM_MAJOR} main" \
    | sudo -n tee "/etc/apt/sources.list.d/apt-llvm-${LLVM_MAJOR}.list" >/dev/null
fi
sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update
sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${BUILD_PKGS[@]}"
sudo -n env DEBIAN_FRONTEND=noninteractive apt-get clean

for tool in gcc g++ ar strip pkg-config meson ninja git file objdump ldd \
  python3 eglinfo vulkaninfo glslangValidator; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Required build tool is missing: $tool" >&2
    exit 1
  fi
done
if [[ ! -x "$LLVM_CONFIG" ]]; then
  echo "LLVM config tool was not found: $LLVM_CONFIG" >&2
  exit 1
fi
LLVM_VERSION="$("$LLVM_CONFIG" --version)"

rm -rf -- "$WORK_ROOT"
mkdir -p "$WORK_ROOT/src" "$PKG" "$OUTPUT_DIR"

cleanup() {
  rm -rf -- "$WORK_ROOT"
}
trap cleanup EXIT

version_ge() {
  local required="$1" installed="$2"
  [[ "$(printf '%s\n%s\n' "$required" "$installed" | sort -V | head -n 1)" == "$required" ]]
}

# 公式ソースを浅く取得し、resolve-version で決めたコミットと一致することを確認する
if [[ "$CHANNEL" == "stable" ]]; then
  git clone --depth 1 --single-branch --branch "$SOURCE_REF" "$MESA_UPSTREAM_URL" "$SRC"
else
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$MESA_UPSTREAM_URL"
  if ! git -C "$SRC" fetch --depth 1 origin "$COMMIT" >/dev/null 2>&1; then
    git -C "$SRC" fetch --depth 1 origin main
  fi
  git -C "$SRC" checkout -q --detach "$COMMIT"
fi
ACTUAL_COMMIT="$(git -C "$SRC" rev-parse HEAD)"
if [[ "$ACTUAL_COMMIT" != "$COMMIT" ]]; then
  echo "Checked out commit $ACTUAL_COMMIT does not match expected $COMMIT" >&2
  exit 1
fi
MESA_VERSION="$(tr -d '[:space:]' < "$SRC/VERSION")"
if [[ ! "$MESA_VERSION" =~ ^[A-Za-z0-9.+~_-]+$ ]]; then
  echo "Invalid Mesa version: $MESA_VERSION" >&2
  exit 1
fi
echo "MESA_VERSION=$MESA_VERSION"

# Ubuntu 26.04 の wayland-protocols 1.47 では Mesa 26.3 の wayland 対応がビルドできない。
# ビルド時だけ一時プレフィックスへ新しい wayland-protocols を導入する（VPS には入れない）。
if ! pkg-config --exists wayland-protocols || \
   ! version_ge "$WAYLAND_PROTOCOLS_MIN" "$(pkg-config --modversion wayland-protocols)"; then
  echo "System wayland-protocols is older than ${WAYLAND_PROTOCOLS_MIN}; building ${WAYLAND_PROTOCOLS_BUILD_TAG} for CI only."
  git clone --depth 1 --single-branch --branch "$WAYLAND_PROTOCOLS_BUILD_TAG" \
    "$WAYLAND_PROTOCOLS_URL" "$WORK_ROOT/wayland-protocols"
  meson setup "$WORK_ROOT/wayland-protocols-build" "$WORK_ROOT/wayland-protocols" \
    --prefix="$WORK_ROOT/wayland-protocols-prefix" \
    -Dtests=false
  meson install -C "$WORK_ROOT/wayland-protocols-build"
  export PKG_CONFIG_PATH="$WORK_ROOT/wayland-protocols-prefix/share/pkgconfig:$WORK_ROOT/wayland-protocols-prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi
WAYLAND_PROTOCOLS_VERSION="$(pkg-config --modversion wayland-protocols)"
echo "WAYLAND_PROTOCOLS_VERSION=$WAYLAND_PROTOCOLS_VERSION"

MESON_OPTIONS_FILE=""
for candidate in "$SRC/meson.options" "$SRC/meson_options.txt"; do
  if [[ -f "$candidate" ]]; then
    MESON_OPTIONS_FILE="$candidate"
    break
  fi
done
if [[ -z "$MESON_OPTIONS_FILE" ]]; then
  echo "Mesa meson options file was not found" >&2
  exit 1
fi

# meson.options は option(\n  'name', ...) のように複数行で書かれているため、
# 単純な grep ではなく Python でオプション名を抽出する。
MESON_OPTION_NAMES="$(python3 - "$MESON_OPTIONS_FILE" <<'PY'
import re
import sys

with open(sys.argv[1], 'r', encoding='utf-8') as f:
    text = f.read()
names = sorted(set(re.findall(r"option\s*\(\s*['\"]([^'\"]+)['\"]", text)))
for name in names:
    print(name)
PY
)"
if [[ -z "$MESON_OPTION_NAMES" ]]; then
  echo "Failed to parse Meson options from $MESON_OPTIONS_FILE" >&2
  exit 1
fi
meson_has_option() {
  grep -qxF -- "$1" <<< "$MESON_OPTION_NAMES"
}

for option_name in platforms gallium-drivers vulkan-drivers glx egl glvnd llvm opengl; do
  if ! meson_has_option "$option_name"; then
    echo "Required Meson option is missing in this Mesa version: $option_name" >&2
    exit 1
  fi
done

cat > "$WORK_ROOT/mesa-native.ini" <<EOF
[binaries]
llvm-config = '$LLVM_CONFIG'
c = 'gcc'
cpp = 'g++'
ar = 'ar'
strip = 'strip'
pkgconfig = 'pkg-config'
EOF

MESON_ARGS=(
  --native-file "$WORK_ROOT/mesa-native.ini"
  --prefix=/opt/mesa-llvmpipe/current
  --libdir=lib
  --bindir=bin
  --datadir=share
  --buildtype=release
  -Db_ndebug=true
  -Dc_args=-mcpu=neoverse-n1
  -Dcpp_args=-mcpu=neoverse-n1
  -Dplatforms=x11,wayland
  -Dgallium-drivers=llvmpipe
  -Dvulkan-drivers=swrast
  -Dglx=dri
  -Degl=enabled
  -Dglvnd=enabled
  -Dllvm=enabled
  -Dopengl=true
)
for option_setting in \
  "shared-llvm=enabled" \
  "gbm=disabled" \
  "gallium-rusticl=false" \
  "gallium-va=disabled" \
  "display-info=disabled" \
  "spirv-tools=disabled" \
  "valgrind=disabled" \
  "vulkan-manifest-per-architecture=true"; do
  option_name="${option_setting%%=*}"
  if meson_has_option "$option_name"; then
    MESON_ARGS+=("-D${option_setting}")
  fi
done

echo "Configuring Mesa ${MESA_VERSION} with LLVM ${LLVM_VERSION} for Neoverse N1"
meson setup "$BUILD" "$SRC" "${MESON_ARGS[@]}"
meson compile -C "$BUILD" -j"$(nproc)"
DESTDIR="$PKG" meson install -C "$BUILD" --no-rebuild

if [[ ! -d "$PKG_PREFIX/lib/dri" ]]; then
  echo "DRI driver directory is missing from the installation" >&2
  exit 1
fi
GALLIUM_SO="$(find "$PKG_PREFIX/lib" -maxdepth 1 -type f -name 'libgallium-*.so' -print -quit)"
VULKAN_SO="$(find "$PKG_PREFIX/lib" -maxdepth 1 -type f -name 'libvulkan_lvp.so' -print -quit)"
EGL_SO="$(find "$PKG_PREFIX/lib" -maxdepth 1 -name 'libEGL_mesa.so.0' -print -quit)"
GLX_SO="$(find "$PKG_PREFIX/lib" -maxdepth 1 -name 'libGLX_mesa.so.0' -print -quit)"
EGL_JSON="$PKG_PREFIX/share/glvnd/egl_vendor.d/50_mesa.json"
VULKAN_JSON="$(find "$PKG_PREFIX/share/vulkan/icd.d" -maxdepth 1 -type f -name 'lvp_icd*.json' -print -quit)"
for path in "$GALLIUM_SO" "$VULKAN_SO" "$EGL_SO" "$GLX_SO" "$EGL_JSON" "$VULKAN_JSON"; do
  if [[ -z "$path" || ! -e "$path" ]]; then
    echo "Expected Mesa artifact is missing: ${path:-<empty>}" >&2
    exit 1
  fi
done
if ! find "$PKG_PREFIX/lib/dri" -maxdepth 1 \( -type f -o -type l \) -print -quit | grep -q .; then
  echo "No DRI drivers were installed" >&2
  exit 1
fi

# ビルド成果物が LLVM major に動的リンクされ、欠損依存がないことを確認
LDD_OUTPUT="$(ldd "$GALLIUM_SO")"
if ! grep -Eq "libLLVM\.so\.${LLVM_MAJOR}(\.|[[:space:]])" <<< "$LDD_OUTPUT"; then
  echo "libLLVM.so.${LLVM_MAJOR} is not linked by $GALLIUM_SO" >&2
  echo "$LDD_OUTPUT" >&2
  exit 1
fi
# libEGL_mesa / libGLX_mesa は同梱の libgallium-*.so を LD_LIBRARY_PATH 経由で解決する
# （ラッパーが設定するのと同じ状態）。パッケージ内の依存が欠けていないか確認する。
while IFS= read -r -d '' library; do
  if ! file -b "$library" | grep -q 'ELF 64-bit.*ARM aarch64'; then
    continue
  fi
  if ! ldd_output="$(LD_LIBRARY_PATH="$PKG_PREFIX/lib" ldd "$library" 2>&1)"; then
    echo "ldd failed for $library" >&2
    echo "$ldd_output" >&2
    exit 1
  fi
  if grep -q 'not found' <<< "$ldd_output"; then
    echo "Unresolved shared library dependency in $library" >&2
    echo "$ldd_output" >&2
    exit 1
  fi
done < <(find "$PKG_PREFIX" -type f \( -name '*.so' -o -name '*.so.*' \) -print0)
echo "MESA_LLVM_LINK_CHECK=PASS libLLVM.so.${LLVM_MAJOR}"

# Ampere A1 / Neoverse N1 にはない SVE 命令が混入していないか、実命令だけを走査する
SVE_TOTAL=0
while IFS= read -r -d '' binary; do
  if ! file -b "$binary" | grep -q 'ELF 64-bit.*ARM aarch64'; then
    continue
  fi
  sve_count="$(objdump -d --no-show-raw-insn "$binary" | awk '
    /^[[:space:]]*[0-9a-f]+:/ {
      line = $0
      sub(/^[[:space:]]*[0-9a-f]+:[[:space:]]*/, "", line)
      gsub(/<[^>]*>/, "", line)
      if (line ~ /(^|[^[:alnum:]_])[zp][0-9]+([^[:alnum:]_]|$)/) count++
    }
    END { print count + 0 }
  ')"
  if (( sve_count > 0 )); then
    echo "SVE instructions found in Neoverse N1 package: $binary ($sve_count)" >&2
    SVE_TOTAL=$((SVE_TOTAL + sve_count))
  fi
done < <(find "$PKG_PREFIX" -type f -print0)
if (( SVE_TOTAL > 0 )); then
  exit 1
fi
echo "MESA_SVE_CHECK=PASS"

# パッケージ単体で llvmpipe / Lavapipe が動作することをヘッドレスで確認する。
# LD_DEBUG=libs のログで、システムの Mesa ではなくステージングした
# libEGL_mesa / libgallium / libvulkan_lvp が実際にロードされたことも確認する。
EGL_LOG="$WORK_ROOT/eglinfo-build.log"
LD_DEBUG=libs LD_LIBRARY_PATH="$PKG_PREFIX/lib" \
  __EGL_VENDOR_LIBRARY_FILENAMES="$EGL_JSON" \
  eglinfo -B -p surfaceless > "$EGL_LOG" 2>&1
grep -F 'llvmpipe' "$EGL_LOG"
grep -F "Mesa ${MESA_VERSION}" "$EGL_LOG"
grep -Eq "LLVM ${LLVM_MAJOR}\." "$EGL_LOG"
if grep -F 'kisak' "$EGL_LOG" >/dev/null; then
  echo "Unexpected system Mesa was used during eglinfo check" >&2
  exit 1
fi
grep -F "$PKG_PREFIX/lib/libEGL_mesa.so.0" "$EGL_LOG" >/dev/null
grep -F "$PKG_PREFIX/lib/${GALLIUM_SO##*/}" "$EGL_LOG" >/dev/null

VULKAN_JSON_TEST="$WORK_ROOT/lvp_icd.test.json"
python3 - "$VULKAN_JSON" "$VULKAN_JSON_TEST" "$PKG_PREFIX/lib/libvulkan_lvp.so" <<'PY'
import json
import sys

with open(sys.argv[1], 'r', encoding='utf-8') as src:
    manifest = json.load(src)
manifest['ICD']['library_path'] = sys.argv[3]
with open(sys.argv[2], 'w', encoding='utf-8') as dst:
    json.dump(manifest, dst)
    dst.write('\n')
PY
VULKAN_LOG="$WORK_ROOT/vulkaninfo-build.log"
LD_DEBUG=libs LD_LIBRARY_PATH="$PKG_PREFIX/lib" \
  VK_DRIVER_FILES="$VULKAN_JSON_TEST" \
  vulkaninfo --summary > "$VULKAN_LOG" 2>&1
grep -F 'llvmpipe' "$VULKAN_LOG"
grep -F "Mesa ${MESA_VERSION}" "$VULKAN_LOG"
grep -Eq "LLVM ${LLVM_MAJOR}\." "$VULKAN_LOG"
if grep -F 'kisak' "$VULKAN_LOG" >/dev/null; then
  echo "Unexpected system Mesa was used during vulkaninfo check" >&2
  cat "$VULKAN_LOG" >&2
  exit 1
fi
grep -F "$VULKAN_SO" "$VULKAN_LOG" >/dev/null
# libvulkan_lvp.so は libgallium を静的リンクしているため、libgallium 単体のロードはログに出ない
# ランナーに事前導入された想定外のライブラリ（例: libdisplay-info）へ依存していないこと
if LD_LIBRARY_PATH="$PKG_PREFIX/lib" ldd "$VULKAN_SO" "$GALLIUM_SO" | grep -Eq 'libdisplay-info|libgbm|libva\.|libvdpau|not found'; then
  echo "Unexpected runtime dependency found in Mesa libraries" >&2
  LD_LIBRARY_PATH="$PKG_PREFIX/lib" ldd "$VULKAN_SO" "$GALLIUM_SO" >&2
  exit 1
fi
echo "MESA_HEADLESS_SMOKE=PASS"

install -d -m 755 "$PKG_PREFIX/share/mesa-llvmpipe"
{
  echo "channel=$CHANNEL"
  echo "source_ref=$SOURCE_REF"
  echo "commit=$COMMIT"
  echo "build_id=$BUILD_ID"
  echo "mesa_version=$MESA_VERSION"
  echo "llvm_major=$LLVM_MAJOR"
  echo "llvm_version=$LLVM_VERSION"
  echo "wayland_protocols=$WAYLAND_PROTOCOLS_VERSION"
  echo "architecture=aarch64"
  echo "tune_cpu=neoverse-n1"
  echo "tune_arch=generic"
  echo "gallium_drivers=llvmpipe"
  echo "vulkan_drivers=swrast"
  echo "platforms=x11,wayland"
  echo "buildtype=release"
} > "$PKG_PREFIX/share/mesa-llvmpipe/BUILD_INFO"
install -m 644 "$PKG_PREFIX/share/mesa-llvmpipe/BUILD_INFO" "$OUTPUT_DIR/BUILD_INFO"

tar -C "$PKG_PREFIX" -czf "$ARCHIVE_PATH" .
rm -f -- "$OUTPUT_DIR/SHA256SUMS"
(
  cd "$OUTPUT_DIR"
  sha256sum "$ARCHIVE" > SHA256SUMS
)
du -sh "$ARCHIVE_PATH"
ls -lh "$ARCHIVE_PATH" "$OUTPUT_DIR/SHA256SUMS" "$OUTPUT_DIR/BUILD_INFO"
echo "MESA_BUILD=PASS build_id=$BUILD_ID mesa=$MESA_VERSION llvm=$LLVM_VERSION"
