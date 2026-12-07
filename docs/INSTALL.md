# 安裝與部署程序

本文件描述 windowsSubsystemMacOS（以下簡稱 WSM）在 macOS Host 端的依賴安裝、驗證與復原方式。

## 1. 支援平台

| 項目 | 需求 | 備註 |
|---|---|---|
| macOS | 26.x | 開發機：macOS 26.7.3 |
| CPU | Intel x86_64（Phase 0–3）；Apple Silicon（Phase 4 起） | macOS 26 為最後支援 Intel 的版本 |
| 虛擬化 | `sysctl kern.hv_support` = 1 | Hypervisor.framework |
| 記憶體 | ≥ 8 GiB（建議 16 GiB） | Guest 至少分配 4 GiB |
| 磁碟 | ≥ 80 GiB 可用空間 | Win11 系統碟 64 GiB 起 |
| 套件管理 | Homebrew | 需要 Xcode Command Line Tools（原始碼編譯用） |

> ⚠️ **Homebrew Tier 3 警告**：Intel 搭配 macOS 26 在 Homebrew 屬於 Tier 3 平台，**沒有預編譯 bottle**，所有套件都會從原始碼編譯。第一次安裝 swtpm 約需數十分鐘。

## 2. 依賴清單

### 2.1 已採用（宣告於 `Brewfile`）

| 套件 | 用途 | 授權 | 與本專案（GPL-2.0-or-later）的關係 |
|---|---|---|---|
| `qemu` | VMM 後端（`-accel hvf`）；內附 edk2/OVMF UEFI 韌體 | GPL-2.0-only | 以獨立程序執行，不連結 |
| `swtpm` | 軟體 TPM 2.0，Windows 11 必要 | BSD-3-Clause | 以獨立程序執行 |

| `llvm`、`lld` | Wine PE 模組交叉編譯（取代 mingw-w64） | Apache-2.0 WITH LLVM-exception | 僅建置時使用 |
| `bison`、`pkgconf` | Wine 建置工具 | GPL-3.0-or-later / ISC | 僅建置時使用 |
| `freetype` | 字型繪製 | FTL / GPL-2.0 | 由 Wine 動態載入 |
| `gnutls` | TLS（schannel），遊戲啟動器連線 | LGPL-2.1-or-later | 由 Wine 動態載入 |
| `sdl2-compat` | 遊戲手把 | Zlib | 由 Wine 動態載入 |
| `molten-vk` | Vulkan → Metal | Apache-2.0 | 本專案採 GPL-2.0-or-later，可依 GPLv3 條款與 Apache-2.0 相容；仍以獨立 runtime 元件散布 |
| `vulkan-loader`、`vulkan-headers` | Vulkan loader（Wine **不使用**，Wine 直接載入 MoltenVK；保留給診斷工具） | Apache-2.0 | 同上 |

### 2.2 自行從原始碼編譯（不經 Homebrew）

| 元件 | 版本 | 腳本 | 授權 | 說明 |
|---|---|---|---|---|
| Wine | 11.0（stable） | `scripts/build-wine.sh` | LGPL-2.1-or-later | Homebrew 的 `wine-stable`/`wine@devel` cask 已於 2026-09-01 停用（fails_gatekeeper_check） |

### 2.3 規劃中（尚未納入）

| 元件 | 用途 | 授權 | 待評估事項 |
|---|---|---|---|
| DXVK-macOS | D3D9/10/11 → Vulkan | zlib | 已棄用或封存，暫不採用（見 GRAPHICS.md §6） |
| FreeRDP | RemoteApp 視窗串流（VM runtime） | Apache-2.0 | Phase 3 |

## 3. 安裝步驟

```bash
# 安裝缺少的依賴並驗證（可重複執行，不會升級已安裝的套件）
scripts/install-deps.sh

# 只驗證、不安裝（CI 或檢查環境用）
scripts/install-deps.sh --check

# 原始碼編譯較慢時可加大逾時（單位：秒，預設 7200）
WSM_INSTALL_TIMEOUT=10800 scripts/install-deps.sh
```

