# Game Runtime 圖形能力評估

> 測試日期：2026-12-07 ｜ 主機：MacBookPro16,1（i7-9750H、AMD Radeon Pro 5300M 4 GB + Intel UHD 630）、macOS 26.7.3
> Runtime：Wine 11.0（自行編譯）、MoltenVK 1.4.2
> 測試程式：`tests/d3d11/triangle.c`，執行腳本：`tests/d3d11/run.sh`

## 1. 結論

**在 Intel Mac 上，Wine 內建的 wined3d 無論使用 OpenGL 或 Vulkan（MoltenVK）後端，D3D11 最高只到 Feature Level 9_3，無法執行需要 FL 10_0／11_0 的 D3D10/11 遊戲。**

> **更新（§7）**：改用 **DXMT**（D3D11 → Metal）後，本機可以 **FL 11_0 正確繪製**（64 位元與 32 位元都通過）。

| Renderer | 取得的 FL | 判定 |
|---|---|---|
| wined3d + OpenGL（macOS GL 4.1） | 9_3 | ❌ D3D10/11 遊戲不可用 |
| wined3d + Vulkan → MoltenVK → Metal | 9_3 | ❌ D3D10/11 遊戲不可用 |

根本原因：wined3d 的 Vulkan 後端要求 FL 10_0 必須具備 `geometryShader`、`shaderCullDistance`、`pipelineStatisticsQuery` 等功能（`dlls/wined3d/adapter_vk.c: feature_level_10_supported`）。**Metal 硬體沒有 geometry shader**，MoltenVK 不提供這些功能；macOS OpenGL 也停留在 4.1。

## 2. 除錯過程中確認的問題（已修正）

| # | 現象 | 原因 | 修正 |
|---|---|---|---|
| 1 | `VK_ERROR_INCOMPATIBLE_DRIVER`，loader 回報 "Found no drivers" | configure 先找到 Khronos loader（`libvulkan.1.dylib`），Wine 未設定 `VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR`，loader 略過 MoltenVK（portability driver） | `build-wine.sh` 以 `ac_cv_lib_soname_vulkan=` 強制直接載入 `libMoltenVK.dylib`，並在 configure 後驗證 |
| 2 | 外部設定的 `DYLD_*` 變數沒有效果 | `bin/wsm-wine` 經 `#!/usr/bin/env`（SIP 保護）啟動，`DYLD_*` 在進入腳本前就被清除 | 啟動器改為接受 `WSM_LIBRARY_PATH` |

## 3. 未解決／待確認

- FL 9_3 下以 `vs_4_0_level_9_3` 編譯的 shader，wined3d 無法解析 vkd3d-shader 產出的 DXBC（`wined3d_shader_extract_from_dxbc: hr 0x80070057`），因此 FL 9 的繪製驗證也沒有通過。可能是 Wine 11.0 的限制（待確認）。
- 尚未驗證 **D3D9** API 路徑。D3D9 遊戲只需要 FL 9_x 等級的能力，理論上 wined3d 可以執行（待確認）。
- Wine 將 GPU 回報為「Radeon RX 5500M」（Wine 內建 GPU 對照表的近似值；實體是 Pro 5300M）。另外有兩張 GPU 時 wined3d 會顯示 `Multiple physical devices available`，實際選到哪一張待確認。

## 4. D3D10/11 遊戲的可行路線（Intel Mac）

| 路線 | 原理 | Intel Mac | 授權 | 評估 |
|---|---|---|---|---|
| DXVK-macOS（社群 fork） | D3D10/11 → Vulkan，針對 MoltenVK 修改 | ⚠️ 未驗證；需要自訂 MoltenVK | zlib | 已棄用或封存，見 §6 |
| **DXMT** | D3D11/10 → Metal 直接轉譯 | ⚠️ experimental，明列支援 AMD 5000 系列 | LGPL-2.1 | **建議下一步評估**，見 §6 |
| 上游 DXVK 2.x | D3D9–11 → Vulkan | ❌ 需要 Vulkan 1.3 加上 geometry shader、transform feedback | zlib | 不可行 |
| D3DMetal（Apple GPTK） | D3D11/12 → Metal | ❌ 僅支援 Apple Silicon | Apple 專有授權，散布受限 | 與 GPL 專案不相容 |
| KosmicKrisp（LunarG，Mesa Vulkan on Metal） | Vulkan 1.3 conformant | ❌ 以 Apple Silicon 為目標（待確認） | MIT | Apple Silicon 階段再評估 |
| VM runtime（QEMU） | 完整 Windows | ❌ macOS 沒有 GPU passthrough，也沒有 Windows 3D 驅動 | — | 不適用於遊戲 |
| D3D12（vkd3d-proton） | D3D12 → Vulkan | ❌ 需求遠高於 MoltenVK 的能力 | LGPL | 不可行 |

