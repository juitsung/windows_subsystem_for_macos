# Game Runtime 圖形能力評估

> 測試日期：2026-12-07 ｜ 主機：MacBookPro16,1（i7-9750H、AMD Radeon Pro 5300M 4 GB + Intel UHD 630）、macOS 26.7.3
> Runtime：Wine 11.0（自行編譯）、MoltenVK 1.4.2
> 測試程式：`tests/d3d11/triangle.c`，執行腳本：`tests/d3d11/run.sh`

## 1. 結論

**在 Intel Mac 上，Wine 內建的 wined3d 無論使用 OpenGL 或 Vulkan（MoltenVK）後端，D3D11 最高只到 Feature Level 9_3，無法執行需要 FL 10_0／11_0 的 D3D10/11 遊戲。**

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
| **DXVK-macOS**（社群 fork） | D3D10/11 → Vulkan，針對 MoltenVK 修改（不需 geometry shader） | ✅ 可用（待確認維護狀態） | zlib | **建議下一步評估**。使用 geometry shader 的遊戲仍會出現繪製錯誤 |
| 上游 DXVK 2.x | D3D9–11 → Vulkan | ❌ 需要 Vulkan 1.3 加上 geometry shader、transform feedback | zlib | 不可行 |
| D3DMetal（Apple GPTK） | D3D11/12 → Metal | ❌ 僅支援 Apple Silicon | Apple 專有授權，散布受限 | 與 GPL 專案不相容 |
| KosmicKrisp（LunarG，Mesa Vulkan on Metal） | Vulkan 1.3 conformant | ❌ 以 Apple Silicon 為目標（待確認） | MIT | Apple Silicon 階段再評估 |
| VM runtime（QEMU） | 完整 Windows | ❌ macOS 沒有 GPU passthrough，也沒有 Windows 3D 驅動 | — | 不適用於遊戲 |
| D3D12（vkd3d-proton） | D3D12 → Vulkan | ❌ 需求遠高於 MoltenVK 的能力 | LGPL | 不可行 |

**DXVK-macOS 的建置成本**：DXVK 是 C++ 專案，需要 Windows 目標的 C++ 標準函式庫。只用 LLVM clang 搭配 Wine 的 CRT 可能不夠，很可能需要 mingw-w64（在 Tier 3 平台要原始碼編譯數小時，待確認）。

## 5. 策略建議

1. **短期（Intel）**：
   - D3D9 及更早的遊戲走 wined3d（下一步用 D3D9 測試程式驗證）。
   - D3D10/11 遊戲評估 DXVK-macOS。
2. **中長期**：Intel 平台在 macOS 27 後不再受支援，而能完整跑 D3D11/12 的方案（D3DMetal、KosmicKrisp）都以 Apple Silicon 為目標。**遊戲這個目標的主戰場應該放在 Apple Silicon**，Intel 只能做到有限支援。