腳本的行為：
1. 檢查 Host：macOS、Hypervisor.framework、記憶體、磁碟空間。
2. 解析 `Brewfile`，用白名單驗證套件名稱格式，**只安裝缺少的套件**。
   - 刻意不使用 `brew bundle install`，因為它預設會升級已安裝的套件；在 Tier 3 平台上，升級等於長時間原始碼編譯，還會連帶更新其他軟體共用的函式庫。
   - 環境變數 `HOMEBREW_NO_AUTO_UPDATE=1`、`HOMEBREW_NO_INSTALL_UPGRADE=1`。
3. 驗證：
   - `qemu-system-x86_64`、`qemu-img`、`swtpm`、`swtpm_setup` 都存在
   - QEMU 支援 `hvf` 加速器
   - UEFI 韌體 `edk2-x86_64-code.fd`、`edk2-x86_64-secure-code.fd`、`edk2-i386-vars.fd` 都存在
   - swtpm 支援 TPM 2.0
   - LLVM clang + lld 可交叉編譯 x86_64 Windows PE
   - MoltenVK 與 Vulkan loader 的動態函式庫存在

### 3.1 編譯 Game Runtime（Wine）

```bash
scripts/build-wine.sh            # 下載 → SHA-256 驗證 → configure → make → install
scripts/build-wine.sh --clean    # 清除建置目錄後重新建置
WSM_BUILD_TIMEOUT=21600 scripts/build-wine.sh   # 加大編譯逾時（秒，預設 14400）
```

| 路徑 | 內容 |
|---|---|
| `~/.wsm/cache/` | 原始碼壓縮檔 |
| `~/.wsm/build/wine-11.0{,-obj}/` | 原始碼與 out-of-tree 建置目錄（含 `configure.log`、`build.log`） |
| `~/.wsm/runtimes/wine-11.0/` | 安裝結果 |

可用 `WSM_HOME` 改變根目錄（路徑不可含空白）。建置策略：
- 新 WoW64（`--enable-archs=i386,x86_64`）：32-bit Windows 程式不需要 32-bit macOS 程序。
- PE 模組使用 Homebrew LLVM clang（`x86_64_CC`/`i386_CC`）加上 lld 交叉編譯；Unix 端使用 Apple clang。
- Vulkan 以 `ac_cv_lib_soname_vulkan=` 強制直接載入 `libMoltenVK.dylib`（不經 Khronos loader），原因見 GRAPHICS.md §2。
- 原始碼以腳本內鎖定的 SHA-256 驗證；目前是首次下載時記錄的值（TOFU），尚未以 GPG 簽章交叉驗證（待確認）。

### 3.1.1 Wine 修補檔

`scripts/build-wine.sh` 會在解壓縮後，依檔名順序套用 `patches/wine/*.patch`（冪等；已套用就略過，套用失敗就中止）。

| 修補檔 | 目的 |
|---|---|
| `0001-winemac-add-DXMT-macdrv_functions-compat-interface.patch` | 讓 DXMT 能在 Wine 11 取得視窗的 Cocoa view（見 GRAPHICS.md §7.1） |

DXMT 修補檔（`patches/dxmt/`，由 `scripts/build-dxmt.sh` 套用）：

| 修補檔 | 目的 |
|---|---|
| `0001-util-include-iomanip-for-GCC-16.patch` | GCC 16 libstdc++ 相容 |

### 3.1.2 DXMT runtime 變體（D3D11/10 → Metal）

```bash
# 建議：從原始碼建置（GPL 專案可重現）
scripts/build-dxmt.sh                                                   # → ~/.wsm/build/dxmt-v0.80-stage
scripts/install-dxmt.sh --from ~/.wsm/build/dxmt-v0.80-stage --force    # → ~/.wsm/runtimes/wine-11.0-dxmt

# 或：官方預編譯版（以 SHA-256 鎖定）
scripts/install-dxmt.sh --force

WSM_WINE_VERSION=11.0-dxmt bin/wsm-wine 'C:\path\game.exe'
```
- 原始碼建置：git tag `v0.80` 並驗證 commit `589adb78…`（含 submodule），套用 `patches/dxmt/*.patch`，以 meson 交叉編譯 x86_64 與 i386 版本，並去除除錯符號。
- 建置依賴：`llvm@15`（DXMT 要求 LLVM 15 靜態庫）、`mingw-w64`、`meson`／`ninja`、Xcode Metal Toolchain（`xcodebuild -downloadComponent MetalToolchain`，約 688 MB）。
- 用 APFS clonefile 從基底 runtime 複製，只取代 d3d11/dxgi/d3d10core/winemetal；基底 runtime 不受影響。
- 來源與授權記錄在變體目錄的 `WSM_RUNTIME_INFO`。

