#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# build-wine.sh — 從上游原始碼編譯 WSM Game Runtime 使用的 Wine
#
# 用法：
#   scripts/build-wine.sh            # 下載 → 驗證 → configure → make → install
#   scripts/build-wine.sh --clean    # 先刪除本版本的建置目錄再重新建置
#
# 產出：
#   ${WSM_HOME}/runtimes/wine-<版本>/        （WSM_HOME 預設 ~/.wsm）
#   安裝於使用者目錄，不需要 sudo，也不會寫入 /usr/local。
#
# 建置策略：
#   - 新 WoW64 模式（--enable-archs=i386,x86_64）：macOS 早已不能執行 32-bit
#     程序，32-bit Windows 程式由 64-bit Unix 端的 Wine thunk 執行。
#   - PE 模組以 Homebrew LLVM clang + lld 交叉編譯（不使用 mingw-w64）。
#     Wine 自帶 CRT，因此不需要 mingw 的 headers / runtime。
#   - 圖形：winemac.drv（Cocoa）+ winevulkan → MoltenVK → Metal。
#
# 前置：scripts/install-deps.sh 已成功執行。
# =============================================================================
set -euo pipefail

# ---- 版本與完整性（升級 Wine 時只改這兩行）------------------------------------
readonly WINE_VERSION="11.0"
# SHA-256 於 2026-12-07 經 HTTPS 自 dl.winehq.org 下載後計算（TOFU）。
# 待確認：安裝 gnupg 後以 WineHQ 簽章（.tar.xz.sign）交叉驗證。
readonly WINE_SHA256="c07a6857933c1fc60dff5448d79f39c92481c1e9db5aa628db9d0358446e0701"

# ---- 路徑設定 ---------------------------------------------------------------
readonly PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly CACHE_DIR="${WSM_HOME}/cache"
readonly BUILD_ROOT="${WSM_HOME}/build"
readonly SRC_DIR="${BUILD_ROOT}/wine-${WINE_VERSION}"
readonly OBJ_DIR="${BUILD_ROOT}/wine-${WINE_VERSION}-obj"   # out-of-tree build
readonly PREFIX="${WSM_HOME}/runtimes/wine-${WINE_VERSION}"
readonly TARBALL="${CACHE_DIR}/wine-${WINE_VERSION}.tar.xz"

# 主版本 + 次版本決定下載目錄：11.0 → 11.0/，11.5 → 11.x/
wine_url() {
  local minor="${WINE_VERSION#*.}"
  local dir
  if [[ "${minor%%.*}" == "0" ]]; then dir="${WINE_VERSION%%.*}.0"; else dir="${WINE_VERSION%%.*}.x"; fi
  printf 'https://dl.winehq.org/wine/source/%s/wine-%s.tar.xz' "${dir}" "${WINE_VERSION}"
}

# ---- 逾時設定（秒）-----------------------------------------------------------
readonly TIMEOUT_DOWNLOAD=900
readonly TIMEOUT_CONFIGURE=1200
readonly TIMEOUT_MAKE="${WSM_BUILD_TIMEOUT:-14400}"   # 完整編譯在 6C/12T 上約 1 小時以上
readonly TIMEOUT_QUICK=60

# ---- 共用工具 ---------------------------------------------------------------
log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# run_with_timeout <秒數> <指令...>：macOS 無 GNU timeout，用 watchdog 實作；逾時回傳 124
run_with_timeout() {
  local secs="$1"; shift
  "$@" &
  local cmd_pid=$!
  local marker
  marker="$(mktemp -t wsm-timeout)"; rm -f "${marker}"
  ( sleep "${secs}"
    if kill -0 "${cmd_pid}" 2>/dev/null; then touch "${marker}"; kill -TERM "${cmd_pid}" 2>/dev/null || true; fi
  ) 2>/dev/null &   # 靜音：watchdog 被清除時 bash 會印出 "Terminated" 訊息
  local watchdog_pid=$!
  local rc=0
  wait "${cmd_pid}" || rc=$?
  pkill -P "${watchdog_pid}" 2>/dev/null || true
  kill "${watchdog_pid}" 2>/dev/null || true
  wait "${watchdog_pid}" 2>/dev/null || true
  if [[ -e "${marker}" ]]; then rm -f "${marker}"; return 124; fi
  return "${rc}"
}

