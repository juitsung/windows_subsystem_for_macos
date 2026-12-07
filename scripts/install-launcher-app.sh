#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# install-launcher-app.sh — 產生「WSM Launcher.app」，讓 Finder 能雙擊開啟 .exe / .msi
#
# 用法：
#   scripts/install-launcher-app.sh               # 安裝到 ~/Applications/WSM Launcher.app
#   scripts/install-launcher-app.sh --uninstall   # 移除
#
# 原理：
#   - Finder 開啟文件時送出 Apple Event（odoc），不是命令列參數；shell script 做成的
#     .app 收不到。因此以 macOS 內建的 osacompile 編譯 AppleScript applet，由 on open
#     處理常式接收檔案，再交給 bin/wsm-open（不新增任何外部依賴）。
#   - 檔案路徑以 AppleScript 的 quoted form 傳給 shell，避免空白或特殊字元造成指令注入。
#   - Info.plist 宣告可開啟 com.microsoft.windows-executable（.exe）與
#     com.microsoft.windows-installer（.msi）。
#
# 設為預設開啟方式（一次性，由使用者操作）：
#   Finder 選一個 .exe →「取得資訊」→「打開檔案的應用程式」選 WSM Launcher →「全部更改…」
# =============================================================================
set -euo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly APP="${HOME}/Applications/WSM Launcher.app"
readonly BUNDLE_ID="org.wsm.launcher"
readonly LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

ok()  { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# 只允許刪除這個固定路徑（避免變數錯誤造成誤刪）
remove_app() {
  [[ "${APP}" == "${HOME}/Applications/WSM Launcher.app" ]] || die "拒絕刪除：${APP}"
  if [[ -d "${APP}" ]]; then
    "${LSREGISTER}" -u "${APP}" 2>/dev/null || true
    rm -rf -- "${APP}"
  fi
}

if [[ "${1:-}" == "--uninstall" ]]; then
  remove_app
  ok "已移除 ${APP}"
  exit 0
fi
[[ -z "${1:-}" ]] || die "未知參數：$1（可用：--uninstall）"
[[ -x "${ROOT}/bin/wsm-open" ]] || die "找不到 ${ROOT}/bin/wsm-open"
# repo 路徑會寫進 AppleScript 字串；擋掉會破壞字串的字元
[[ "${ROOT}" != *'"'* && "${ROOT}" != *'\'* ]] || die "專案路徑含有不支援的字元：${ROOT}"

src="$(mktemp -t wsm-launcher).applescript"
trap 'rm -f -- "${src}"' EXIT
cat > "${src}" <<APPLESCRIPT
-- WSM Launcher：把 Finder 開啟的 .exe / .msi 交給 bin/wsm-open（背景執行，不阻塞 Finder）
property wsmOpen : "${ROOT}/bin/wsm-open"

on open theItems
	repeat with anItem in theItems
		set p to POSIX path of anItem
		-- quoted form：路徑含空白或特殊字元也安全；輸出已由 wsm-open 寫入 log
		do shell script quoted form of wsmOpen & " " & quoted form of p & " > /dev/null 2>&1 &"
	end repeat
end open

on run
	display dialog "WSM Launcher：請在 Finder 用「打開檔案的應用程式」選擇本程式來開啟 Windows 的 .exe 或 .msi。" & return & return & "記錄檔：~/.wsm/logs/wsm-open.log" buttons {"好"} default button 1 with title "WSM Launcher"
end run
APPLESCRIPT

mkdir -p "${HOME}/Applications"
remove_app
osacompile -o "${APP}" "${src}" || die "osacompile 失敗"

# ---- 修改 Info.plist：bundle id 與可開啟的檔案類型 ------------------------------
plist="${APP}/Contents/Info.plist"
pb=/usr/libexec/PlistBuddy
"${pb}" -c "Set :CFBundleIdentifier ${BUNDLE_ID}" "${plist}" 2>/dev/null \
  || "${pb}" -c "Add :CFBundleIdentifier string ${BUNDLE_ID}" "${plist}"
"${pb}" -c "Add :CFBundleName string 'WSM Launcher'" "${plist}" 2>/dev/null || true
"${pb}" -c "Delete :CFBundleDocumentTypes" "${plist}" 2>/dev/null || true
"${pb}" -c "Add :CFBundleDocumentTypes array" "${plist}"
"${pb}" -c "Add :CFBundleDocumentTypes:0 dict" "${plist}"
"${pb}" -c "Add :CFBundleDocumentTypes:0:CFBundleTypeName string 'Windows Program'" "${plist}"
"${pb}" -c "Add :CFBundleDocumentTypes:0:CFBundleTypeRole string Viewer" "${plist}"
"${pb}" -c "Add :CFBundleDocumentTypes:0:LSHandlerRank string Alternate" "${plist}"
"${pb}" -c "Add :CFBundleDocumentTypes:0:LSItemContentTypes array" "${plist}"
"${pb}" -c "Add :CFBundleDocumentTypes:0:LSItemContentTypes:0 string com.microsoft.windows-executable" "${plist}"
"${pb}" -c "Add :CFBundleDocumentTypes:0:LSItemContentTypes:1 string com.microsoft.windows-installer" "${plist}"

# 修改 Info.plist 後重新做 ad-hoc 簽章（否則 macOS 會因簽章不符拒絕執行）
codesign --force --sign - "${APP}" 2>/dev/null || die "codesign 失敗"
"${LSREGISTER}" -f "${APP}"
ok "已安裝 ${APP}"
printf '設為預設：在 Finder 選一個 .exe →「取得資訊」→「打開檔案的應用程式」選 WSM Launcher →「全部更改…」\n'