### 3.2 啟動與驗證 Game Runtime

```bash
tests/smoke-wine.sh                              # 煙霧測試（可拋棄的 wsm-smoketest prefix）
tests/d3d11/run-features.sh                      # D3D11 功能測試 15 項（預設 11.0-dxmt；WSM_D3D11_ARCH=i386 測 32-bit）
WSM_PREFIX=mygame bin/wsm-wine 'C:\path\game.exe'  # 執行 Windows 程式
```

**必須透過 `bin/wsm-wine` 啟動，不要直接執行 `~/.wsm/runtimes/wine-*/bin/wine`**，原因：
- Wine 以檔名 dlopen Homebrew 函式庫（FreeType、GnuTLS、Vulkan/MoltenVK、SDL2）；新版 macOS 的 dyld 預設不再搜尋 `/usr/local/lib`，啟動器會設定 `DYLD_FALLBACK_LIBRARY_PATH`。
- SIP 會在啟動受保護系統程式（`/usr/bin/env`、`/usr/bin/perl` 等）時清除 `DYLD_*` 變數，因此不可透過這些工具轉手啟動 Wine（測試腳本的逾時也因此以 bash 實作）。
- 預設停用 Mono／Gecko 安裝提示（`WINEDLLOVERRIDES=mscoree,mshtml=`），否則首次建立 prefix 會跳出 GUI 對話框而卡住。
- `WSM_PREFIX` 以白名單 `[A-Za-z0-9_-]{1,32}` 驗證，每個遊戲使用獨立 prefix（`~/.wsm/prefixes/<名稱>`）。
- 需要額外的函式庫目錄時，請用 `WSM_LIBRARY_PATH`（冒號分隔的絕對路徑），**不要**直接設定 `DYLD_*`：啟動器透過 `/usr/bin/env` 啟動，SIP 會先清除這些變數。

已驗證項目（2026-12-07，Wine 11.0）：wineboot 無人值守完成、64-bit 與 32-bit（WoW64）cmd.exe、FreeType、GnuTLS 載入正常。D3D11 圖形能力的測試結果見 [GRAPHICS.md](GRAPHICS.md)。

### 3.2.0 一般應用程式（非遊戲）

```bash
scripts/install-launcher-app.sh          # 安裝 ~/Applications/WSM Launcher.app（Finder 雙擊 .exe/.msi 用）
bin/wsm-open ~/Downloads/putty.exe       # 終端機開啟（預設共用 prefix「apps」）
bin/wsm-open ~/Downloads/setup.msi       # .msi 以 msiexec /i 安裝
WSM_PREFIX=line bin/wsm-open app.exe     # 指定獨立 prefix
scripts/setup-prefix.sh <prefix>         # 手動套用中文字型設定（wsm-open 第一次使用時會自動執行）
tests/apps/run-fontcheck.sh <prefix>     # 檢查中文字型是否會顯示成方塊
```

- **Finder 雙擊 .exe**：macOS 預設把 .exe 交給解壓縮程式，例如 The Unarchiver 會顯示 "cannot be extracted"。執行 `install-launcher-app.sh` 後，在 Finder 選任一 .exe →「取得資訊」→「打開檔案的應用程式」選 **WSM Launcher** →「全部更改…」。
  - WSM Launcher 是用 macOS 內建 `osacompile` 編譯的 AppleScript applet。Finder 開啟文件時傳的是 Apple Event，shell script 包成的 .app 收不到。路徑以 `quoted form` 傳給 shell，以防指令注入。
  - 修改 Info.plist 後會重新做 ad-hoc 簽章，並向 LaunchServices 註冊。
