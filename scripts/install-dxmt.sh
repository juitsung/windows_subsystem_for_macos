#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: GPL-2.0-or-later
# install-dxmt.sh — 建立 DXMT（D3D11/D3D10 → Metal）runtime 變體
#
# 用法：
#   scripts/install-dxmt.sh            # 建立 ${WSM_HOME}/runtimes/wine-<基底>-dxmt
#   scripts/install-dxmt.sh --force    # 先移除既有的變體再重建
#   scripts/install-dxmt.sh --from ~/.wsm/build/dxmt-v0.80-stage --force   # 使用原始碼建置成果
#   WSM_WINE_VERSION=11.0-dxmt bin/wsm-wine game.exe
#
# 作法：
#   1. 下載 DXMT 官方預編譯版（builtin 版），以鎖定的 SHA-256 驗證。
#   2. 以 APFS clonefile（cp -c）複製基底 Wine runtime（幾乎不佔額外空間），
#      再以 DXMT 的 d3d11/dxgi/d3d10core/winemetal 取代內建 DLL。
#      基底 runtime 保持不變，作為 wined3d 對照組。
#
# 前置：基底 Wine 必須含 patches/wine/0001-winemac-add-DXMT-macdrv_functions-*.patch
#       （scripts/build-wine.sh 會自動套用）；否則 DXMT 會回報 "Failed to create metal view"。
#
# 授權：DXMT v0.80 為 LGPL-2.1（與本專案 GPL-2.0-or-later 相容）。
# 原始碼建置：scripts/build-dxmt.sh（需 llvm@15、mingw-w64、Xcode Metal Toolchain）。
# =============================================================================
set -euo pipefail

# ---- 版本與完整性 -----------------------------------------------------------
readonly DXMT_VERSION="v0.80"
readonly DXMT_URL="https://github.com/3Shain/dxmt/releases/download/${DXMT_VERSION}/dxmt-${DXMT_VERSION}-builtin.tar.gz"
# 取自 GitHub release asset digest，並於 2026-12-07 下載驗證
readonly DXMT_SHA256="8f260e36b5739e68f3bad613381441385c4dc7b85b78ba8de653d5a6a264529d"

readonly WSM_HOME="${WSM_HOME:-${HOME}/.wsm}"
readonly BASE_VERSION="${WSM_WINE_BASE:-11.0}"
readonly BASE_DIR="${WSM_HOME}/runtimes/wine-${BASE_VERSION}"
readonly TARGET_DIR="${WSM_HOME}/runtimes/wine-${BASE_VERSION}-dxmt"
readonly CACHE_DIR="${WSM_HOME}/cache"
readonly TARBALL="${CACHE_DIR}/dxmt-${DXMT_VERSION}-builtin.tar.gz"
readonly TIMEOUT_DOWNLOAD=600

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# ---- 參數 -------------------------------------------------------------------
FORCE=0
FROM_DIR=""   # 指定時使用本地建置成果（scripts/build-dxmt.sh 的 stage），不下載
while (( $# > 0 )); do
  case "$1" in
    --force) FORCE=1; shift ;;
    --from)  FROM_DIR="${2:-}"; shift 2 ;;
    *) die "未知參數：$1（可用：--force、--from <stage 目錄>）" ;;
  esac
done