# 安全檢查：要刪除的目錄必須位於 WSM_HOME/build 之下，避免變數錯誤導致誤刪
safe_rm_build_dir() {
  local target="$1"
  case "${target}" in
    "${BUILD_ROOT}"/wine-*) rm -rf -- "${target}" ;;
    *) die "拒絕刪除非建置目錄：${target}" ;;
  esac
}

# ---- 1. 工具鏈檢查 ----------------------------------------------------------
setup_toolchain() {
  log "設定建置工具鏈"
  local brew_prefix
  brew_prefix="$(brew --prefix)"

  # keg-only 套件（llvm、lld、bison）不在預設 PATH，需明確指定
  LLVM_BIN="$(brew --prefix llvm)/bin"
  LLD_BIN="$(brew --prefix lld)/bin"
  BISON_BIN="$(brew --prefix bison)/bin"
  local tool
  for tool in "${LLVM_BIN}/clang" "${LLD_BIN}/lld-link" "${BISON_BIN}/bison"; do
    [[ -x "${tool}" ]] || die "找不到 ${tool}，請先執行 scripts/install-deps.sh"
  done

  # 確認 clang 可產出 Windows PE（x86_64 與 i386）
  local arch
  for arch in x86_64 i386; do
    if ! printf 'int main(void){return 0;}\n' \
        | run_with_timeout "${TIMEOUT_QUICK}" "${LLVM_BIN}/clang" -target "${arch}-windows" \
            -x c -c -o /dev/null - 2>/dev/null; then
      die "clang 無法以 ${arch}-windows 為目標編譯"
    fi
  done
  ok "clang $("${LLVM_BIN}/clang" --version | head -n1 | awk '{print $NF}') 可產出 x86_64/i386 PE"

  # 將工具鏈放在 PATH 最前面：lld（lld-link / ld.lld）、Homebrew bison
  export PATH="${LLD_BIN}:${BISON_BIN}:${LLVM_BIN}:${PATH}"

  # Unix 端（Mach-O）仍使用 Apple clang；Homebrew 函式庫路徑需明確提供
  export CC="/usr/bin/clang"
  export CPPFLAGS="-I${brew_prefix}/include"
  export LDFLAGS="-L${brew_prefix}/lib"
  export PKG_CONFIG_PATH="${brew_prefix}/lib/pkgconfig:$(brew --prefix freetype)/lib/pkgconfig:$(brew --prefix gnutls)/lib/pkgconfig"

  # PE 端交叉編譯器（Wine configure 支援的變數）
  export x86_64_CC="${LLVM_BIN}/clang"
  export i386_CC="${LLVM_BIN}/clang"
}

# ---- 2. 下載與驗證 ----------------------------------------------------------
fetch_source() {
  mkdir -p "${CACHE_DIR}" "${BUILD_ROOT}"

  if [[ ! -f "${TARBALL}" ]]; then
    local url
    url="$(wine_url)"
    log "下載 ${url}"
    # 先下載到暫存檔，驗證通過才改名，避免中斷留下半個檔案被誤用
    run_with_timeout "${TIMEOUT_DOWNLOAD}" curl -fL --proto '=https' --tlsv1.2 \
      --connect-timeout 30 --max-time "${TIMEOUT_DOWNLOAD}" \
      -o "${TARBALL}.part" "${url}" || die "下載失敗"
    mv -- "${TARBALL}.part" "${TARBALL}"
  fi

  local actual
  actual="$(shasum -a 256 "${TARBALL}" | awk '{print $1}')"
  if [[ "${actual}" != "${WINE_SHA256}" ]]; then
    rm -f -- "${TARBALL}"
    die "SHA-256 不符（預期 ${WINE_SHA256}，實際 ${actual}），已刪除下載檔"
  fi
  ok "原始碼 SHA-256 驗證通過"

  if [[ ! -d "${SRC_DIR}" ]]; then
    log "解壓縮原始碼"
    tar -xJf "${TARBALL}" -C "${BUILD_ROOT}"
  fi
  apply_patches
}