- `wsm-open` 只接受 `.exe`／`.msi`，工作目錄設為檔案所在目錄。從 Finder 啟動時看不到終端機，輸出會記錄在 `~/.wsm/logs/wsm-open.log`。
- 第一次使用某個 prefix 時，會自動套用中文字型設定。初始化以 `mkdir` 鎖保護，Finder 一次開啟多個檔案也只會初始化一次。
- **繁體中文字型**（`setup-prefix.sh`，2026-12-07 實測）：
  - 未設定時，Microsoft JhengHei、PMingLiU 等字型會退回 Apple LiSung（舊式宋體）。Tahoma、Arial、MS Shell Dlg 2 則把中文**顯示成方塊**，對話框與按鈕都會受影響。
  - 設定後，Replacements 把 18 個 Windows 中文字型名稱對應到 **PingFang TC**；SystemLink 讓 11 個西文字型缺字時改用 PingFang TC 補字。`fontcheck` 13/13 通過。
  - 以字族名稱對應，不寫死路徑：PingFang.ttc 位於 macOS 動態下載的字型資產目錄，路徑含雜湊值，會隨系統更新改變。
- 實測：PuTTY（x86_64）從 Finder（`open -a`）開啟可正常執行。LINE 安裝程式（LY Corporation 簽章）可以執行，結果待使用者確認。
- 移除：`scripts/install-launcher-app.sh --uninstall`；prefix 為 `~/.wsm/prefixes/<名稱>`。

### 3.2.1 Windows 版 Steam

```bash
scripts/install-steam.sh        # 下載 SteamSetup.exe → 檢查簽署者是 Valve Corp. → NSIS 靜默安裝
bin/wsm-steam                   # 啟動；第一次會自我更新（32 位元與 64 位元套件約 500 MB）並重新啟動數次
bin/wsm-steam -applaunch <AppID>  # 直接啟動遊戲
bin/wsm-steam --stop            # 結束 steam prefix 內所有 Wine 程序
```

- 預設 prefix 為 `steam`，runtime 為 `11.0-dxmt`（D3D11 遊戲需要 DXMT）。可用 `WSM_STEAM_PREFIX`、`WSM_WINE_VERSION` 覆寫。
- **一定要加 `-no-cef-sandbox`**（`bin/wsm-steam` 會自動加上）：沒加時，steamwebhelper 不會啟動 renderer 程序，也不會有錯誤訊息，畫面上什麼都不出現。加上後介面正常建立。推測是 Chromium 沙箱需要的 Windows 安全機制在 Wine 中不完整（待確認）。
- **預設加 `-cef-disable-gpu`**（Steam 介面改用軟體繪製）：CEF 經 ANGLE 使用 D3D11，而 DXMT 無法替 CEF 的視窗建立 swap chain（`SwapChain11::reset ... 0x80004005` → `EGL_BAD_ALLOC`），結果整個視窗全黑。這只影響 Steam 介面，遊戲仍走 DXMT。設定 `WSM_STEAM_CEF_GPU=1` 可以恢復 GPU 繪製。
  - 待調查：DXMT 在什麼情況下會建立 swap chain 失敗（推測與 CEF 的子視窗或 flip-model swap chain 有關）。遊戲如果也用類似的視窗結構，可能遇到同樣的問題。
- SteamSetup.exe 由 Valve 隨時更新，無法鎖定 SHA-256。腳本改為檢查 PE 內嵌的 Authenticode 憑證鏈是否包含 `O=Valve Corp.`。這只是身分檢查，**沒有驗證簽章雜湊**（待確認）。
- 帳號登入由使用者在 Steam 視窗自行操作，腳本不經手任何帳號密碼。
- **webhelper wrapper**（`tools/steamwebhelper-wrapper/wrapper.c`，由 `install-steam.sh` 安裝，`bin/wsm-steam` 每次啟動前檢查）：Chromium 預設把 compositor 放在獨立的 GPU 程序，跨程序繪製到主程序的視窗，winemac 不支援這種方式，所以就算改用軟體繪製，視窗仍然全黑。wrapper 會讓主程序以 `--in-process-gpu` 啟動。原本的 helper 改名為 `steamwebhelper_real.exe`；為了避免 bootstrapper 把它換回原檔，Steam 以 `-noverifyfiles` 啟動。
- 實測（2026-12-07，Steam client build 1794536281）：自我更新完成，登入視窗**可以正常顯示**（需要 wrapper）。

