#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# build-dxmt.sh — 從原始碼建置 DXMT（D3D11/D3D10 → Metal）
#
# 用法：
#   scripts/build-dxmt.sh            # 取得原始碼 → 64/32-bit 交叉編譯 → 產出 stage
#   scripts/build-dxmt.sh --clean    # 先清除建置目錄
#   scripts/install-dxmt.sh --from ~/.wsm/build/dxmt-v0.80-stage --force   # 安裝成 runtime 變體
#
# 產出（與官方 builtin 預編譯包相同結構，供 install-dxmt.sh --from 使用）：
#   ${WSM_HOME}/build/dxmt-<版本>-stage/{x86_64-windows,i386-windows,x86_64-unix}/
#
# 依賴（Brewfile）：llvm@15（DXBC → Metal AIR 編譯器 airconv 要求 LLVM 15 靜態庫）、
#   mingw-w64（Windows PE 交叉編譯，DXMT 為 C++ 專案）、meson、ninja；
#   另需 Xcode Metal Toolchain（xcodebuild -downloadComponent MetalToolchain）。
#   Wine 建置目錄（scripts/build-wine.sh 產出）提供 headers 與 winebuild。
# =============================================================================
set -euo pipefail

# ---- 版本（升級時更新 tag 與 commit；commit 用於防止 tag 被改寫）-------------
readonly DXMT_TAG="v0.80"
readonly DXMT_COMMIT="589adb780354b461645b29999cefaf533594ee99"
readonly DXMT_REPO="https://github.com/3Shain/dxmt.git"

readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly WINE_VERSION="${WSM_WINE_BASE:-11.0}"
readonly WINE_OBJ="${WSM_HOME}/build/wine-${WINE_VERSION}-obj"
readonly SRC_DIR="${WSM_HOME}/build/dxmt-${DXMT_TAG}"
readonly BUILD64="${SRC_DIR}/build.x86_64"
readonly BUILD32="${SRC_DIR}/build.i386"
readonly STAGE="${WSM_HOME}/build/dxmt-${DXMT_TAG}-stage"
readonly LLVM15="$(brew --prefix llvm@15)"

readonly TIMEOUT_GIT=600
readonly TIMEOUT_BUILD="${WSM_BUILD_TIMEOUT:-7200}"

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# run_with_timeout <秒數> <指令...>：macOS 無 GNU timeout；逾時回傳 124
run_with_timeout() {
  local secs="$1"; shift
  "$@" &
  local pid=$! waited=0
  while kill -0 "${pid}" 2>/dev/null; do
    if (( waited >= secs )); then kill -TERM "${pid}" 2>/dev/null || true; wait "${pid}" 2>/dev/null || true; return 124; fi
    sleep 1; waited=$((waited + 1))
  done
  local rc=0; wait "${pid}" || rc=$?; return "${rc}"
}

# 安全刪除：僅限 WSM_HOME/build/dxmt-* 之下
safe_rm() {
  case "$1" in
    "${WSM_HOME}/build/dxmt-"*) rm -rf -- "$1" ;;
    *) die "拒絕刪除：$1" ;;
  esac
}

# ---- 1. 前置檢查 ------------------------------------------------------------
preflight() {
  local t
  for t in meson ninja git xxd x86_64-w64-mingw32-gcc i686-w64-mingw32-gcc x86_64-w64-mingw32-windres; do
    command -v "${t}" >/dev/null 2>&1 || die "找不到 ${t}，請先執行 scripts/install-deps.sh"
  done
  [[ -f "${LLVM15}/lib/libLLVMCore.a" ]] || die "llvm@15 缺少靜態庫（${LLVM15}/lib/libLLVMCore.a）"
  xcrun -sdk macosx metal --version >/dev/null 2>&1 \
    || die "Metal Toolchain 未安裝：xcodebuild -downloadComponent MetalToolchain"
  [[ -f "${WINE_OBJ}/Makefile" ]] || die "找不到 Wine 建置目錄 ${WINE_OBJ}，請先執行 scripts/build-wine.sh"
  ok "工具鏈：$(x86_64-w64-mingw32-gcc --version | head -n1)；LLVM $("${LLVM15}/bin/llvm-config" --version)；$(xcrun -sdk macosx metal --version 2>&1 | head -n1)"
}

# ---- 2. 取得原始碼（含 submodule），並驗證 commit -----------------------------
fetch_source() {
  if [[ ! -d "${SRC_DIR}/.git" ]]; then
    log "git clone ${DXMT_REPO}（${DXMT_TAG}）"
    run_with_timeout "${TIMEOUT_GIT}" git clone -q --depth 1 --branch "${DXMT_TAG}" \
      --recurse-submodules --shallow-submodules "${DXMT_REPO}" "${SRC_DIR}" || die "git clone 失敗"
  fi
  local head
  head="$(git -C "${SRC_DIR}" rev-parse HEAD)"
  [[ "${head}" == "${DXMT_COMMIT}" ]] || die "commit 不符：預期 ${DXMT_COMMIT}，實際 ${head}"
  ok "DXMT ${DXMT_TAG} @ ${head:0:12}"
  # 記錄 submodule commit 以利重現
  git -C "${SRC_DIR}" submodule status | sed 's/^/      submodule /'
}