# ---- 2.1 套用 WSM 修補檔（patches/wine/*.patch，依檔名排序）-------------------
# 冪等：若反向套用的 dry-run 成功，代表已套用過，略過。
apply_patches() {
  local patch_dir="${PROJECT_ROOT}/patches/wine"
  [[ -d "${patch_dir}" ]] || return 0
  local p
  for p in "${patch_dir}"/*.patch; do
    [[ -f "${p}" ]] || continue
    if patch -d "${SRC_DIR}" -p1 -R --dry-run -s -f < "${p}" >/dev/null 2>&1; then
      ok "修補檔已套用：$(basename "${p}")"
    elif patch -d "${SRC_DIR}" -p1 --dry-run -s -f < "${p}" >/dev/null 2>&1; then
      patch -d "${SRC_DIR}" -p1 -s -f < "${p}"
      ok "套用修補檔：$(basename "${p}")"
    else
      die "修補檔無法套用（Wine 版本不符？）：${p}"
    fi
  done
}

# ---- 3. configure -----------------------------------------------------------
configure_wine() {
  mkdir -p "${OBJ_DIR}"
  log "執行 configure（log：${OBJ_DIR}/configure.log）"

  # 參數以陣列傳遞；關閉 macOS 上不存在或不需要的 Linux 子系統，
  # 明確啟用遊戲必要元件，讓缺依賴時 configure 直接失敗而非靜默略過。
  local args=(
    --prefix="${PREFIX}"
    --enable-archs=i386,x86_64   # 新 WoW64
    --disable-tests              # 不建置單元測試，縮短時間
    --with-mingw                 # 必須產出 PE 模組（由 x86_64_CC / i386_CC 指定 clang）
    --with-coreaudio             # 音效
    --with-vulkan                # winevulkan → MoltenVK
    # 強制直接載入 libMoltenVK.dylib：若 configure 先找到 Khronos loader（libvulkan），
    # Wine 不會設定 VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR，
    # loader 會略過 MoltenVK 這類 portability driver，導致 VK_ERROR_INCOMPATIBLE_DRIVER。
    # 將快取變數設為空字串，configure 便會退回偵測 -lMoltenVK。
    ac_cv_lib_soname_vulkan=
    --with-freetype
    --with-gnutls
    --with-sdl                   # 手把
    --with-opencl
    --without-x --without-wayland
    --without-alsa --without-oss --without-pulse
    --without-dbus --without-udev --without-inotify --without-v4l2
    --without-capi --without-sane --without-gphoto --without-usb
    --without-krb5 --without-gssapi --without-netapi
    --without-gstreamer          # 影音解碼後續評估（ffmpeg / gstreamer）
  )

  local rc=0
  ( cd "${OBJ_DIR}" && run_with_timeout "${TIMEOUT_CONFIGURE}" \
      "${SRC_DIR}/configure" "${args[@]}" ) > "${OBJ_DIR}/configure.log" 2>&1 || rc=$?
  if (( rc != 0 )); then
    tail -n 30 "${OBJ_DIR}/configure.log" >&2
    die "configure 失敗（exit ${rc}）"
  fi

  # 驗證：兩個 PE 架構都必須啟用，否則 64/32-bit Windows 程式無法執行
  local pe_archs
  pe_archs="$(sed -n -E 's/^PE_ARCHS[[:space:]]*=[[:space:]]*//p' "${OBJ_DIR}/Makefile")"
  [[ "${pe_archs}" == *i386* && "${pe_archs}" == *x86_64* ]] \
    || die "PE 交叉編譯未完整啟用（PE_ARCHS='${pe_archs}'）"
  ok "configure 完成（PE_ARCHS=${pe_archs}）"

  # 驗證：Vulkan 必須直連 MoltenVK（見 args 中 ac_cv_lib_soname_vulkan 的說明）
  grep -q '^#define SONAME_LIBVULKAN "libMoltenVK.dylib"' "${OBJ_DIR}/include/config.h" \
    || die "Vulkan 未直連 MoltenVK（檢查 include/config.h 的 SONAME_LIBVULKAN）"
  ok "Vulkan 直連 libMoltenVK.dylib"

  # 列出 configure 對缺少功能的警告，方便判斷相容性影響
  grep -E '^configure: (WARNING|OpenCL|.*won.t be supported)' "${OBJ_DIR}/configure.log" >&2 || true
}