**DXVK-macOS 的建置成本**：DXVK 是 C++ 專案，需要 Windows 目標的 C++ 標準函式庫。只用 LLVM clang 搭配 Wine 的 CRT 可能不夠，需要 mingw-w64（已確認 Homebrew 仍提供 bottle，不需要原始碼編譯，見 §6.2）。

## 5. 策略建議

1. **短期（Intel）**：
   - D3D9 及更早的遊戲走 wined3d（下一步用 D3D9 測試程式驗證）。
   - D3D10/11 遊戲改為評估 **DXMT**（見 §6；DXVK-macOS 已棄用或封存，且以 Apple Silicon 為主）。
2. **中長期**：Intel 平台在 macOS 27 後不再受支援，而能完整跑 D3D11/12 的方案（D3DMetal、KosmicKrisp）都以 Apple Silicon 為目標。**遊戲這個目標的主戰場應該放在 Apple Silicon**，Intel 只能做到有限支援。

## 6. D3D10/11 轉譯層評估：DXVK-macOS 與 DXMT（2026-12-07）

### 6.1 專案現況

| 項目 | DXVK-macOS | DXMT |
|---|---|---|
| 原理 | D3D → Vulkan → MoltenVK → Metal | **D3D11/10 → Metal 直接轉譯**（DXBC → Metal AIR） |
| 涵蓋 API | d3d8/9/10/11、dxgi（metalsharp 3.1 版） | D3D11、D3D10（v0.60 起） |
| 維護狀態 | ⚠️ Gcenx 版已宣告棄用（改推 Sikarugir 與 KosmicKrisp）；metalsharp 版已於 2026-11-23 封存，開發移到 `metalsharp/MetalVulkan` | ✅ 持續發布（最新 v0.80，v0.81 規劃中）；CrossOver 25 起採用 |
| Intel Mac | ❌ 文件沒提到；測試與修正都以 Apple Silicon 為主 | ⚠️ v0.72 起 **experimental**，明列支援 **AMD 5000 系列**（本機 Radeon Pro 5300M 屬於此系列）與 UHD 630；預計 macOS 28 後移除 Intel 支援 |
| macOS 需求 | — | 14 以上（建議 15 以上）；本機 26.7 ✅ |
| MoltenVK | ❌ 需要**自訂修補版** MoltenVK（上游版本「部分畫面錯誤或完全無法繪製」） | 不使用 Vulkan |
| Wine 修改 | 需要 portability enumeration 修補（本專案已改為直接載入 MoltenVK，可能不需要；待確認） | 可能需要讓 `winemac.so` 的符號對外可見（`visibility("default")`）（待確認） |
| 授權 | zlib | LGPL-2.1（v0.80 起；先前為 MIT）— 與 GPL-2.0-or-later 相容 |
| 預編譯版本 | 有（x86_64／i386 DLL 加上自訂 MoltenVK） | 有（release assets） |

### 6.2 建置需求與本機成本

| 需求 | DXVK-macOS | DXMT | 本機狀態 |
|---|---|---|---|
| Meson + Ninja | ✅ | ✅（≥ 1.3） | 已安裝 meson 1.12.1 |
| Windows C++ 交叉編譯器 | mingw-w64 gcc（x86_64 與 i686） | mingw-w64 或 llvm-mingw | `mingw-w64` 14.0.0 **有 bottle**（約 361 MB） |
| 原生 LLVM | — | **LLVM 15**（必須是 15 版，需要 headers 和靜態函式庫） | `llvm@15` 15.0.7 **有 bottle**（約 279 MB） |
| Metal 工具鏈 | — | Xcode 16 以上 + Metal Toolchain | Xcode 26.5 ✅；Metal Toolchain **未安裝**（需執行 `xcodebuild -downloadComponent MetalToolchain`） |
| glslang | ✅ | — | 需要從原始碼編譯（連同 spirv-tools） |
| Wine 建置目錄 | — | ✅（需要 Wine headers 與 tools） | 已保留在 `~/.wsm/build/wine-11.0-obj` |

### 6.3 結論

