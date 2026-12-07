#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# vm-win11.sh — Phase 0 PoC：以 QEMU + HVF + swtpm + OVMF 執行 Windows 11 x64
#
# 用法：
#   scripts/vm-win11.sh create --iso <Windows 11 ISO 路徑>   # 建立 VM（磁碟、UEFI 變數）
#   scripts/vm-win11.sh start                                # 啟動（前景執行，關閉視窗即停止）
#   scripts/vm-win11.sh status                               # 顯示 VM 檔案與執行狀態
#
# 環境變數（皆有白名單／範圍驗證）：
#   WSM_HOME        根目錄（預設 ~/.wsm）
#   WSM_VM_NAME     VM 名稱（預設 win11；[A-Za-z0-9_-]{1,32}）
#   WSM_VM_CPUS     vCPU 數（預設 4；1..host 邏輯核心數）
#   WSM_VM_MEM_MIB  記憶體 MiB（預設 6144；4096..host 記憶體的 75%）
#   WSM_VM_DISK_GIB 系統碟大小 GiB（預設 80；64..512，僅 create 使用）
#   WSM_VM_DISPLAY  cocoa（預設，開視窗）或 none（無畫面）
#   WSM_VM_TPM      off（預設）或 on；Intel + HVF 下 on 會卡在 OVMF（TPM PPI），見下方說明
#
# PoC 的裝置選擇（不需要額外驅動光碟即可安裝）：
#   - 磁碟：q35 內建 AHCI（SATA）     → Windows 內建驅動；Phase 1 改 virtio-blk + virtio-win
#   - 網路：e1000e + user-mode NAT    → Windows 內建驅動；不需要 root 或 vmnet entitlement
#   - 顯示：std VGA + Cocoa 視窗      → Windows 基本顯示驅動（無 3D）
#   - TPM ：預設不掛載（HVF 下 OVMF 卡在 TPM PPI）；以 LabConfig 略過 Win11 檢查。
#           WSM_VM_TPM=on 時使用 swtpm（TPM 2.0, TIS）
#   - 韌體：OVMF（UEFI，未啟用 Secure Boot；Win11 只要求 UEFI + TPM 2.0，待實測確認）
#
# 本腳本不使用 sudo；所有檔案位於 ${WSM_HOME}/vms/<名稱>/。
# =============================================================================
set -euo pipefail

# ---- 設定與驗證 -------------------------------------------------------------
readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly VM_NAME="${WSM_VM_NAME:-win11}"
readonly VM_CPUS="${WSM_VM_CPUS:-4}"
readonly VM_MEM_MIB="${WSM_VM_MEM_MIB:-6144}"
readonly VM_DISK_GIB="${WSM_VM_DISK_GIB:-80}"
readonly VM_DISPLAY="${WSM_VM_DISPLAY:-cocoa}"
# TPM 預設關閉：QEMU 11 + HVF（x86）下 OVMF 存取 TPM PPI（0xFED45000，0x400 bytes，
# 非頁對齊）會卡住，無法開機。關閉時以 answer.iso 的 LabConfig 略過 Win11 TPM 檢查。
readonly VM_TPM="${WSM_VM_TPM:-off}"
readonly PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly VM_DIR="${WSM_HOME}/vms/${VM_NAME}"
readonly DISK="${VM_DIR}/disk.qcow2"
readonly VARS="${VM_DIR}/OVMF_VARS.fd"
readonly ISO_LINK="${VM_DIR}/install.iso"
readonly ANSWER_ISO="${VM_DIR}/answer.iso"                # LabConfig 應答光碟（WSM_VM_TPM=off 時使用）     # 指向使用者 ISO 的符號連結（不複製 9 GB 檔案）
readonly TPM_DIR="${VM_DIR}/tpm"
readonly TPM_SOCK="${TPM_DIR}/swtpm.sock"
readonly MONITOR_SOCK="${VM_DIR}/monitor.sock"
readonly PID_FILE="${VM_DIR}/qemu.pid"
readonly TIMEOUT_QUICK=60

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