**⏸ 已知問題：無法登入（一直轉圈）— 2026-12-07 暫停調查**

- 現象：從第一次啟動開始，`connection_log.txt` 每秒約 10 次 `EConnect called - scheduling connection for 50ms from now`，但**從未連上 CM（登入伺服器）**，也沒有出現 `Logged On`。
- 已排除：
  - 在同一個 prefix 中，DNS 與 HTTPS（WinHTTP／Schannel）都正常，`ISteamDirectory/GetCMListForConnect` 會回傳 CM 清單。
  - `-websocket`、`-udpforce`、`-tcp` 都無效。
  - Wine 的 winsock 追蹤顯示 steam.exe 完全沒有嘗試連線到 CM，只維持一條連到 Fastly CDN（199.232.x.x:443）的連線。
  - crypt／secur32 追蹤沒有看到憑證錯誤。
- 待嘗試：
  1. 改用 **Wine 11.8 開發版**。成功案例 [ramiabih/play-windows-steam-on-mac](https://github.com/ramiabih/play-windows-steam-on-mac) 使用 11.8，我們使用 11.0 穩定版。
  2. 該專案的其他設定：`-cef-single-process`、`bcrypt=b;ncrypt=b`、`steam_dev.cfg`（關閉 HTTP2 下載器）、把 Mac 根憑證匯入 Wine。
- 次要：hCaptcha（建立帳號頁）在軟體 GL（SwiftShader）下會出現 WebGL `fail_if_major_perf_caveat` 錯誤。
- 移除：`bin/wsm-steam --stop && rm -rf ~/.wsm/prefixes/steam ~/.wsm/cache/steam`

### 3.3 VM Runtime：Windows 11（Phase 0 PoC）

> **⏸ 2026-12-07 暫停**：TPM 問題繞過後，Windows 11（build 26300）安裝程式在複製檔案階段藍屏，錯誤碼 `KMODE_EXCEPTION_NOT_HANDLED (0x1E)`，接著不斷退回 UEFI 畫面。推測原因是 `-cpu host` 暴露了 HVF 無法完整虛擬化的 CPU 功能（待確認）。專案改為集中發展 Game Runtime（Wine + DXMT），測試用的 VM 已刪除。腳本保留，供日後恢復。

```bash
scripts/vm-win11.sh create --iso ~/Downloads/<Windows 11 x64 ISO>   # 建立 VM
scripts/vm-win11.sh start                                         # 啟動（前景執行）
scripts/vm-win11.sh status
WSM_VM_CPUS=6 WSM_VM_MEM_MIB=8192 scripts/vm-win11.sh start        # 調整資源
```

| 項目 | PoC 設定 | 理由 |
|---|---|---|
| 加速 | `-machine q35,accel=hvf -cpu host` | Intel 上原生 x86 虛擬化 |
| 韌體 | OVMF `edk2-x86_64-code.fd` 加上每台 VM 獨立的 `OVMF_VARS.fd` | Win11 需要 UEFI；未啟用 Secure Boot（待實測安裝是否通過） |
| TPM | **預設不掛載**（`WSM_VM_TPM=off`）；改用應答光碟的 LabConfig 略過 TPM／Secure Boot 檢查 | QEMU 11 + HVF（Intel）下 OVMF 存取 TPM PPI 會卡住，見下方說明 |
| 磁碟 | qcow2（thin）、q35 內建 AHCI | Windows 內建驅動，不需要 virtio-win |
| 網路 | e1000e 加上 user-mode NAT | 不需要 root，也不需要 vmnet entitlement |
| 顯示 | std VGA 加上 Cocoa 視窗 | 基本顯示，**沒有 3D 加速** |

- 安裝光碟以符號連結 `~/.wsm/vms/<名稱>/install.iso` 指向使用者的 ISO（不複製）。安裝完成後刪除這個連結，就不會再掛載光碟。
- 第一次安裝（磁碟還是空的）時，腳本會經 QEMU monitor 在開機後第 2～15 秒自動送出 Enter，通過 "Press any key to boot from CD or DVD" 提示。
- **TPM 已知問題（2026-12-07 實測）**：掛載 `tpm-tis` 或 `tpm-crb` 時，OVMF 在 BDS 階段印出 `[TPM2PP] mPpi=FED45000` 後停止（黑畫面、光碟讀取量為 0、RIP 固定）。TPM Physical Presence Interface 區域只有 0x400 bytes，不是頁對齊，HVF 無法對應成 RAM，推測是 HVF 的 x86 指令模擬沒有處理好這次存取（待確認）。QEMU 11 已沒有關閉 PPI 的屬性。
  - 對策：預設不掛 TPM，另外掛載 `answer.iso`（由 `vm/autounattend-bypass.xml` 產生），在 Windows PE 階段寫入 `HKLM\SYSTEM\Setup\LabConfig` 的 `BypassTPMCheck`、`BypassSecureBootCheck`。其餘安裝步驟仍是互動式。
  - 影響：沒有 TPM 的 Windows 不能使用 BitLocker 與 Windows Hello；遊戲和一般程式不受影響。
  - `WSM_VM_TPM=on` 可以強制掛載 swtpm（供日後 QEMU 修正後驗證）。

## 4. 復原（Rollback）

| 情境 | 指令 | 影響 |
|---|---|---|
| 移除 swtpm | `brew uninstall swtpm` | 只移除 swtpm；相依套件保留 |
| 一併移除不再使用的相依套件 | `brew autoremove` | ⚠️ 會移除**所有**未被引用的相依套件，執行前請先用 `brew autoremove --dry-run` 確認 |
| 移除 QEMU | `brew uninstall qemu` | 已建立的 VM 映像檔不受影響，但將無法啟動 |
| 移除 Wine runtime | `rm -rf ~/.wsm/runtimes/wine-11.0 ~/.wsm/build/wine-11.0 ~/.wsm/build/wine-11.0-obj` | 只影響 WSM；runtime 約 1.1 GB、建置目錄約 2.7 GB |
| 只釋放建置空間 | `rm -rf ~/.wsm/build/wine-11.0-obj` | 保留已安裝 runtime；之後重新建置需完整重編 |
| 刪除 VM | `rm -rf ~/.wsm/vms/<名稱>` | ⚠️ 會刪除 VM 系統碟、UEFI 變數與 TPM 狀態（BitLocker 金鑰會一併遺失）；原始 ISO 不受影響 |
| 移除 DXMT 建置環境 | `rm -rf ~/.wsm/build/dxmt-v0.80 ~/.wsm/build/dxmt-v0.80-stage`；`brew uninstall llvm@15 mingw-w64` | 只影響 DXMT 重新建置 |
| 移除 DXMT 變體 | `rm -rf ~/.wsm/runtimes/wine-11.0-dxmt` | 只影響使用 `11.0-dxmt` 的遊戲；基底 runtime 不受影響 |
| 移除遊戲 prefix | `rm -rf ~/.wsm/prefixes/<名稱>` | ⚠️ 會刪除該 prefix 內安裝的遊戲與存檔 |
| 移除遊戲工具鏈 | `brew uninstall molten-vk vulkan-loader vulkan-headers lld` | 若其他專案也使用 llvm/bison/freetype/gnutls，請勿移除 |

> 安裝 swtpm 時，glib 會從 2.90.1 升到 2.90.2（patch 版本）；Homebrew 保留舊版 keg 直到執行 `brew cleanup`，必要時可用 `brew link --overwrite` 切回舊版（待確認）。

## 5. 已知事項

- 2026-12-07 首次安裝時，曾誤用 `brew bundle install`，在中止前已原始碼編譯並更新了 `libyaml`、`ca-certificates`、`openssl@4`、`automake`、`gnutls`。這些都是新版本，舊版仍保留在 Cellar。
- Windows 11 的 Secure Boot：`edk2-i386-vars.fd` 範本沒有預先登錄 Microsoft 金鑰。Win11 只要求「支援」Secure Boot，安裝是否會被擋需要在 Phase 0 實測（待確認）。