**建議改為評估 DXMT，暫停 DXVK-macOS。** 理由：
1. **硬體對得上**：DXMT 明確支援本機的 AMD 5000 系列 GPU；DXVK-macOS 的維護者以 Apple Silicon 為主，Intel 沒有人驗證。
2. **不受 geometry shader 限制**：DXMT 直接轉譯到 Metal，不經過 MoltenVK 的 Vulkan 功能檢查（Metal 上的 GS 模擬能力待確認）。
3. **維護狀態**：DXVK-macOS 兩個主要 fork 都已棄用或封存；DXMT 持續發布，CrossOver 也在用。
4. **建置成本可接受**：主要依賴都有預編譯套件。

**風險**：
- Intel 支援標示為 experimental，而且 macOS 28 後會移除。
- 沒有針對 Wine 11 的相容性聲明。
- 可能需要修改 Wine 讓 `winemac.so` 符號可見，那就要重新編譯 Wine（約 1 小時）。

### 6.4 建議步驟

1. **可行性快測**：下載 DXMT v0.80 官方預編譯版並驗證 SHA-256，只裝在測試 prefix，用 `tests/d3d11/run.sh` 量測 FL 與像素驗證。不必先投資完整的建置環境，就能知道 DXMT 在 5300M 加上 Wine 11 上能不能用。
2. **快測通過才進行**：建立 `scripts/build-dxmt.sh`，用 llvm@15、mingw-w64 和 Metal Toolchain 從原始碼編譯（GPL 專案需要能從原始碼重現）。

## 7. DXMT 快測結果（2026-12-07）✅

Runtime 變體 `wine-11.0-dxmt`：Wine 11.0 加上 DXMT v0.80 官方預編譯版（`scripts/install-dxmt.sh`）。

| 測試 | GPU | Feature Level | 像素驗證 | FPS* |
|---|---|---|---|---|
| x86_64 `triangle-x86_64.exe` | AMD Radeon Pro 5300M | **11_0** | **PASS**（中心點 109,74,72 與重心插值理論值一致） | 115–197 |
| i386（WoW64）`triangle-i386.exe` | AMD Radeon Pro 5300M | **11_0** | **PASS** | 118–122 |

\* 只畫一個三角形的 FPS 只代表管線可以運作，不代表遊戲效能。

**結論：在本機（Intel + AMD 5000 系列）上，DXMT 可以讓 D3D11 程式以 FL 11_0 正確繪製，D3D10/11 遊戲路線可行。** 與 wined3d（只到 FL 9_3）相比是質的差異。

### 7.1 整合 Wine 11 時遇到的問題與修正

DXMT v0.80 預編譯版一開始回報 `Failed to create metal view, it seems like your Wine has no exported symbols needed by DXMT.`，有三層原因：

1. **符號不可見**：Wine 以 `-fvisibility=hidden` 編譯 unixlib，`dlsym(RTLD_DEFAULT, …)` 找不到 winemac 的函式。
2. **ABI 不相容**：DXMT 自己定義了 `struct macdrv_win_data { hwnd, cocoa_window, cocoa_view, client_cocoa_view }`，但 Wine 11 的版面是 `{ hwnd, cocoa_window, client_view, struct window_rects rects, … }`，第 4 個欄位會被誤讀。
3. **Wine 11 的 client surface 設計**：視窗只有在建立 client surface（OpenGL/Vulkan 也是這樣）之後才有 client Cocoa view，一般 D3D 視窗的 `client_view` 是 NULL。

修正：`patches/wine/0001-winemac-add-DXMT-macdrv_functions-compat-interface.patch`
- 匯出 DXMT 會優先查找的 **`macdrv_functions`** 函式表（CrossOver 介面，欄位順序與 DXMT 的 `macdrv_functions_t` 一致）。
- `get_win_data` 包裝會先建立 client surface，再回傳符合 DXMT 舊版面的相容結構。
- `create_metal_view`／`release_metal_view` 包裝記錄 Metal view 對應的 surface，釋放 view 時一併釋放 surface，避免洩漏。
- 只新增程式碼，不修改 Wine 既有行為；基準 runtime 的回歸測試（smoke 6/6、wined3d 結果）不變。

### 7.2 待確認與後續

