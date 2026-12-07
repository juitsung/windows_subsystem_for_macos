#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# setup-prefix.sh — 一般應用程式（非遊戲）的 Wine prefix 基礎設定
#
# 用法：
#   scripts/setup-prefix.sh <prefix 名稱>          # 例：scripts/setup-prefix.sh line
#   WSM_WINE_VERSION=11.0 scripts/setup-prefix.sh office
#
# 設定內容（可重複執行，結果相同）：
#   1. 繁體中文字型對應（Replacements）：Microsoft JhengHei、PMingLiU 等 Windows 字型名稱
#      → macOS 的「PingFang TC」（蘋方-繁）。未設定時 Wine 會退回 Apple LiSung（舊式宋體）。
#   2. 字型連結（FontLink\SystemLink）：Tahoma、Arial、Segoe UI、MS Shell Dlg 等西文字型
#      缺中文字時，改由 PingFang TC 補字。未設定時對話框／按鈕裡的中文會顯示成方塊
#      （2026-12-07 以 tests/apps/fontcheck.exe 實測）。
#
# 字型以「字族名稱」對應，不寫死檔案路徑：PingFang.ttc 位於 macOS 動態下載的字型資產
# （/System/Library/AssetsV2/…/<雜湊>.asset/），路徑會隨系統更新改變；Wine 經 CoreText 列舉。
#
# 復原：WSM_PREFIX=<名稱> bin/wsm-wine regedit 刪除
#   HKCU\Software\Wine\Fonts\Replacements 與 HKLM\…\FontLink\SystemLink 下本腳本建立的值。
# =============================================================================
set -euo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly PREFIX_NAME="${1:-}"
readonly TIMEOUT=120

log() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()  { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

[[ "${PREFIX_NAME}" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "用法：setup-prefix.sh <prefix 名稱>（[A-Za-z0-9_-]{1,32}）"

# ---- 對應表 -----------------------------------------------------------------
readonly CJK_FACE="PingFang TC"
readonly CJK_FILE="PingFang.ttc"
# Windows 繁中常用字型（含中文名稱），以及常被應用程式寫死的 UI 字型
readonly REPLACE_FONTS=(
  "Microsoft JhengHei" "Microsoft JhengHei UI" "微軟正黑體"
  "Microsoft JhengHei Light" "Microsoft JhengHei UI Light"
  "PMingLiU" "新細明體" "PMingLiU-ExtB" "MingLiU" "細明體" "MingLiU_HKSCS"
  "DFKai-SB" "標楷體"
  "Microsoft YaHei" "Microsoft YaHei UI" "SimSun" "NSimSun" "SimHei"
)
# 需要中文備援字型的西文字型（SystemLink）
readonly LINK_FONTS=(
  "Tahoma" "Arial" "Segoe UI" "Segoe UI Semibold" "MS Shell Dlg" "MS Shell Dlg 2"
  "Microsoft Sans Serif" "Lucida Sans Unicode" "Courier New" "Times New Roman" "Verdana"
)

# ---- 產生 .reg（UTF-16LE + BOM：值名稱含中文，regedit 需要 Unicode 格式）--------
reg_utf8="$(mktemp -t wsm-prefix)"
reg_utf16="${reg_utf8}.reg"
trap 'rm -f -- "${reg_utf8}" "${reg_utf16}"' EXIT

{
  printf 'Windows Registry Editor Version 5.00\r\n\r\n'
  printf '[HKEY_CURRENT_USER\\Software\\Wine\\Fonts\\Replacements]\r\n'
  for f in "${REPLACE_FONTS[@]}"; do
    printf '"%s"="%s"\r\n' "${f}" "${CJK_FACE}"
  done
  printf '\r\n[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink]\r\n'
  # REG_MULTI_SZ 以 hex(7) 表示：UTF-16LE 字串 "檔名,字族" + 結尾雙 NUL
  link_hex="$(printf '%s,%s' "${CJK_FILE}" "${CJK_FACE}" | iconv -f UTF-8 -t UTF-16LE | xxd -p | tr -d '\n' | sed -E 's/(..)/\1,/g')00,00,00,00"
  for f in "${LINK_FONTS[@]}"; do
    printf '"%s"=hex(7):%s\r\n' "${f}" "${link_hex}"
  done
} > "${reg_utf8}"
{ printf '\xff\xfe'; iconv -f UTF-8 -t UTF-16LE "${reg_utf8}"; } > "${reg_utf16}"

# ---- 匯入（regedit /S：無對話框）----------------------------------------------
log "設定 prefix「${PREFIX_NAME}」的中文字型對應（${#REPLACE_FONTS[@]} 個替換、${#LINK_FONTS[@]} 個連結 → ${CJK_FACE}）"
WSM_PREFIX="${PREFIX_NAME}" WINEDEBUG=-all "${ROOT}/bin/wsm-wine" regedit /S "Z:${reg_utf16//\//\\}" > /dev/null 2>&1 &
pid=$! waited=0
while kill -0 "${pid}" 2>/dev/null; do
  (( waited >= TIMEOUT )) && { kill -TERM "${pid}" 2>/dev/null || true; die "regedit 逾時"; }
  sleep 1; waited=$((waited + 1))
done
wait "${pid}" || die "regedit 匯入失敗"
ok "字型設定已匯入"

# ---- 驗證（tests/apps/fontcheck.c 已編譯時才執行）------------------------------
check="${ROOT}/tests/apps/build/fontcheck.exe"
if [[ -f "${check}" ]]; then
  if WSM_PREFIX="${PREFIX_NAME}" WINEDEBUG=-all "${ROOT}/bin/wsm-wine" "${check}" 2>/dev/null | tr -d '\r' | grep -q 'cjk=FAIL'; then
    die "仍有字型缺中文字，請執行 tests/apps/run-fontcheck.sh ${PREFIX_NAME} 查看明細"
  fi
  ok "中文字型檢查通過"
fi
