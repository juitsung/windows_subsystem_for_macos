#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# smoke-wine.sh — Game Runtime 煙霧測試
#
# 在獨立、可拋棄的 prefix（wsm-smoketest）中驗證：
#   1. wineboot 可無人值守完成（不被 Mono/Gecko 對話框卡住）
#   2. 64-bit 與 32-bit（WoW64）cmd.exe 可執行
#   3. FreeType / GnuTLS / Vulkan 函式庫可在 Wine 內載入
#
# 用法：tests/smoke-wine.sh [--keep]   （--keep：保留測試 prefix 以便除錯）
#
# 注意：逾時以 bash 內建方式實作，刻意不經過 /usr/bin/perl、/usr/bin/timeout 等
# SIP 保護的系統執行檔，否則 DYLD_* 變數會被清除，造成假性失敗。
# =============================================================================
set -euo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly LAUNCHER="${ROOT}/bin/wsm-wine"
readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly PREFIX_NAME="wsm-smoketest"
readonly PREFIX_DIR="${WSM_HOME}/prefixes/${PREFIX_NAME}"
readonly WINESERVER="${WSM_HOME}/runtimes/wine-${WSM_WINE_VERSION:-11.0}/bin/wineserver"
readonly LOG_DIR="$(mktemp -d -t wsm-smoke)"

export WSM_PREFIX="${PREFIX_NAME}"
export WINEDEBUG="err+all,-fixme-all"

pass=0; fail=0
ok()   { printf '\033[1;32m[PASS]\033[0m %s\n' "$*"; pass=$((pass+1)); }
bad()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*"; fail=$((fail+1)); }

# run_with_timeout <秒數> <log 檔> <指令...>：輸出寫入 log；逾時回傳 124
run_with_timeout() {
  local secs="$1" log="$2"; shift 2
  "$@" > "${log}" 2>&1 &
  local pid=$! waited=0
  while kill -0 "${pid}" 2>/dev/null; do
    if (( waited >= secs * 10 )); then
      kill -TERM "${pid}" 2>/dev/null || true
      "${WINESERVER}" -k 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
      return 124
    fi
    sleep 0.1; waited=$((waited+1))
  done
  local rc=0; wait "${pid}" || rc=$?
  return "${rc}"
}

cleanup() {
  WINEPREFIX="${PREFIX_DIR}" "${WINESERVER}" -k 2>/dev/null || true
  if [[ "${1:-}" != "--keep" ]]; then
    # 只刪除測試專用 prefix，路徑再次比對以防誤刪
    [[ "${PREFIX_DIR}" == "${WSM_HOME}/prefixes/wsm-smoketest" ]] && rm -rf -- "${PREFIX_DIR}"
  fi
  printf '測試 log：%s\n' "${LOG_DIR}"
}
trap 'cleanup "${1:-}"' EXIT

# ---- 1. wineboot ------------------------------------------------------------
rc=0; run_with_timeout 300 "${LOG_DIR}/wineboot.log" "${LAUNCHER}" wineboot --init || rc=$?
if (( rc == 0 )); then ok "wineboot --init 完成"; else bad "wineboot --init（exit ${rc}）"; fi

# ---- 2. 64-bit / 32-bit cmd -------------------------------------------------
rc=0; run_with_timeout 60 "${LOG_DIR}/cmd64.log" "${LAUNCHER}" cmd /c 'echo ARCH=%PROCESSOR_ARCHITECTURE%' || rc=$?
if (( rc == 0 )) && tr -d '\r' < "${LOG_DIR}/cmd64.log" | grep -qx 'ARCH=AMD64'; then
  ok "64-bit cmd.exe（AMD64）"
else
  bad "64-bit cmd.exe（exit ${rc}）"
fi

rc=0; run_with_timeout 60 "${LOG_DIR}/cmd32.log" "${LAUNCHER}" 'C:\windows\syswow64\cmd.exe' /c 'echo ARCH=%PROCESSOR_ARCHITECTURE%' || rc=$?
if (( rc == 0 )) && tr -d '\r' < "${LOG_DIR}/cmd32.log" | grep -qx 'ARCH=x86'; then
  ok "32-bit cmd.exe（WoW64, x86）"
else
  bad "32-bit cmd.exe（exit ${rc}）"
fi

# ---- 3. 函式庫載入 ----------------------------------------------------------
if cat "${LOG_DIR}"/*.log | grep -q 'cannot find the FreeType'; then
  bad "FreeType 無法載入"
else
  ok "FreeType 已載入"
fi
if cat "${LOG_DIR}"/*.log | grep -q 'failed to load libgnutls'; then
  bad "GnuTLS 無法載入"
else
  ok "GnuTLS 已載入"
fi
if cat "${LOG_DIR}"/*.log | grep -qiE 'vulkan.*(failed|not found|unable)'; then
  bad "Vulkan loader 載入有錯誤"
else
  ok "未偵測到 Vulkan loader 錯誤"
fi

printf '\n結果：%d 通過，%d 失敗\n' "${pass}" "${fail}"
(( fail == 0 ))
