#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# tests/d3d11/run-features.sh — D3D11 功能測試套件（features.c）
#
# 涵蓋：clear、貼圖取樣、深度、alpha 混色、4x MSAA、instancing、動態常數緩衝區、
#       render-to-texture、compute shader、geometry shader、tessellation、
#       stream output、deferred context、BC1 壓縮貼圖、occlusion query。
#
# 用法：
#   tests/d3d11/run-features.sh                          # 預設 runtime 11.0-dxmt、x86_64
#   WSM_D3D11_ARCH=i386 tests/d3d11/run-features.sh      # 32-bit（WoW64）
#   tests/d3d11/run-features.sh compute                  # 只跑單一測試
#   WSM_WINE_VERSION=11.0 tests/d3d11/run-features.sh    # wined3d（預期 FL < 11_0 → 無法建立裝置）
#
# 結束碼：0 = 無 FAIL；1 = 有 FAIL 或裝置建立失敗／逾時。
# 不開視窗（全部離屏繪製），可在背景執行。
# =============================================================================
set -euo pipefail

readonly HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly ROOT="$(cd "${HERE}/../.." && pwd)"
readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly WINE_VER="${WSM_WINE_VERSION:-11.0-dxmt}"
readonly RUNTIME="${WSM_HOME}/runtimes/wine-${WINE_VER}"
readonly ARCH="${WSM_D3D11_ARCH:-x86_64}"
readonly BUILD_DIR="${HERE}/build"
readonly EXE="${BUILD_DIR}/features-${ARCH}.exe"
readonly ONLY="${1:-}"
readonly RUN_TIMEOUT=180
readonly PREFIX_NAME="wsm-d3d11-$(printf '%s' "${WINE_VER}" | tr '.' '_')"

die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# ---- 參數驗證（白名單）-------------------------------------------------------
[[ "${ARCH}" == "x86_64" || "${ARCH}" == "i386" ]] || die "WSM_D3D11_ARCH 必須是 x86_64 或 i386"
[[ -z "${ONLY}" || "${ONLY}" =~ ^[a-z0-9_]{1,32}$ ]] || die "測試名稱不合法：${ONLY}"
[[ -x "${RUNTIME}/bin/winegcc" ]] || die "找不到 ${RUNTIME}（先執行 scripts/build-wine.sh / install-dxmt.sh）"

# ---- 1. 編譯（winegcc 透過 PATH 尋找 keg-only 的 clang 與 lld-link）------------
mkdir -p "${BUILD_DIR}"
if [[ ! -f "${EXE}" || "${HERE}/features.c" -nt "${EXE}" ]]; then
  printf '[INFO] 編譯 %s\n' "$(basename "${EXE}")"
  PATH="$(brew --prefix lld)/bin:$(brew --prefix llvm)/bin:${PATH}" \
    "${RUNTIME}/bin/winegcc" -b "${ARCH}-windows" -mconsole -O2 -Wall \
      -o "${EXE}" "${HERE}/features.c" -ld3d11 -ldxgi -ld3dcompiler \
    || die "編譯失敗"
fi

# ---- 2. 執行（bash 內建逾時；不經 SIP 保護程式轉手，避免 DYLD_* 被清除）--------
LOG="$(mktemp -t wsm-d3d11-features)"
args=("${EXE}")
[[ -n "${ONLY}" ]] && args+=("${ONLY}")
WSM_WINE_VERSION="${WINE_VER}" WSM_PREFIX="${PREFIX_NAME}" WINEDEBUG="-all" \
  "${ROOT}/bin/wsm-wine" "${args[@]}" > "${LOG}" 2>&1 &
pid=$! waited=0 rc=0
while kill -0 "${pid}" 2>/dev/null; do
  if (( waited >= RUN_TIMEOUT * 10 )); then
    kill -TERM "${pid}" 2>/dev/null || true
    WINEPREFIX="${WSM_HOME}/prefixes/${PREFIX_NAME}" "${RUNTIME}/bin/wineserver" -k 2>/dev/null || true
    die "逾時（${RUN_TIMEOUT}s），log：${LOG}"
  fi
  sleep 0.1; waited=$((waited + 1))
done
wait "${pid}" || rc=$?

# ---- 3. 彙整 ----------------------------------------------------------------
clean="$(tr -d '\r' < "${LOG}")"
printf '\nruntime=%s arch=%s %s %s\n\n' "${WINE_VER}" "${ARCH}" \
  "$(sed -n 's/^feature_level=/FL=/p' <<< "${clean}")" "$(sed -n 's/^adapter=/GPU=/p' <<< "${clean}")"
grep -q '^summary ' <<< "${clean}" || { grep -E '^error=' <<< "${clean}" || tail -n 20 "${LOG}"; die "未完成（exit ${rc}），log：${LOG}"; }

printf '%-18s %-6s %8s  %s\n' "test" "result" "ms" "detail"
sed -nE 's/^test=([^ ]+) result=([A-Z]+) ms=([0-9.]+) detail=(.*)$/\1|\2|\3|\4/p' <<< "${clean}" |
while IFS='|' read -r name result ms detail; do
  case "${result}" in
    PASS) color='32' ;; FAIL) color='31' ;; *) color='33' ;;
  esac
  printf '%-18s \033[%sm%-6s\033[0m %8s  %s\n' "${name}" "${color}" "${result}" "${ms}" "${detail}"
done
summary="$(grep '^summary ' <<< "${clean}")"
printf '\n%s\nlog：%s\n' "${summary}" "${LOG}"
[[ "${summary}" == *" fail=0 "* ]] || exit 1
