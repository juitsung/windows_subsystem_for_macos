# Brewfile — windowsSubsystemMacOS 的 Host 端依賴宣告
# SPDX-License-Identifier: GPL-2.0-or-later
# 安裝：scripts/install-deps.sh（只安裝缺少的套件，不升級已安裝者）
# 新增任何依賴前，請先在 docs/INSTALL.md 的「依賴清單」記錄用途與授權。

# QEMU：VMM 後端（Intel 使用 -accel hvf），內附 edk2/OVMF UEFI 韌體
# 授權：GPL-2.0-only
brew "qemu"

# swtpm：軟體 TPM 2.0 模擬器，Windows 11 安裝與執行的硬性需求
# 授權：BSD-3-Clause
brew "swtpm"

# =============================================================================
# Game Runtime（Wine 自行從原始碼編譯，見 scripts/build-wine.sh）
# Homebrew 的 wine-stable / wine@devel cask 已於 2026-09-01 因 Gatekeeper 檢查失敗停用。
# =============================================================================

# --- PE 交叉編譯工具鏈：以 LLVM clang + lld 取代 mingw-w64（省去數小時 GCC 編譯）
brew "llvm"        # clang -target x86_64-windows / i386-windows；Apache-2.0 WITH LLVM-exception
brew "lld"         # lld-link，產出 Windows PE；Apache-2.0 WITH LLVM-exception

# --- Wine 建置工具
brew "bison"       # macOS 內建 bison 2.3 太舊，Wine 需要 3.x；GPL-3.0-or-later（僅建置時使用）
brew "pkgconf"     # 尋找函式庫；ISC

# --- Wine 執行期函式庫
brew "freetype"    # 字型繪製；FTL / GPL-2.0
brew "gnutls"      # schannel（TLS），遊戲啟動器連線需要；LGPL-2.1-or-later
brew "sdl2-compat" # 遊戲手把（joystick / gamepad）；Zlib

# --- 圖形：Vulkan → Metal
brew "molten-vk"      # Vulkan 實作（Metal 後端）；Apache-2.0
brew "vulkan-loader"  # libvulkan；Apache-2.0
brew "vulkan-headers" # Apache-2.0

# =============================================================================
# DXMT（D3D11/D3D10 → Metal）原始碼建置，見 scripts/build-dxmt.sh
# 另需 Xcode Metal Toolchain：xcodebuild -downloadComponent MetalToolchain
# =============================================================================
brew "llvm@15"     # DXMT 的 DXBC → Metal AIR 編譯器要求 LLVM 15（headers + 靜態庫）；Apache-2.0 WITH LLVM-exception
brew "mingw-w64"   # Windows C++ 交叉編譯（DXMT 為 C++20 專案，需 libstdc++）；GPL/LGPL/ZPL（僅建置時使用）
