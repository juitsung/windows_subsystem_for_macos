# windowsSubsystemMacOS (WSM)

在 macOS 上執行 Windows 10/11 應用程式與**遊戲**的執行環境（概念上是「反向 WSL」）。

## 目標

- **終極目標**：Windows 遊戲能在 macOS 上執行。
- 一般 Windows 應用程式能以單一程式視窗模式整合進 macOS 桌面（Finder 雙擊 .exe、剪貼簿、檔案共用）。

## 架構概要（雙 Runtime）

| Runtime | 技術 | 適用 |
|---|---|---|
| Game Runtime | Wine 11 + **DXMT**（D3D11/10 → Metal，runtime 變體 `11.0-dxmt`）；wined3d + MoltenVK 為基準 | DXMT：D3D11 FL 11_0 ✅（本機實測）；wined3d：FL 9_3。見 [docs/GRAPHICS.md](docs/GRAPHICS.md) |
| VM Runtime | QEMU + HVF + swtpm + OVMF（完整 Windows 11） | 相容性要求高的一般應用程式、啟動器 |

> macOS 不支援 GPU passthrough，VM 內的 Windows 沒有 3D 加速驅動，所以遊戲走 Game Runtime。
> 核心反作弊（EAC/BattlEye/Vanguard 等）不在支援範圍。

## 快速開始

```bash
scripts/install-deps.sh          # 安裝並驗證 Host 依賴
scripts/install-deps.sh --check  # 只驗證
scripts/build-wine.sh            # 從原始碼編譯 Game Runtime（Wine 11.0）
tests/smoke-wine.sh              # 煙霧測試
scripts/install-dxmt.sh          # 建立 DXMT runtime 變體（wine-11.0-dxmt）
tests/d3d11/run.sh               # D3D11 圖形能力測試（會開視窗）
WSM_WINE_VERSION=11.0-dxmt WSM_D3D11_RENDERERS=default tests/d3d11/run.sh
WSM_PREFIX=mygame bin/wsm-wine 'C:\path\game.exe'
```

詳見 [docs/INSTALL.md](docs/INSTALL.md)。

## 授權

GPL-2.0-or-later（SPDX: `GPL-2.0-or-later`），全文見 [LICENSE](LICENSE)。第三方元件以獨立程序或獨立 runtime 散布，授權見 docs/INSTALL.md §2。