# ---- 4. make / install ------------------------------------------------------
build_and_install() {
  local jobs
  jobs="$(sysctl -n hw.ncpu)"
  log "編譯（-j${jobs}，逾時 ${TIMEOUT_MAKE}s，log：${OBJ_DIR}/build.log）"
  local rc=0
  run_with_timeout "${TIMEOUT_MAKE}" make -C "${OBJ_DIR}" -j"${jobs}" \
    > "${OBJ_DIR}/build.log" 2>&1 || rc=$?
  if (( rc != 0 )); then
    tail -n 40 "${OBJ_DIR}/build.log" >&2
    [[ ${rc} -eq 124 ]] && die "編譯逾時；可用 WSM_BUILD_TIMEOUT 加大"
    die "編譯失敗（exit ${rc}）"
  fi
  ok "編譯完成"

  log "安裝到 ${PREFIX}"
  run_with_timeout "${TIMEOUT_CONFIGURE}" make -C "${OBJ_DIR}" install \
    > "${OBJ_DIR}/install.log" 2>&1 || die "make install 失敗，見 ${OBJ_DIR}/install.log"
  ok "安裝完成"
}

# ---- 5. 安裝後驗證 ----------------------------------------------------------
verify_install() {
  local wine_bin="${PREFIX}/bin/wine"
  [[ -x "${wine_bin}" ]] || die "找不到 ${wine_bin}"
  ok "$(run_with_timeout "${TIMEOUT_QUICK}" "${wine_bin}" --version)"

  # PE 模組必須存在（確認不是 Unix-only 的建置）
  local d
  for d in x86_64-windows i386-windows; do
    [[ -f "${PREFIX}/lib/wine/${d}/kernel32.dll" ]] || die "缺少 ${d}/kernel32.dll"
  done
  ok "x86_64 / i386 PE 模組齊全"

  [[ -f "${PREFIX}/lib/wine/x86_64-windows/winevulkan.dll" ]] \
    || warn "未建置 winevulkan.dll，Vulkan/MoltenVK 將無法使用"

  # DXMT 需要 winemac.so 匯出 Metal view 相關符號（patches/wine/0001-*）
  local sym missing=0
  for sym in _get_win_data _release_win_data _macdrv_view_create_metal_view \
             _macdrv_view_get_metal_layer _macdrv_view_release_metal_view; do
    nm -gU "${PREFIX}/lib/wine/x86_64-unix/winemac.so" | awk '{print $NF}' | grep -qx "${sym}" || { warn "winemac.so 未匯出 ${sym}"; missing=1; }
  done
  (( missing == 0 )) && ok "winemac.so 已匯出 DXMT 所需符號"
}

main() {
  case "${1:-}" in
    "") ;;
    --clean) safe_rm_build_dir "${OBJ_DIR}"; safe_rm_build_dir "${SRC_DIR}" ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) die "未知參數：$1（可用：--clean）" ;;
  esac

  setup_toolchain
  fetch_source
  configure_wine
  build_and_install
  verify_install
  ok "Wine ${WINE_VERSION} 已安裝於 ${PREFIX}"
}

main "$@"
