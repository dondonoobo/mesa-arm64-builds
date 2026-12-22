#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

CHANNEL="${1:-}"
SOURCE_REF="${2:-}"
COMMIT="${3:-}"
BUILD_ID="${4:-}"
MESA_VERSION="${5:-}"
LLVM_MAJOR="${6:-22}"
WRAPPER_SOURCE="${7:-/tmp/with-latest-mesa}"

if [[ $EUID -ne 0 ]]; then
  echo "Run this script with sudo." >&2
  exit 1
fi
if [[ "$CHANNEL" != "stable" && "$CHANNEL" != "main" ]]; then
  echo "Invalid channel: $CHANNEL" >&2
  exit 1
fi
if [[ ! "$SOURCE_REF" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "Invalid source reference: $SOURCE_REF" >&2
  exit 1
fi
if [[ ! "$COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Invalid commit: $COMMIT" >&2
  exit 1
fi
if [[ ! "$BUILD_ID" =~ ^mesa-[A-Za-z0-9._-]+$ ]]; then
  echo "Invalid build ID: $BUILD_ID" >&2
  exit 1
fi
if [[ ! "$MESA_VERSION" =~ ^[A-Za-z0-9.+~_-]+$ ]]; then
  echo "Invalid Mesa version: $MESA_VERSION" >&2
  exit 1
fi
if [[ ! "$LLVM_MAJOR" =~ ^[0-9]+$ ]]; then
  echo "Invalid LLVM major version: $LLVM_MAJOR" >&2
  exit 1
fi
if [[ ! -f "$WRAPPER_SOURCE" ]]; then
  echo "Wrapper source was not found: $WRAPPER_SOURCE" >&2
  exit 1
fi

ARCHIVE_NAME="${BUILD_ID}-aarch64.tar.gz"
ARCHIVE="/tmp/${ARCHIVE_NAME}"
CHECKSUM_FILE="/tmp/SHA256SUMS"
ROOT="/opt/mesa-llvmpipe"
RELEASES="$ROOT/releases"
FINAL="$RELEASES/$BUILD_ID"
CURRENT="$ROOT/current"
PREVIOUS_LINK="$ROOT/previous"
WRAPPER="/usr/local/bin/with-latest-mesa"
WORK="$(mktemp -d /var/tmp/mesa-install.XXXXXX)"
chmod 711 "$WORK"
STAGE="$ROOT/.staging-${BUILD_ID}-$$"
OLD_FINAL="$ROOT/.replaced-${BUILD_ID}-$$"
MODIFIED=0
FINAL_INSTALLED=0

cleanup_all() {
  rm -rf -- "$WORK" "$STAGE"
}
trap cleanup_all EXIT

install -d -m 755 "$ROOT" "$RELEASES"
exec 9>/run/lock/mesa-llvmpipe-install.lock
if ! flock -n 9; then
  echo "Another Mesa installation is in progress." >&2
  exit 1
fi
rm -f -- "$ROOT/.current.new" "$ROOT/.previous.new" "$ROOT/.current.rollback"

if [[ ! -f "$ARCHIVE" || ! -f "$CHECKSUM_FILE" ]]; then
  echo "Archive or SHA256SUMS is missing in /tmp" >&2
  exit 1
fi
EXPECTED_SHA="$(awk -v name="$ARCHIVE_NAME" '$2 == name { print $1 }' "$CHECKSUM_FILE")"
if [[ ! "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]]; then
  echo "SHA256SUMS does not contain a valid digest for $ARCHIVE_NAME" >&2
  exit 1
fi
(
  cd /tmp
  printf '%s  %s\n' "$EXPECTED_SHA" "$ARCHIVE_NAME" | sha256sum -c -
)

# Ubuntu 26.04 の公式リポジトリに無い LLVM 23 以降は apt.llvm.org から取得する
if (( LLVM_MAJOR >= 23 )); then
  if ! command -v curl >/dev/null 2>&1 || ! command -v gpg >/dev/null 2>&1; then
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl gpg
  fi
  curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key -o "$WORK/llvm.asc"
  install -d -m 700 "$WORK/gnupg"
  gpg --homedir "$WORK/gnupg" --show-keys --with-colons "$WORK/llvm.asc" \
    | grep '^fpr:::::::::6084F3CF814B57C1CF12EFD515CF4D18AF4F7421:' >/dev/null
  install -d -m 755 /etc/apt/keyrings
  install -m 644 "$WORK/llvm.asc" /etc/apt/keyrings/apt.llvm.org.asc
  echo "deb [signed-by=/etc/apt/keyrings/apt.llvm.org.asc] https://apt.llvm.org/resolute/ llvm-toolchain-resolute-${LLVM_MAJOR} main" \
    > "/etc/apt/sources.list.d/apt-llvm-${LLVM_MAJOR}.list"
  # デプロイのたびに、この系列の最新版へ更新する
  apt-get update
  apt-get install -y --no-install-recommends "libllvm${LLVM_MAJOR}"
fi

# 実行時に必要なパッケージだけを追加する。既存の Mesa / kisak PPA は変更しない。
NEED_PKGS=()
if ! dpkg-query -W -f='${Status}\n' "libllvm${LLVM_MAJOR}" 2>/dev/null | grep -qx 'install ok installed'; then
  NEED_PKGS+=("libllvm${LLVM_MAJOR}")
fi
if ! command -v eglinfo >/dev/null 2>&1; then
  NEED_PKGS+=(mesa-utils)
fi
if ! command -v vulkaninfo >/dev/null 2>&1; then
  NEED_PKGS+=(vulkan-tools)
fi
if ! command -v objdump >/dev/null 2>&1; then
  NEED_PKGS+=(binutils)
fi
if ! command -v file >/dev/null 2>&1; then
  NEED_PKGS+=(file)
fi
if (( ${#NEED_PKGS[@]} > 0 )); then
  echo "Installing required runtime/verification packages: ${NEED_PKGS[*]}"
  apt-get update
  apt-get install -y --no-install-recommends "${NEED_PKGS[@]}"
fi
if ! ldconfig -p | grep -Eq "libLLVM\.so\.${LLVM_MAJOR}(\.|[[:space:]])"; then
  echo "libLLVM.so.${LLVM_MAJOR} is not available after installing libllvm${LLVM_MAJOR}" >&2
  exit 1
fi
command -v eglinfo >/dev/null
command -v vulkaninfo >/dev/null
command -v objdump >/dev/null
command -v file >/dev/null

rm -rf -- "$STAGE" "$OLD_FINAL"
install -d -m 755 "$STAGE"
tar -xzf "$ARCHIVE" -C "$STAGE"
chown -R root:root "$STAGE"

BUILD_INFO="$STAGE/share/mesa-llvmpipe/BUILD_INFO"
test -d "$STAGE/lib"
test -d "$STAGE/lib/dri"
test -f "$STAGE/share/glvnd/egl_vendor.d/50_mesa.json"
test -n "$(find "$STAGE/share/vulkan/icd.d" -maxdepth 1 -type f -name 'lvp_icd*.json' -print -quit)"
test -f "$BUILD_INFO"
for expected in \
  "channel=$CHANNEL" \
  "source_ref=$SOURCE_REF" \
  "commit=$COMMIT" \
  "build_id=$BUILD_ID" \
  "mesa_version=$MESA_VERSION" \
  "llvm_major=$LLVM_MAJOR"; do
  if ! grep -qxF "$expected" "$BUILD_INFO"; then
    echo "Package metadata does not match deployment arguments: expected $expected" >&2
    exit 1
  fi
done

# 共有ライブラリの依存が VPS 上で解決できることを、切替前に確認する
# libEGL_mesa / libGLX_mesa は同梱の libgallium-*.so を LD_LIBRARY_PATH 経由で解決する
# （with-latest-mesa が設定するのと同じ状態）。パッケージ内の依存が欠けていないか確認する。
while IFS= read -r -d '' library; do
  if ! file -b "$library" | grep -q 'ELF 64-bit.*ARM aarch64'; then
    continue
  fi
  if ! ldd_output="$(LD_LIBRARY_PATH="$STAGE/lib" ldd "$library" 2>&1)"; then
    echo "ldd failed for $library" >&2
    echo "$ldd_output" >&2
    exit 1
  fi
  if grep -q 'not found' <<< "$ldd_output"; then
    echo "Unresolved shared library dependency in $library" >&2
    echo "$ldd_output" >&2
    exit 1
  fi
done < <(find "$STAGE" -type f \( -name '*.so' -o -name '*.so.*' \) -print0)
echo "MESA_LDD_CHECK=PASS"

# Neoverse N1 非対応の SVE 命令を含むパッケージは適用しない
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
done < <(find "$STAGE" -type f -print0)
if (( SVE_TOTAL > 0 )); then
  exit 1
fi
echo "MESA_SVE_CHECK=PASS"

PREVIOUS_CURRENT="$(readlink -f "$CURRENT" 2>/dev/null || true)"
if [[ -n "$PREVIOUS_CURRENT" && ! -d "$PREVIOUS_CURRENT" ]]; then
  PREVIOUS_CURRENT=""
fi
HAD_WRAPPER=0
if [[ -e "$WRAPPER" || -L "$WRAPPER" ]]; then
  cp -a "$WRAPPER" "$WORK/with-latest-mesa.previous"
  HAD_WRAPPER=1
fi

dump_logs() {
  if [[ -f "$WORK/eglinfo.log" ]]; then
    echo "=== eglinfo -B -p surfaceless ===" >&2
    cat "$WORK/eglinfo.log" >&2 || true
  fi
  if [[ -f "$WORK/vulkaninfo.log" ]]; then
    echo "=== vulkaninfo --summary ===" >&2
    cat "$WORK/vulkaninfo.log" >&2 || true
  fi
}

restore_previous() {
  trap - ERR
  set +e
  echo "Deployment failed. Restoring the previous Mesa installation." >&2
  dump_logs
  if [[ -n "$PREVIOUS_CURRENT" && -d "$PREVIOUS_CURRENT" ]]; then
    ln -s "$PREVIOUS_CURRENT" "$ROOT/.current.rollback"
    mv -Tf "$ROOT/.current.rollback" "$CURRENT"
  else
    rm -f -- "$CURRENT"
  fi
  if [[ "$HAD_WRAPPER" -eq 1 ]]; then
    cp -a "$WORK/with-latest-mesa.previous" "$WRAPPER.rollback"
    mv -f -- "$WRAPPER.rollback" "$WRAPPER"
  else
    rm -f -- "$WRAPPER"
  fi
  if [[ "$FINAL_INSTALLED" -eq 1 ]]; then
    rm -rf -- "$FINAL"
  fi
  if [[ -d "$OLD_FINAL" ]]; then
    mv -- "$OLD_FINAL" "$FINAL"
  fi
  rm -rf -- "$STAGE"
  rm -f -- "$ROOT/.current.new" "$ROOT/.current.rollback" "$ROOT/.previous.new" \
    "$WRAPPER.new" "$WRAPPER.rollback"
}

on_error() {
  local status=$?
  if [[ "$MODIFIED" -eq 1 ]]; then
    restore_previous
  fi
  exit "$status"
}
trap on_error ERR

run_smoke_test() {
  local egl_log="$WORK/eglinfo.log"
  local vk_log="$WORK/vulkaninfo.log"
  if id ubuntu >/dev/null 2>&1; then
    local test_home="$WORK/home"
    local test_group
    test_group="$(id -gn ubuntu)"
    install -d -m 700 -o ubuntu -g "$test_group" \
      "$test_home" "$test_home/.cache" "$test_home/.config" "$test_home/run"
    runuser -u ubuntu -- env \
      HOME="$test_home" \
      XDG_CACHE_HOME="$test_home/.cache" \
      XDG_CONFIG_HOME="$test_home/.config" \
      XDG_RUNTIME_DIR="$test_home/run" \
      LD_DEBUG=libs \
      timeout 180 "$WRAPPER" eglinfo -B -p surfaceless > "$egl_log" 2>&1
    runuser -u ubuntu -- env \
      HOME="$test_home" \
      XDG_CACHE_HOME="$test_home/.cache" \
      XDG_CONFIG_HOME="$test_home/.config" \
      XDG_RUNTIME_DIR="$test_home/run" \
      LD_DEBUG=libs \
      timeout 180 "$WRAPPER" vulkaninfo --summary > "$vk_log" 2>&1
  else
    env HOME="$WORK" XDG_CACHE_HOME="$WORK/.cache" LD_DEBUG=libs \
      timeout 180 "$WRAPPER" eglinfo -B -p surfaceless > "$egl_log" 2>&1
    env HOME="$WORK" XDG_CACHE_HOME="$WORK/.cache" LD_DEBUG=libs \
      timeout 180 "$WRAPPER" vulkaninfo --summary > "$vk_log" 2>&1
  fi

  grep -F 'llvmpipe' "$egl_log" >/dev/null
  grep -F "Mesa ${MESA_VERSION}" "$egl_log" >/dev/null
  grep -Eq "LLVM ${LLVM_MAJOR}\." "$egl_log"
  if grep -F 'kisak' "$egl_log" >/dev/null; then
    echo "Unexpected system Mesa was used by eglinfo" >&2
    return 1
  fi
  # システムの Mesa ではなく、パッケージ内のライブラリが実際にロードされたことを確認
  grep -F "$CURRENT/lib/libEGL_mesa.so.0" "$egl_log" >/dev/null
  grep -F "$CURRENT/lib/libgallium-" "$egl_log" >/dev/null

  grep -F 'llvmpipe' "$vk_log" >/dev/null
  grep -F "Mesa ${MESA_VERSION}" "$vk_log" >/dev/null
  grep -Eq "LLVM ${LLVM_MAJOR}\." "$vk_log"
  if grep -F 'kisak' "$vk_log" >/dev/null; then
    echo "Unexpected system Mesa was used by vulkaninfo" >&2
    return 1
  fi
  grep -F "$CURRENT/lib/libvulkan_lvp.so" "$vk_log" >/dev/null
  # libvulkan_lvp.so は libgallium を静的リンクしているため、libgallium 単体のロードはログに出ない

  grep -F "Mesa ${MESA_VERSION}" "$vk_log"
  echo "MESA_SMOKE=PASS eglinfo=llvmpipe vulkaninfo=llvmpipe mesa=${MESA_VERSION} llvm=${LLVM_MAJOR}"
}

MODIFIED=1

if [[ -d "$FINAL" ]]; then
  mv -- "$FINAL" "$OLD_FINAL"
fi
mv -- "$STAGE" "$FINAL"
FINAL_INSTALLED=1
ln -s "releases/${BUILD_ID}" "$ROOT/.current.new"
mv -Tf -- "$ROOT/.current.new" "$CURRENT"

install -m 755 "$WRAPPER_SOURCE" "$WRAPPER.new"
bash -n "$WRAPPER.new"
mv -f -- "$WRAPPER.new" "$WRAPPER"

run_smoke_test

trap - ERR
MODIFIED=0

if [[ -n "$PREVIOUS_CURRENT" && "$PREVIOUS_CURRENT" != "$FINAL" && -d "$PREVIOUS_CURRENT" ]]; then
  ln -s "$PREVIOUS_CURRENT" "$ROOT/.previous.new"
  mv -Tf -- "$ROOT/.previous.new" "$PREVIOUS_LINK"
fi

KEEP_PREVIOUS="$(readlink -f "$PREVIOUS_LINK" 2>/dev/null || true)"
for dir in "$RELEASES"/*; do
  [[ -d "$dir" ]] || continue
  [[ "$dir" == "$FINAL" ]] && continue
  if [[ -n "$KEEP_PREVIOUS" && "$dir" == "$KEEP_PREVIOUS" ]]; then
    continue
  fi
  rm -rf -- "$dir"
done
rm -rf -- "$OLD_FINAL"
rm -f -- "$ARCHIVE" "$CHECKSUM_FILE" "$ROOT/.current.new" "$ROOT/.previous.new"

echo "MESA_DEPLOY=PASS build_id=$BUILD_ID channel=$CHANNEL mesa=$MESA_VERSION commit=$COMMIT llvm=$LLVM_MAJOR"
