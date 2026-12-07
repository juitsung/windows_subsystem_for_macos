#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# install-deps.sh — 安裝並驗證 windowsSubsystemMacOS 的 Host 端依賴
#
# 用法：
#   scripts/install-deps.sh           # 安裝缺少的套件後執行驗證
#   scripts/install-deps.sh --check   # 只做驗證，不安裝任何東西（適合 CI）
#
# 設計原則：
#   - 冪等（idempotent）：重複執行不會重灌或升級已安裝的套件。
#   - 不需要 sudo：所有套件都透過 Homebrew 安裝在使用者可寫入的 prefix。
#   - 所有外部指令都包上 timeout，避免網路卡住時無限等待。
#   - 不使用 eval / 字串拼接執行指令，參數一律以陣列傳遞。
#
# 注意：macOS 內建 bash 為 3.2，本腳本刻意避免 bash 4+ 語法（如 mapfile、關聯陣列）。
# =============================================================================
set -euo pipefail

# ---- 常數設定 ---------------------------------------------------------------
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly BREWFILE="${PROJECT_ROOT}/Brewfile"

# 各類外部指令的逾時秒數
readonly TIMEOUT_INSTALL="${WSM_INSTALL_TIMEOUT:-7200}"  # Tier 3 平台需原始碼編譯，預設 2 小時
readonly TIMEOUT_QUICK=60       # 版本查詢等短指令

# Windows 11 的最低硬體需求（用於 Host 規格檢查）
readonly MIN_RAM_GIB=8          # Host 至少要留得出 4 GiB 給 Guest
readonly MIN_FREE_DISK_GIB=80   # Win11 系統碟 64 GiB + 映像檔 + 緩衝

# ---- 輸出工具 ---------------------------------------------------------------
log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# ---- run_with_timeout <秒數> <指令> [參數...] --------------------------------
# macOS 沒有內建 GNU timeout，這裡用背景 watchdog 實作。
# 逾時會送 SIGTERM 並回傳 124（與 GNU timeout 慣例一致）。
run_with_timeout() {
  local secs="$1"; shift
  "$@" &
  local cmd_pid=$!

  # watchdog：時間到就終止目標程序，並留下標記檔讓呼叫端判斷是否為逾時
  local marker
  marker="$(mktemp -t wsm-timeout)"
  rm -f "${marker}"
  (
    sleep "${secs}"
    if kill -0 "${cmd_pid}" 2>/dev/null; then
      touch "${marker}"
      kill -TERM "${cmd_pid}" 2>/dev/null || true
    fi
  ) 2>/dev/null &   # 靜音：watchdog 被清除時 bash 會印出 "Terminated" 訊息
  local watchdog_pid=$!

  local rc=0
  wait "${cmd_pid}" || rc=$?

  # 清除 watchdog 與其子程序 sleep，避免留下孤兒程序
  pkill -P "${watchdog_pid}" 2>/dev/null || true
  kill "${watchdog_pid}" 2>/dev/null || true
  wait "${watchdog_pid}" 2>/dev/null || true

  if [[ -e "${marker}" ]]; then
    rm -f "${marker}"
    return 124
  fi
  return "${rc}"
}

