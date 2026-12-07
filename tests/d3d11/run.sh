#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# tests/d3d11/run.sh — D3D11 圖形能力測試（Game Runtime）
#
# 流程：
#   1. 以 winegcc + LLVM clang/lld 交叉編譯 triangle.c → build/triangle.exe
#   2. 分別以 wined3d 的 OpenGL 與 Vulkan（MoltenVK）renderer 執行；
#      renderer=default 不指定 wined3d 後端（用於 DXMT 等取代 d3d11.dll 的 runtime 變體）
#   3. 彙整：GPU、Feature Level、像素驗證、FPS
#
# 用法：tests/d3d11/run.sh [秒數]          （FPS 量測秒數，預設 5）
#       WSM_D3D11_RENDERERS="vulkan" tests/d3d11/run.sh   （只測指定 renderer）
#       WSM_WINE_VERSION=11.0-dxmt WSM_D3D11_RENDERERS=default tests/d3d11/run.sh   （DXMT）
#       WSM_D3D11_ARCH=i386 ...                                  （32-bit 程式，經 WoW64）
#
# 結束碼：任一 renderer 達到「像素驗證通過且 Feature Level ≥ 11_0」→ 0，否則 1。
#   這是「遊戲可用性」門檻，不是單純的冒煙測試；在目前的 Intel Mac + MoltenVK
#   + wined3d 組合下預期為 1（最高 FL 9_3），詳見 docs/GRAPHICS.md。
#
# 注意：會開啟一個 640x480 視窗；需在已登入的圖形工作階段執行。
# =============================================================================
set -euo pipefail

readonly HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly ROOT="$(cd "${HERE}/../.." && pwd)"
readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly RUNTIME="${WSM_HOME}/runtimes/wine-${WSM_WINE_VERSION:-11.0}"
readonly BUILD_DIR="${HERE}/build"
# 目標架構：x86_64（預設）或 i386（經 WoW64 執行 32-bit 程式）
readonly ARCH="${WSM_D3D11_ARCH:-x86_64}"
readonly EXE="${BUILD_DIR}/triangle-${ARCH}.exe"
readonly SECONDS_ARG="${1:-5}"
readonly RENDERERS="${WSM_D3D11_RENDERERS:-gl vulkan}"
readonly RUN_TIMEOUT=120
# 每個 runtime 使用獨立 prefix（prefix 名稱不允許 '.'，轉為 '_'）
readonly PREFIX_NAME="wsm-d3d11-$(printf '%s' "${WSM_WINE_VERSION:-11.0}" | tr '.' '_')"

die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# ---- 參數驗證（白名單）-------------------------------------------------------
[[ "${SECONDS_ARG}" =~ ^[0-9]{1,3}$ ]] || die "秒數必須是 0–999 的整數"
for r in ${RENDERERS}; do
  [[ "${r}" == "gl" || "${r}" == "vulkan" || "${r}" == "default" ]] || die "不支援的 renderer：${r}（可用：gl vulkan default）"
done
[[ "${ARCH}" == "x86_64" || "${ARCH}" == "i386" ]] || die "WSM_D3D11_ARCH 必須是 x86_64 或 i386"
[[ -x "${RUNTIME}/bin/winegcc" ]] || die "找不到 ${RUNTIME}，請先執行 scripts/build-wine.sh"

# ---- 1. 編譯 ----------------------------------------------------------------
mkdir -p "${BUILD_DIR}"
if [[ ! -f "${EXE}" || "${HERE}/triangle.c" -nt "${EXE}" ]]; then
  printf '[INFO] 編譯 %s\n' "$(basename "${EXE}")"
  # winegcc 透過 PATH 尋找 clang 與 lld-link（keg-only，需明確加入）
  PATH="$(brew --prefix lld)/bin:$(brew --prefix llvm)/bin:${PATH}" \
    "${RUNTIME}/bin/winegcc" -b "${ARCH}-windows" -mconsole -O2 -Wall \
      -o "${EXE}" "${HERE}/triangle.c" -ld3d11 -ldxgi -ld3dcompiler \
    || die "編譯失敗"
fi

# ---- 2. 執行（bash 內建逾時；不可經 SIP 保護的系統程式轉手，否則 DYLD_* 會被清除）----
run_one() {
  local renderer="$1" log="$2"
  # default：不設定 WINE_D3D_CONFIG，讓 runtime 自己的 d3d11.dll 決定
  local d3d_config=""
  [[ "${renderer}" != "default" ]] && d3d_config="renderer=${renderer}"
  WSM_PREFIX="${PREFIX_NAME}" WINEDEBUG="-all" WINE_D3D_CONFIG="${d3d_config}" \
    "${ROOT}/bin/wsm-wine" "${EXE}" "${SECONDS_ARG}" > "${log}" 2>&1 &
  local pid=$! waited=0
  while kill -0 "${pid}" 2>/dev/null; do
    if (( waited >= RUN_TIMEOUT * 10 )); then
      kill -TERM "${pid}" 2>/dev/null || true
      WINEPREFIX="${WSM_HOME}/prefixes/${PREFIX_NAME}" "${RUNTIME}/bin/wineserver" -k 2>/dev/null || true
      echo "error=timeout" >> "${log}"
      return 124
    fi
    sleep 0.1; waited=$((waited + 1))
  done
  local rc=0; wait "${pid}" || rc=$?
  echo "exit=${rc}" >> "${log}"
  return 0
}

# 從 log 取出 key=value（只取第一筆；去除 Windows 換行）
field() { tr -d '\r' < "$2" | sed -n "s/^$1=//p" | head -n 1; }

# Feature Level 十六進位 → 可讀格式（0xb000 → 11_0）
fl_name() {
  case "$1" in
    0xb100) echo "11_1" ;; 0xb000) echo "11_0" ;; 0xa100) echo "10_1" ;; 0xa000) echo "10_0" ;;
    0x9300) echo "9_3" ;;  0x9200) echo "9_2" ;;  0x9100) echo "9_1" ;;  "") echo "-" ;; *) echo "$1" ;;
  esac
}

LOG_DIR="$(mktemp -d -t wsm-d3d11)"
game_ready_any=0
printf '\n%-8s %-20s %-6s %-8s %-8s %-10s %s\n' "renderer" "adapter" "FL" "ready" "verify" "fps" "error"
for r in ${RENDERERS}; do
  log="${LOG_DIR}/${r}.log"
  run_one "${r}" "${log}" || true
  fl="$(field feature_level "${log}")"
  ready="$(field game_ready "${log}")"
  verify="$(field verify "${log}")"
  printf '%-8s %-20s %-6s %-8s %-8s %-10s %s\n' "${r}" "$(field adapter "${log}" | cut -c1-20)" \
    "$(fl_name "${fl}")" "${ready:--}" "${verify:--}" "$(field fps "${log}")" "$(field error "${log}")"
  if [[ "${verify}" == "PASS" && "${ready}" == "yes" ]]; then game_ready_any=1; fi
done
printf '\nlog：%s\n' "${LOG_DIR}"

if (( game_ready_any )); then
  printf '\033[1;32m[PASS]\033[0m 至少一個 renderer 達到遊戲可用門檻（FL ≥ 11_0 且繪製正確）\n'
else
  printf '\033[1;33m[FAIL]\033[0m 沒有 renderer 達到遊戲可用門檻（FL ≥ 11_0 且繪製正確）\n'
  exit 1
fi
