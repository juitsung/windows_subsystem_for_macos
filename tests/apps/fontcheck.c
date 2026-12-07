/*
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * fontcheck.c — 檢查 Wine prefix 的繁體中文字型對應（一般應用程式基礎檢查）
 *
 * 對每個 Windows 應用程式常用的字型名稱：
 *   1. CreateFont 後以 GetTextFace 取得「實際選到的字型」
 *   2. 逐字以 ExtTextOut 實際繪製中文測試字串，與「缺字方塊」（私用區字元 U+E01F）的
 *      繪製結果比對；相同或全空白 → 該字會顯示成方塊／空白。
 *      用實際繪製而非 GetGlyphIndices，是因為 Wine 的 FontLink／SystemLink 字型備援
 *      只在繪製時生效，GetGlyphIndices 看不到。
 *
 * 輸出：font=<要求> actual=<實際> cjk=PASS|FAIL missing=<缺字數>
 * 結束碼：FAIL 的數量。
 */
#define WIN32_LEAN_AND_MEAN
#define UNICODE
#include <windows.h>
#include <stdio.h>

/* Windows 繁中環境常見的 UI／內文字型，以及 LINE 等應用常寫死的字型名稱 */
static const WCHAR *FONTS[] = {
    L"Microsoft JhengHei", L"Microsoft JhengHei UI", L"微軟正黑體", L"PMingLiU", L"新細明體",
    L"MingLiU", L"Segoe UI", L"MS Shell Dlg", L"MS Shell Dlg 2", L"Tahoma", L"Arial",
    L"PingFang TC", L"Heiti TC",
};

#define CELL 32   /* 每個字元的繪製格大小（像素） */

/* 在 32x32 單色 DIB 上繪製單一字元，回傳像素資料（呼叫端提供 CELL*CELL bytes） */
static void render(HDC dc, HBITMAP bmp, void *bits, WCHAR ch, BYTE *out)
{
    RECT r = {0, 0, CELL, CELL};
    HGDIOBJ old = SelectObject(dc, bmp);
    int i;
    FillRect(dc, &r, (HBRUSH)GetStockObject(WHITE_BRUSH));
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(0, 0, 0));
    ExtTextOutW(dc, 4, 4, 0, NULL, &ch, 1, NULL);
    GdiFlush();
    for (i = 0; i < CELL * CELL; i++) out[i] = (((DWORD *)bits)[i] & 0xff) < 128;  /* 1 = 有墨 */
    SelectObject(dc, old);
}
/* 繁體常用字＋標點＋注音，涵蓋多數 UI 字串 */
static const WCHAR SAMPLE[] = L"繁體中文測試，聊天室訊息「傳送」ㄅㄆㄇ";

int main(void)
{
    HDC dc = CreateCompatibleDC(NULL);
    BITMAPINFO bi = {0};
    void *bits = NULL;
    HBITMAP bmp;
    int fails = 0;
    size_t i, n = wcslen(SAMPLE);
    static BYTE ref[CELL * CELL], cur[CELL * CELL];
    char req[128], act[128];

    bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
    bi.bmiHeader.biWidth = CELL; bi.bmiHeader.biHeight = -CELL;
    bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32;
    bmp = CreateDIBSection(dc, &bi, DIB_RGB_COLORS, &bits, NULL, 0);

    for (i = 0; i < sizeof(FONTS) / sizeof(FONTS[0]); i++) {
        WCHAR face[LF_FACESIZE] = L"";
        LOGFONTW lf = {0};
        HFONT f, old;
        int missing = 0;
        size_t k;

        lf.lfHeight = -20;
        lf.lfCharSet = DEFAULT_CHARSET;
        lf.lfQuality = NONANTIALIASED_QUALITY;   /* 單色繪製，比對結果穩定 */
        wcsncpy(lf.lfFaceName, FONTS[i], LF_FACESIZE - 1);
        f = CreateFontIndirectW(&lf);
        old = SelectObject(dc, f);
        GetTextFaceW(dc, LF_FACESIZE, face);
        render(dc, bmp, bits, 0xE01F, ref);          /* 缺字方塊的樣子 */
        for (k = 0; k < n; k++) {
            int ink = 0, j;
            render(dc, bmp, bits, SAMPLE[k], cur);
            for (j = 0; j < CELL * CELL; j++) ink += cur[j];
            if (!ink || !memcmp(cur, ref, sizeof(cur))) missing++;
        }
        /* 輸出 UTF-8，避免主控台字碼頁造成亂碼 */
        WideCharToMultiByte(CP_UTF8, 0, FONTS[i], -1, req, sizeof(req), NULL, NULL);
        WideCharToMultiByte(CP_UTF8, 0, face, -1, act, sizeof(act), NULL, NULL);
        printf("font=%-24s actual=%-24s cjk=%s missing=%d\n", req, act, missing ? "FAIL" : "PASS", missing);
        if (missing) fails++;
        SelectObject(dc, old);
        DeleteObject(f);
    }
    DeleteObject(bmp);
    DeleteDC(dc);
    return fails;
}