# ---- 1. Host 平台檢查 -------------------------------------------------------
check_host() {
  log "檢查 Host 平台"

  [[ "$(uname -s)" == "Darwin" ]] || die "只支援 macOS"
  ok "macOS $(sw_vers -productVersion) / $(uname -m)"

  # Hypervisor.framework 可用性（kern.hv_support=1 才能使用 -accel hvf）
  local hv
  hv="$(sysctl -n kern.hv_support 2>/dev/null || echo 0)"
  [[ "${hv}" == "1" ]] || die "此主機不支援 Hypervisor.framework（kern.hv_support=${hv}）"
  ok "Hypervisor.framework 可用"

  # 記憶體
  local ram_gib
  ram_gib=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
  if (( ram_gib < MIN_RAM_GIB )); then
    die "記憶體 ${ram_gib} GiB，低於最低需求 ${MIN_RAM_GIB} GiB"
  fi
  ok "記憶體 ${ram_gib} GiB"

  # 專案所在磁碟的剩餘空間（df -k 第 4 欄為可用 KiB）
  local free_gib
  free_gib=$(( $(df -k "${PROJECT_ROOT}" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
  if (( free_gib < MIN_FREE_DISK_GIB )); then
    warn "剩餘空間 ${free_gib} GiB，建議至少 ${MIN_FREE_DISK_GIB} GiB"
  else
    ok "剩餘磁碟空間 ${free_gib} GiB"
  fi

  # Intel 平台提醒：macOS 26 為最後支援 Intel 的版本
  if [[ "$(uname -m)" == "x86_64" ]]; then
    warn "Intel Mac：macOS 26 為最後支援 Intel 的 macOS，長期需規劃 Apple Silicon backend"
  fi
}

# ---- 2. Homebrew 檢查 -------------------------------------------------------
check_brew() {
  command -v brew >/dev/null 2>&1 || die "找不到 Homebrew，請先依 https://brew.sh 安裝"
  ok "Homebrew：$(brew --version | head -n 1)"
}

# ---- 3. 安裝 Brewfile 中的套件 ---------------------------------------------
install_packages() {
  [[ -f "${BREWFILE}" ]] || die "找不到 ${BREWFILE}"

  # 先用 check 判斷是否已全數安裝
  if run_with_timeout "${TIMEOUT_QUICK}" brew bundle check --file="${BREWFILE}" >/dev/null 2>&1; then
    ok "Brewfile 套件皆已安裝"
    return 0
  fi

  # 重要：不使用 `brew bundle install`，因為它預設會「升級」Brewfile 中
  # 已安裝但過期的套件（以及其相依套件）。在 Homebrew Tier 3 平台
  # （例如 Intel + macOS 26）沒有預編譯 bottle，升級會變成長時間的原始碼編譯，
  # 並連帶更新其他軟體共用的函式庫。這裡只安裝「缺少的」套件。
  load_brewfile_formulae
  local missing=()
  local formula
  for formula in "${BREWFILE_FORMULAE[@]}"; do
    if brew list --versions "${formula}" >/dev/null 2>&1; then
      ok "${formula} 已安裝（$(brew list --versions "${formula}")），不升級"
    else
      missing+=("${formula}")
    fi
  done

  if (( ${#missing[@]} == 0 )); then
    ok "沒有缺少的套件"
    return 0
  fi

  log "安裝缺少的套件：${missing[*]}（逾時 ${TIMEOUT_INSTALL}s）"
  # HOMEBREW_NO_AUTO_UPDATE：避免安裝時順便更新 Homebrew 本身與 formula 定義
  # HOMEBREW_NO_INSTALL_UPGRADE：指定的 formula 若已安裝則不升級
  local rc=0
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 \
    run_with_timeout "${TIMEOUT_INSTALL}" brew install "${missing[@]}" || rc=$?
  case "${rc}" in
    0)   ok "套件安裝完成" ;;
    124) die "brew install 逾時（>${TIMEOUT_INSTALL}s）；Tier 3 平台需原始碼編譯，可用 WSM_INSTALL_TIMEOUT 加大" ;;
    *)   die "brew install 失敗（exit ${rc}）" ;;
  esac
}

# ---- load_brewfile_formulae ------------------------------------------------
# 從 Brewfile 擷取 `brew "<name>"` 行的套件名稱，寫入全域陣列 BREWFILE_FORMULAE，
# 並以白名單驗證格式，避免 Brewfile 被竄改時把奇怪字串傳給 brew。
# 注意：刻意在目前 shell 執行（不用 pipe / 指令替換），確保 die 能中止整個腳本。
BREWFILE_FORMULAE=()
load_brewfile_formulae() {
  local name
  while read -r name; do
    [[ -n "${name}" ]] || continue
    [[ "${name}" =~ ^[a-z0-9][a-z0-9@._+-]*$ ]] || die "Brewfile 含不合法的套件名稱：${name}"
    BREWFILE_FORMULAE+=("${name}")
  done < <(sed -n -E 's/^[[:space:]]*brew[[:space:]]+"([^"]+)".*/\1/p' "${BREWFILE}")
  (( ${#BREWFILE_FORMULAE[@]} > 0 )) || die "Brewfile 中沒有任何套件"
}

# ---- 4. 安裝後驗證 ----------------------------------------------------------
verify() {
  log "驗證元件"

  # 4.1 執行檔存在且可回報版本
  local bin
  for bin in qemu-system-x86_64 qemu-img swtpm swtpm_setup; do
    command -v "${bin}" >/dev/null 2>&1 || die "找不到 ${bin}"
  done
  ok "$(run_with_timeout "${TIMEOUT_QUICK}" qemu-system-x86_64 --version | head -n 1)"
  ok "$(run_with_timeout "${TIMEOUT_QUICK}" swtpm --version | head -n 1)"

  # 4.2 QEMU 必須編譯了 HVF 加速器
  if run_with_timeout "${TIMEOUT_QUICK}" qemu-system-x86_64 -accel help | grep -qx 'hvf'; then
    ok "QEMU 支援 hvf 加速器"
  else
    die "QEMU 未支援 hvf 加速器"
  fi

  # 4.3 UEFI 韌體：Win11 需要 Secure Boot 版本的 OVMF
  #     x86_64 的 VARS 範本沿用 edk2-i386-vars.fd（QEMU 上游的慣例）
  local fw_dir
  fw_dir="$(brew --prefix qemu)/share/qemu"
  local fw
  for fw in edk2-x86_64-code.fd edk2-x86_64-secure-code.fd edk2-i386-vars.fd; do
    [[ -f "${fw_dir}/${fw}" ]] || die "缺少 UEFI 韌體 ${fw_dir}/${fw}"
  done
  ok "UEFI 韌體（含 Secure Boot 版本）位於 ${fw_dir}"

  # 4.4 swtpm 是否支援 TPM 2.0
  if run_with_timeout "${TIMEOUT_QUICK}" swtpm socket --tpm2 --print-capabilities 2>/dev/null \
      | grep -q 'tpm-2.0'; then
    ok "swtpm 支援 TPM 2.0"
  else
    die "swtpm 不支援 TPM 2.0"
  fi

  # 4.5 Game Runtime 建置工具鏈：clang 必須能產出 Windows PE，lld-link 必須存在
  local llvm_clang lld_link
  llvm_clang="$(brew --prefix llvm)/bin/clang"
  lld_link="$(brew --prefix lld)/bin/lld-link"
  [[ -x "${lld_link}" ]] || die "找不到 ${lld_link}"
  if printf 'int main(void){return 0;}\n' \
      | run_with_timeout "${TIMEOUT_QUICK}" "${llvm_clang}" -target x86_64-windows -x c -c -o /dev/null - 2>/dev/null; then
    ok "LLVM clang + lld 可交叉編譯 Windows PE"
  else
    die "LLVM clang 無法以 x86_64-windows 為目標編譯"
  fi

  # 4.6 Vulkan → Metal：MoltenVK 與 Vulkan loader 的動態函式庫
  local lib
  for lib in "$(brew --prefix molten-vk)/lib/libMoltenVK.dylib" \
             "$(brew --prefix vulkan-loader)/lib/libvulkan.1.dylib"; do
    [[ -f "${lib}" ]] || die "缺少 ${lib}"
  done
  ok "MoltenVK 與 Vulkan loader 已就緒"
}

# ---- 主流程 -----------------------------------------------------------------
main() {
  local mode="install"
  case "${1:-}" in
    "")       ;;
    --check)  mode="check" ;;
    -h|--help)
      sed -n '2,16p' "$0"; exit 0 ;;
    *)        die "未知參數：$1（可用：--check）" ;;
  esac

  check_host
  check_brew
  if [[ "${mode}" == "install" ]]; then
    install_packages
  fi
  verify
  ok "所有依賴檢查通過"
}

main "$@"