validate_config() {
  [[ "${VM_NAME}" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "WSM_VM_NAME 不合法：${VM_NAME}"
  [[ "${VM_TPM}" == "on" || "${VM_TPM}" == "off" ]] || die "WSM_VM_TPM 必須是 on 或 off"
  [[ "${VM_CPUS}" =~ ^[0-9]+$ && "${VM_MEM_MIB}" =~ ^[0-9]+$ && "${VM_DISK_GIB}" =~ ^[0-9]+$ ]] \
    || die "CPU／記憶體／磁碟設定必須是正整數"

  local host_cpus host_mem_mib
  host_cpus="$(sysctl -n hw.logicalcpu)"
  host_mem_mib=$(( $(sysctl -n hw.memsize) / 1024 / 1024 ))
  (( VM_CPUS >= 1 && VM_CPUS <= host_cpus )) || die "WSM_VM_CPUS 需介於 1..${host_cpus}"
  (( VM_MEM_MIB >= 4096 )) || die "Windows 11 至少需要 4096 MiB 記憶體"
  (( VM_MEM_MIB <= host_mem_mib * 3 / 4 )) || die "WSM_VM_MEM_MIB 不可超過主機記憶體的 75%（$(( host_mem_mib * 3 / 4 )) MiB）"
  (( VM_DISK_GIB >= 64 && VM_DISK_GIB <= 512 )) || die "WSM_VM_DISK_GIB 需介於 64..512（Win11 至少 64 GB）"
}

# QEMU 韌體目錄（Homebrew qemu 內附 edk2）
firmware_dir() { printf '%s/share/qemu' "$(brew --prefix qemu)"; }

# ---- create -----------------------------------------------------------------
cmd_create() {
  local iso=""
  while (( $# > 0 )); do
    case "$1" in
      --iso) iso="${2:-}"; shift 2 ;;
      *) die "未知參數：$1" ;;
    esac
  done
  [[ -n "${iso}" ]] || die "用法：vm-win11.sh create --iso <路徑>"

  # ISO 驗證：必須是可讀的一般檔案、副檔名 .iso、內容為可開機的 ISO 9660／UDF
  [[ -f "${iso}" && -r "${iso}" ]] || die "ISO 不存在或無法讀取：${iso}"
  [[ "${iso}" == *.iso || "${iso}" == *.ISO ]] || die "檔案副檔名必須是 .iso"
  file -b "${iso}" | grep -qiE 'ISO 9660|UDF' || die "不是 ISO 9660／UDF 映像：${iso}"
  iso="$(cd "$(dirname "${iso}")" && pwd)/$(basename "${iso}")"   # 轉為絕對路徑
  ok "ISO：${iso}（$(( $(stat -f %z "${iso}") / 1024 / 1024 )) MiB）"

  [[ ! -e "${DISK}" ]] || die "VM 已存在：${VM_DIR}（如需重建，請先手動移除該目錄）"

  # 磁碟空間：qcow2 為 thin provisioning，但安裝完成約需 25–30 GB
  local free_gib
  free_gib=$(( $(df -k "${HOME}" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
  (( free_gib >= 40 )) || die "剩餘空間 ${free_gib} GiB，至少需要 40 GiB"
  (( free_gib >= VM_DISK_GIB )) || warn "剩餘空間 ${free_gib} GiB 小於磁碟上限 ${VM_DISK_GIB} GiB（thin provisioning，寫滿前不會出錯）"

  mkdir -p "${VM_DIR}" "${TPM_DIR}"
  chmod 700 "${VM_DIR}" "${TPM_DIR}"   # TPM 狀態含金鑰材料，限擁有者存取

  log "建立 ${VM_DISK_GIB} GiB qcow2 系統碟"
  qemu-img create -q -f qcow2 -o lazy_refcounts=on "${DISK}" "${VM_DISK_GIB}G"

  # UEFI 變數範本：x86_64 沿用 edk2-i386-vars.fd（與 QEMU firmware descriptor 一致）
  cp -- "$(firmware_dir)/edk2-i386-vars.fd" "${VARS}"
  ln -sfn -- "${iso}" "${ISO_LINK}"
  ok "VM 已建立：${VM_DIR}"
  log "下一步：scripts/vm-win11.sh start"
}

# ---- swtpm ------------------------------------------------------------------
SWTPM_PID=""
start_swtpm() {
  rm -f -- "${TPM_SOCK}"
  # --terminate：QEMU 斷線後 swtpm 自動結束，避免殘留程序
  swtpm socket --tpm2 \
    --tpmstate dir="${TPM_DIR}" \
    --ctrl type=unixio,path="${TPM_SOCK}" \
    --log file="${TPM_DIR}/swtpm.log",level=1 \
    --terminate &
  SWTPM_PID=$!

  # 等待 socket 出現（最多 10 秒）
  local i
  for (( i = 0; i < 100; i++ )); do
    [[ -S "${TPM_SOCK}" ]] && { ok "swtpm 已啟動（pid ${SWTPM_PID}）"; return 0; }
    kill -0 "${SWTPM_PID}" 2>/dev/null || die "swtpm 啟動失敗，見 ${TPM_DIR}/swtpm.log"
    sleep 0.1
  done
  die "等待 swtpm socket 逾時"
}

cleanup() {
  # QEMU 結束後清理：swtpm 通常已因 --terminate 自行結束，這裡作為保險
  if [[ -n "${SWTPM_PID}" ]] && kill -0 "${SWTPM_PID}" 2>/dev/null; then
    kill -TERM "${SWTPM_PID}" 2>/dev/null || true
  fi
  rm -f -- "${TPM_SOCK}" "${MONITOR_SOCK}" "${PID_FILE}"
}

# ---- 應答光碟 ---------------------------------------------------------------
# 以 vm/autounattend-bypass.xml 產生 answer.iso（ISO9660 + Joliet）；
# Windows 安裝程式會在所有可移除媒體根目錄搜尋 autounattend.xml。
build_answer_iso() {
  local src="${PROJECT_ROOT}/vm/autounattend-bypass.xml"
  [[ -f "${src}" ]] || die "找不到 ${src}"
  # 來源未變更就沿用既有 ISO
  [[ -f "${ANSWER_ISO}" && "${ANSWER_ISO}" -nt "${src}" ]] && return 0
  local stage
  stage="$(mktemp -d -t wsm-answer)"
  cp -- "${src}" "${stage}/autounattend.xml"
  rm -f -- "${ANSWER_ISO}"
  hdiutil makehybrid -quiet -iso -joliet -default-volume-name WSM_ANSWER -o "${ANSWER_ISO}" "${stage}" \
    || { rm -rf -- "${stage}"; die "建立應答光碟失敗"; }
  rm -rf -- "${stage}"
}

# ---- 首次安裝輔助 -----------------------------------------------------------
# 系統碟實際佔用 < 1 GiB 視為尚未安裝（qcow2 thin provisioning）
disk_is_blank() {
  local used
  used="$(qemu-img info -U --output=json "${DISK}" 2>/dev/null | sed -n -E 's/.*"actual-size": ([0-9]+).*/\1/p' | head -n 1)"
  [[ -n "${used}" ]] && (( used < 1073741824 ))
}

# 經 QEMU monitor 在開機後第 2～15 秒間每 0.5 秒送出 Enter。
# 時間窗刻意很短：Windows 安裝程式的第一個畫面（語言選擇）約在 30 秒後才出現，
# 不會被誤觸。
auto_press_boot_key() {
  local qemu_pid="$1" i
  sleep 2
  for (( i = 0; i < 26; i++ )); do
    kill -0 "${qemu_pid}" 2>/dev/null || return 0
    if [[ -S "${MONITOR_SOCK}" ]]; then
      printf 'sendkey ret\n' | nc -U -w 1 "${MONITOR_SOCK}" >/dev/null 2>&1 || true
    fi
    sleep 0.5
  done
  log "已自動通過開機光碟的按鍵提示"
}

# ---- start ------------------------------------------------------------------
cmd_start() {
  [[ -f "${DISK}" && -f "${VARS}" ]] || die "VM 不存在，請先執行 create"
  if [[ -f "${PID_FILE}" ]] && kill -0 "$(cat "${PID_FILE}")" 2>/dev/null; then
    die "VM 已在執行中（pid $(cat "${PID_FILE}")）"
  fi
  [[ "$(sysctl -n kern.hv_support)" == "1" ]] || die "主機不支援 Hypervisor.framework"

  local fw
  fw="$(firmware_dir)"

  trap cleanup EXIT INT TERM
  local tpm_args=()
  if [[ "${VM_TPM}" == "on" ]]; then
    warn "WSM_VM_TPM=on：在 Intel + HVF 下 OVMF 可能卡在 TPM PPI（黑畫面、無磁碟讀取）"
    start_swtpm
    tpm_args=(
      -chardev "socket,id=chrtpm,path=${TPM_SOCK}"
      -tpmdev emulator,id=tpm0,chardev=chrtpm
      -device tpm-tis,tpmdev=tpm0
    )
  fi

  # 顯示模式：cocoa（預設，視窗）或 none（無畫面，供自動化驗證／headless）
  local display_args
  case "${VM_DISPLAY}" in
    cocoa) display_args=(-display cocoa,show-cursor=on) ;;
    none)  display_args=(-display none) ;;
    *) die "WSM_VM_DISPLAY 不合法：${VM_DISPLAY}（可用：cocoa / none）" ;;
  esac

  # QEMU 參數以陣列組成，不經 shell 字串拼接
  local args=(
    # 注意：-name 的 process= 子選項依賴 Linux prctl，macOS 不支援，故不使用
    -name "${VM_NAME}"
    -machine q35,accel=hvf
    -cpu host
    -smp "${VM_CPUS}"
    -m "${VM_MEM_MIB}"
    # UEFI：唯讀 code + 每台 VM 獨立的可寫 vars
    -drive "if=pflash,format=raw,readonly=on,file=${fw}/edk2-x86_64-code.fd"
    -drive "if=pflash,format=raw,file=${VARS}"
    # TPM 2.0（WSM_VM_TPM=on 時才有）
    ${tpm_args[@]+"${tpm_args[@]}"}
    # 系統碟：q35 內建 AHCI（ide.0）
    -drive "id=disk0,if=none,format=qcow2,file=${DISK},discard=unmap,cache=writeback"
    -device ide-hd,drive=disk0,bus=ide.0,bootindex=1
    # 網路：user-mode NAT，Windows 內建 e1000e 驅動
    -netdev user,id=net0
    -device e1000e,netdev=net0
    # 輸入：USB tablet 提供絕對座標，滑鼠不需要被「抓住」
    -device qemu-xhci,id=xhci
    -device usb-tablet,bus=xhci.0
    -device usb-kbd,bus=xhci.0
    # 顯示
    -vga std
    "${display_args[@]}"
    -rtc base=localtime,clock=host
    # 管理介面：QMP/HMP 監控 socket（之後的 control plane 用）
    -monitor "unix:${MONITOR_SOCK},server,nowait"
    -pidfile "${PID_FILE}"
  )

  # 安裝光碟仍存在時掛上（安裝完成後可刪除 install.iso 連結即不再掛載）
  if [[ -e "${ISO_LINK}" ]]; then
    args+=(
      -drive "id=cd0,if=none,media=cdrom,readonly=on,file=${ISO_LINK}"
      -device ide-cd,drive=cd0,bus=ide.1,bootindex=0
    )
    log "已掛載安裝光碟"
    # 無 TPM 時附掛應答光碟，讓 Windows 安裝程式略過 TPM／Secure Boot 檢查
    if [[ "${VM_TPM}" == "off" ]]; then
      build_answer_iso
      args+=(
        -drive "id=cd1,if=none,media=cdrom,readonly=on,file=${ANSWER_ISO}"
        -device ide-cd,drive=cd1,bus=ide.2
      )
      log "已掛載應答光碟（LabConfig：BypassTPMCheck、BypassSecureBootCheck）"
    fi
  fi

  log "啟動 QEMU（${VM_CPUS} vCPU、${VM_MEM_MIB} MiB、HVF）；關閉視窗即停止 VM"
  local rc=0
  qemu-system-x86_64 "${args[@]}" &
  local qemu_pid=$!

  # 首次安裝（光碟已掛載且系統碟幾乎為空）時，自動通過 Windows 開機光碟的
  # "Press any key to boot from CD or DVD"（僅等待約 5 秒）提示。
  if [[ -e "${ISO_LINK}" ]] && disk_is_blank; then
    auto_press_boot_key "${qemu_pid}" &
  fi

  wait "${qemu_pid}" || rc=$?
  (( rc == 0 )) && ok "VM 已停止" || warn "QEMU 結束碼 ${rc}"
  return "${rc}"
}

# ---- status -----------------------------------------------------------------
cmd_status() {
  [[ -d "${VM_DIR}" ]] || { echo "VM ${VM_NAME} 不存在"; return 0; }
  printf 'VM：%s\n目錄：%s\n' "${VM_NAME}" "${VM_DIR}"
  [[ -f "${DISK}" ]] && printf '磁碟：%s\n' "$(qemu-img info -U --output=human "${DISK}" 2>/dev/null | grep -E '^(virtual size|disk size)' | tr '\n' ' ')"
  [[ -L "${ISO_LINK}" ]] && printf '安裝光碟：%s\n' "$(readlink "${ISO_LINK}")"
  if [[ -f "${PID_FILE}" ]] && kill -0 "$(cat "${PID_FILE}")" 2>/dev/null; then
    printf '狀態：執行中（pid %s）\n' "$(cat "${PID_FILE}")"
  else
    printf '狀態：已停止\n'
  fi
}

main() {
  validate_config
  local cmd="${1:-}"; shift || true
  case "${cmd}" in
    create) cmd_create "$@" ;;
    start)  cmd_start ;;
    status) cmd_status ;;
    -h|--help|"") sed -n '2,27p' "$0" ;;
    *) die "未知指令：${cmd}（可用：create / start / status）" ;;
  esac
}

main "$@"