- ✅ **從原始碼建置 DXMT（2026-12-07 完成）**：`scripts/build-dxmt.sh` 以 llvm@15 15.0.7、mingw-w64（GCC 16.2）與 Xcode Metal Toolchain 建置 v0.80（commit `589adb78`）。安裝後 x86_64／i386 測試都是 FL 11_0、像素驗證 PASS，與預編譯版結果一致。
  - GCC 16 的 libstdc++ 不再間接引入 `<iomanip>`，需要 `patches/dxmt/0001-util-include-iomanip-for-GCC-16.patch`。
- **實際遊戲驗證**：功能測試套件已涵蓋主要管線功能（見 §8），下一步是用真實遊戲驗證。
- **Intel 支援是 experimental**，DXMT 預計 macOS 28 後移除 Intel 支援。
- 修補檔的 `on_main_thread` 與 `macdrv_init_display_devices` 是 NULL（DXMT v0.80 沒有使用）。DXMT 升級後要重新比對 `macdrv_functions_t`。
- 長時間執行、反覆建立／銷毀 swap chain 時的資源釋放還沒有壓力測試。

## 8. D3D11 功能測試套件（2026-12-07）✅

`tests/d3d11/features.c` + `tests/d3d11/run-features.sh` 會在離屏 render target 上執行 15 項子測試，讀回像素或 buffer，比對預期值。測試不開視窗，可以在背景跑。

| 測試 | 驗證內容 | x86_64 | i386 |
|---|---|---|---|
| clear | ClearRenderTargetView | PASS | PASS |
| texture | 2x2 貼圖、point 取樣、四象限顏色 | PASS | PASS |
| depth | D24S8、LESS 深度測試（近物體擋住遠物體） | PASS | PASS |
| blend | SRC_ALPHA／INV_SRC_ALPHA 混色、只寫 RGB 的 write mask | PASS | PASS |
| msaa4x | 4x MSAA 加上 ResolveSubresource，斜邊出現部分覆蓋的像素 | PASS | PASS |
| instancing | DrawInstanced 與 SV_InstanceID | PASS | PASS |
| dynamic_cb | Map(WRITE_DISCARD) 兩次，驗證 buffer renaming | PASS | PASS |
| render_to_texture | 先畫到 RT，再當 SRV 取樣 | PASS | PASS |
| compute | cs_5_0、typed RWBuffer UAV，256 個執行緒 | PASS | PASS |
| geometry_shader | GS 把點展開成三角形（Metal 沒有原生 GS，由 DXMT 模擬） | PASS | PASS |
| tessellation | HS／DS，三角形 patch，細分係數 4 | PASS | PASS |
| stream_output | VS 透過 SO 寫入 buffer（DXMT 模擬） | PASS | PASS |
| deferred_context | Deferred context 錄製後由 ExecuteCommandList 執行 | PASS | PASS |
| bc1_texture | BC1 壓縮貼圖 | PASS | PASS |
| occlusion_query | 遮擋查詢樣本數（32×32 = 1024） | PASS | PASS |

- 測試環境：runtime `11.0-dxmt`（DXMT v0.80 原始碼建置）、AMD Radeon Pro 5300M，FL 11_0。兩種架構都是 **15/15 PASS**。
- 基準：`WSM_WINE_VERSION=11.0`（wined3d）無法建立 FL ≥ 11_0 的裝置，整套測試無法執行。
- 第一次執行 GS 與 tessellation 各約 250 ms，這是 shader 轉譯（DXBC → AIR）的時間。第二次執行時已有快取，降到 6～13 ms。

### 8.1 測試過程發現的限制

- **DXMT：沒有綁定 render target 時，stream output 不會寫入**（v0.80 實測）。DXMT 只在「VS bytecode 搭配 `D3D11_SO_NO_RASTERIZED_STREAM`」的情況下模擬 SO。沒有綁定 RT 時，buffer 讀回全是 0；綁定 RT 後就正確（推測是 Metal render pass 需要附件，待確認）。遊戲繪製時通常會綁著 RT，實際影響待確認。測試目前會綁定 RT。
- **Wine 的 HLSL 編譯器（vkd3d-shader）尚未實作 structured buffer 寫入**（`E5017: Structured buffers store is not implemented`）。這是**執行期編譯**的限制：遊戲出貨的是預先編譯好的 DXBC，不受影響。compute 測試改用 typed `RWBuffer<uint>`。
- Wine 的 `d3d11.h` 沒有 `D3D11_COLOR_WRITE_ENABLE_RGB` 巨集，要改用 RED | GREEN | BLUE。
- 子測試在執行期 HLSL 編譯失敗時會回報 SKIP，不算 FAIL，以區分「編譯工具限制」和「轉譯層錯誤」。
