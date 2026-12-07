#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# tests/apps/run-fontcheck.sh — 檢查 prefix 的繁體中文字型對應
#
# 用法：tests/apps/run-fontcheck.sh [prefix 名稱]   （預設 wsm-fontcheck：可拋棄的測試 prefix）
# 結束碼：0 = 所有字型都能顯示中文；1 = 有字型會顯示方塊。
# =============================================================================
set -euo pipefail

readonly HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly ROOT="$(cd "${HERE}/../.." && pwd)"
readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly RUNTIME="${WSM_HOME}/runtimes/wine-${WSM_WINE_VERSION:-11.0}"
readonly PREFIX_NAME="${1:-wsm-fontcheck}"
readonly EXE="${HERE}/build/fontcheck.exe"

die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
[[ "${PREFIX_NAME}" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "prefix 名稱不合法：${PREFIX_NAME}"

# 編譯（原始碼較新時才重編）
mkdir -p "${HERE}/build"
if [[ ! -f "${EXE}" || "${HERE}/fontcheck.c" -nt "${EXE}" ]]; then
  PATH="$(brew --prefix lld)/bin:$(brew --prefix llvm)/bin:${PATH}" \
    "${RUNTIME}/bin/winegcc" -b x86_64-windows -mconsole -O2 -Wall -o "${EXE}" "${HERE}/fontcheck.c" -lgdi32 \
    || die "編譯失敗"
fi

out="$(WSM_PREFIX="${PREFIX_NAME}" WINEDEBUG=-all "${ROOT}/bin/wsm-wine" "${EXE}" 2>/dev/null | tr -d '\r')" || true
printf '%s\n' "${out}"
if grep -q 'cjk=FAIL' <<< "${out}"; then
  printf '\033[1;31m[FAIL]\033[0m 有字型會把中文顯示成方塊（先執行 scripts/setup-prefix.sh %s）\n' "${PREFIX_NAME}"
  exit 1
fi
printf '\033[1;32m[PASS]\033[0m 所有字型都能顯示繁體中文\n'