# ---- 2.1 套用 WSM 修補檔（patches/dxmt/*.patch，依檔名排序；冪等）--------------
apply_patches() {
  local patch_dir p
  patch_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/patches/dxmt"
  [[ -d "${patch_dir}" ]] || return 0
  for p in "${patch_dir}"/*.patch; do
    [[ -f "${p}" ]] || continue
    if patch -d "${SRC_DIR}" -p1 -R --dry-run -s -f < "${p}" >/dev/null 2>&1; then
      ok "修補檔已套用：$(basename "${p}")"
    elif patch -d "${SRC_DIR}" -p1 --dry-run -s -f < "${p}" >/dev/null 2>&1; then
      patch -d "${SRC_DIR}" -p1 -s -f < "${p}"
      ok "套用修補檔：$(basename "${p}")"
    else
      die "修補檔無法套用（DXMT 版本不符？）：${p}"
    fi
  done
}

# ---- 3. meson 交叉編譯 ------------------------------------------------------
# $1: build 目錄  $2: cross file
build_one() {
  local dir="$1" cross="$2"
  if [[ ! -f "${dir}/build.ninja" ]]; then
    log "meson setup $(basename "${dir}")"
    ( cd "${SRC_DIR}" && meson setup "${dir}" \
        --cross-file "${cross}" \
        --buildtype release \
        -Dnative_llvm_path="${LLVM15}" \
        -Dwine_build_path="${WINE_OBJ}" \
        -Dwine_builtin_dll=true ) > "${dir}.setup.log" 2>&1 \
      || { tail -n 30 "${dir}.setup.log" >&2; die "meson setup 失敗（log：${dir}.setup.log）"; }
  fi
  log "meson compile $(basename "${dir}")（log：${dir}.build.log）"
  local rc=0
  run_with_timeout "${TIMEOUT_BUILD}" meson compile -C "${dir}" > "${dir}.build.log" 2>&1 || rc=$?
  if (( rc != 0 )); then
    grep -E 'error|Error' "${dir}.build.log" | head -n 20 >&2 || tail -n 30 "${dir}.build.log" >&2
    die "建置失敗（exit ${rc}）"
  fi
  ok "$(basename "${dir}") 完成"
}

# ---- 4. 收集成果到 stage（與官方預編譯包相同結構）-----------------------------
# $1: build 目錄  $2: 目標子目錄（x86_64-windows / i386-windows）
collect_pe() {
  local dir="$1" sub="$2" f found
  mkdir -p "${STAGE}/${sub}"
  for f in d3d11.dll dxgi.dll d3d10core.dll winemetal.dll; do
    found="$(find "${dir}/src" -name "${f}" -type f | head -n 1)"
    [[ -n "${found}" ]] || die "找不到建置產物 ${f}（${dir}）"
    install -m 644 "${found}" "${STAGE}/${sub}/${f}"
  done
  # 去除除錯符號（約縮小 75%；與官方預編譯包一致）
  local strip_bin="x86_64-w64-mingw32-strip"
  [[ "${sub}" == "i386-windows" ]] && strip_bin="i686-w64-mingw32-strip"
  "${strip_bin}" --strip-debug "${STAGE}/${sub}"/*.dll
}

main() {
  if [[ "${1:-}" == "--clean" ]]; then
    safe_rm "${BUILD64}"; safe_rm "${BUILD32}"; safe_rm "${STAGE}"
  fi
  preflight
  fetch_source
  apply_patches

  build_one "${BUILD64}" build-win64.txt
  build_one "${BUILD32}" build-win32.txt

  [[ -d "${STAGE}" ]] && safe_rm "${STAGE}"
  collect_pe "${BUILD64}" x86_64-windows
  collect_pe "${BUILD32}" i386-windows
  mkdir -p "${STAGE}/x86_64-unix"
  local so
  so="$(find "${BUILD64}/src" -name 'winemetal.so' -type f | head -n 1)"
  [[ -n "${so}" ]] || die "找不到 winemetal.so"
  install -m 755 "${so}" "${STAGE}/x86_64-unix/winemetal.so"
  strip -S -x "${STAGE}/x86_64-unix/winemetal.so"   # 只去除除錯與區域符號，保留匯出符號

  printf 'dxmt: %s\ncommit: %s\nrepo: %s\nbuilt: from source (llvm@15 %s, %s)\n' \
    "${DXMT_TAG}" "${DXMT_COMMIT}" "${DXMT_REPO}" "$("${LLVM15}/bin/llvm-config" --version)" \
    "$(x86_64-w64-mingw32-gcc --version | head -n1)" > "${STAGE}/BUILD_INFO"
  ok "DXMT stage：${STAGE}"
  log "安裝：scripts/install-dxmt.sh --from ${STAGE} --force"
}

main "$@"
