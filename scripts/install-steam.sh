#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# install-steam.sh — 在 WSM Game Runtime（Wine + DXMT）安裝 Windows 版 Steam
#
# 用法：
#   scripts/install-steam.sh           # 下載 SteamSetup.exe → 檢查簽署者 → 靜默安裝
#   bin/wsm-steam                       # 啟動（第一次會自我更新約 500 MB）
#
# 環境變數：
#   WSM_STEAM_PREFIX   Wine prefix 名稱（預設 steam）
#   WSM_WINE_VERSION   runtime（預設 11.0-dxmt：D3D11 遊戲需要 DXMT）
#
# 注意：
#   - SteamSetup.exe 由 Valve 隨時更新，無法鎖定 SHA-256；改為檢查 PE 內嵌的
#     Authenticode 憑證鏈中有 "O=Valve Corp."（僅身分檢查，未驗證簽章雜湊，待確認）。
#   - Steam 客戶端由 Valve 授權（Steam 訂戶協議），本專案不散布其檔案，只自動化下載與安裝。
#   - 帳號登入一律由使用者在 Steam 視窗自行操作，腳本不處理任何帳密。
# =============================================================================
set -euo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly PREFIX_NAME="${WSM_STEAM_PREFIX:-steam}"
readonly WINE_VERSION="${WSM_WINE_VERSION:-11.0-dxmt}"
readonly CACHE_DIR="${WSM_HOME}/cache/steam"
readonly SETUP="${CACHE_DIR}/SteamSetup.exe"
readonly SETUP_URL="https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe"
readonly STEAM_EXE_UNIX="${WSM_HOME}/prefixes/${PREFIX_NAME}/drive_c/Program Files (x86)/Steam/Steam.exe"
readonly INSTALL_TIMEOUT=300

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

[[ "${PREFIX_NAME}" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "WSM_STEAM_PREFIX 不合法：${PREFIX_NAME}"
[[ -x "${WSM_HOME}/runtimes/wine-${WINE_VERSION}/bin/wine" ]] \
  || die "找不到 runtime wine-${WINE_VERSION}（先執行 scripts/build-wine.sh 與 scripts/install-dxmt.sh）"

# ---- 1. 下載（每次重新下載，取得 Valve 目前版本）-----------------------------
mkdir -p "${CACHE_DIR}"
log "下載 ${SETUP_URL}"
curl -fsSL --max-time 120 --retry 2 -o "${SETUP}.part" "${SETUP_URL}" || die "下載失敗"
mv -f "${SETUP}.part" "${SETUP}"
file -b "${SETUP}" | grep -q '^PE32' || die "下載的檔案不是 Windows 執行檔"

# ---- 2. 檢查 Authenticode 簽署者（解析 PE 的 Security Directory，交給 openssl）----
# 只確認憑證鏈含 Valve 的程式碼簽章憑證；不驗證簽章與檔案雜湊是否相符（待確認）。
signer="$(python3 -I - "${SETUP}" <<'PY' | openssl pkcs7 -inform DER -print_certs -noout 2>/dev/null | grep 'subject=' || true
import struct, sys
data = open(sys.argv[1], 'rb').read()
pe = struct.unpack_from('<I', data, 0x3c)[0]
magic = struct.unpack_from('<H', data, pe + 24)[0]
# Data Directory 起點：PE32 為 optional header + 96，PE32+ 為 + 112；第 4 項是 Security
dd = pe + 24 + (96 if magic == 0x10b else 112)
off, size = struct.unpack_from('<II', data, dd + 4 * 8)
if off == 0 or size <= 8:
    sys.exit(0)
sys.stdout.buffer.write(data[off + 8:off + size])   # 略過 8 bytes 的 WIN_CERTIFICATE 標頭
PY
)"
grep -q 'O=Valve Corp\.' <<< "${signer}" || die "SteamSetup.exe 的簽署者不是 Valve Corp.，停止安裝"
ok "簽署者：Valve Corp.（sha256 $(shasum -a 256 "${SETUP}" | cut -c1-16)…）"

# ---- 3. 靜默安裝（NSIS /S）---------------------------------------------------
log "安裝到 prefix「${PREFIX_NAME}」（runtime ${WINE_VERSION}）"
WSM_PREFIX="${PREFIX_NAME}" WSM_WINE_VERSION="${WINE_VERSION}" WINEDEBUG=-all \
  "${ROOT}/bin/wsm-wine" "${SETUP}" /S > "${CACHE_DIR}/install.log" 2>&1 &
pid=$! waited=0
while kill -0 "${pid}" 2>/dev/null; do
  (( waited >= INSTALL_TIMEOUT )) && { kill -TERM "${pid}" 2>/dev/null || true; die "安裝逾時（${INSTALL_TIMEOUT}s）"; }
  sleep 1; waited=$((waited + 1))
done
wait "${pid}" || die "安裝程式失敗（log：${CACHE_DIR}/install.log）"
[[ -f "${STEAM_EXE_UNIX}" ]] || die "安裝後找不到 Steam.exe"
ok "Steam 已安裝：${STEAM_EXE_UNIX}"
log "啟動：bin/wsm-steam（第一次會自我更新並重新啟動數次，約 1～3 分鐘）"