[[ "${BASE_VERSION}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "WSM_WINE_BASE 不合法：${BASE_VERSION}"
[[ -x "${BASE_DIR}/bin/wine" ]] || die "找不到基底 runtime ${BASE_DIR}，請先執行 scripts/build-wine.sh"

# ---- 0. 基底 Wine 必須提供 DXMT 相容介面 ---------------------------------------
nm -gU "${BASE_DIR}/lib/wine/x86_64-unix/winemac.so" | awk '{print $NF}' | grep -qx '_macdrv_functions' \
  || die "基底 Wine 的 winemac.so 未匯出 macdrv_functions；請以含 patches/wine 的 scripts/build-wine.sh 重建"
ok "基底 Wine 提供 macdrv_functions"

# ---- 1. 取得 DXMT 檔案：本地 stage 或下載預編譯版 ----------------------------
stage="$(mktemp -d -t wsm-dxmt)"
trap 'rm -rf -- "${stage}"' EXIT
if [[ -n "${FROM_DIR}" ]]; then
  [[ -d "${FROM_DIR}" && -f "${FROM_DIR}/x86_64-unix/winemetal.so" ]] || die "不是有效的 DXMT stage：${FROM_DIR}"
  src="${FROM_DIR}"
  source_desc="local build: ${FROM_DIR}$( [[ -f "${FROM_DIR}/BUILD_INFO" ]] && printf ' (%s)' "$(tr '\n' ';' < "${FROM_DIR}/BUILD_INFO")" )"
  ok "使用本地建置成果：${FROM_DIR}"
else
mkdir -p "${CACHE_DIR}"
if [[ ! -f "${TARBALL}" ]]; then
  log "下載 ${DXMT_URL}"
  # macOS 無 GNU timeout；curl 本身的 --max-time 即為整體逾時
  curl -fL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time "${TIMEOUT_DOWNLOAD}" \
    -sS -o "${TARBALL}.part" "${DXMT_URL}" || die "下載失敗"
  mv -- "${TARBALL}.part" "${TARBALL}"
fi
actual="$(shasum -a 256 "${TARBALL}" | awk '{print $1}')"
if [[ "${actual}" != "${DXMT_SHA256}" ]]; then
  rm -f -- "${TARBALL}"
  die "SHA-256 不符（預期 ${DXMT_SHA256}，實際 ${actual}），已刪除下載檔"
fi
ok "DXMT ${DXMT_VERSION} SHA-256 驗證通過"
tar -xzf "${TARBALL}" -C "${stage}"
src="${stage}/${DXMT_VERSION}"
source_desc="prebuilt: ${DXMT_URL} (sha256 ${DXMT_SHA256})"
fi

# ---- 2. 建立 runtime 變體 ---------------------------------------------------
if [[ -e "${TARGET_DIR}" ]]; then
  if (( FORCE )); then
    # 安全檢查：只刪除 runtimes 目錄下、以 -dxmt 結尾的變體
    case "${TARGET_DIR}" in
      "${WSM_HOME}/runtimes/wine-"*-dxmt) rm -rf -- "${TARGET_DIR}" ;;
      *) die "拒絕刪除：${TARGET_DIR}" ;;
    esac
  else
    die "已存在 ${TARGET_DIR}（使用 --force 重建）"
  fi
fi

log "以 APFS clone 複製基底 runtime"
cp -cR -- "${BASE_DIR}" "${TARGET_DIR}"

[[ -f "${src}/x86_64-unix/winemetal.so" ]] || die "DXMT 檔案結構不符預期"

# 只安裝 D3D11 路徑所需檔案；nvapi64/nvngx（NVIDIA DLSS 相關）不安裝
arch=""
for arch in x86_64-windows i386-windows; do
  for f in d3d10core.dll d3d11.dll dxgi.dll winemetal.dll; do
    install -m 644 "${src}/${arch}/${f}" "${TARGET_DIR}/lib/wine/${arch}/${f}"
  done
done
install -m 755 "${src}/x86_64-unix/winemetal.so" "${TARGET_DIR}/lib/wine/x86_64-unix/winemetal.so"

# 記錄來源，便於追溯與授權合規
cat > "${TARGET_DIR}/WSM_RUNTIME_INFO" <<EOF
variant: dxmt
dxmt: ${DXMT_VERSION} (builtin layout)
source: ${source_desc}
license: LGPL-2.1 (https://github.com/3Shain/dxmt)
base: wine-${BASE_VERSION}
EOF

ok "DXMT runtime 已建立：${TARGET_DIR}"
log "使用方式：WSM_WINE_VERSION=${BASE_VERSION}-dxmt bin/wsm-wine <程式>"
