/*
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * triangle.c — WSM Game Runtime 的最小 Direct3D 11 驗證程式
 *
 * 驗證兩件事：
 *   1. 正確性：在離屏 render target 繪製三角形，讀回像素比對
 *      （中心點必須被三角形覆蓋、角落必須是清除色）。
 *   2. 效能：在視窗 swap chain 上以不等待 VSync 的方式連續繪製，量測 FPS。
 *
 * 用法：triangle.exe [秒數]     （預設 5 秒；0 表示只做正確性驗證）
 *
 * 輸出（stdout，一行一個 key=value，供 tests/d3d11/run.sh 解析）：
 *   adapter=<GPU 名稱>  feature_level=<0xb000…>  game_ready=yes|partial|no
 *   shader_profile=<vs,ps>  pixel_center=<r,g,b,a>
 *   verify=PASS|FAIL  frames=<N>  seconds=<秒>  fps=<值>
 *
 * 結束碼：0 = 通過；1 = 初始化失敗；2 = 像素驗證失敗；3 = 執行期錯誤
 *
 * 建置：以 Wine 的 winegcc + LLVM clang/lld 交叉編譯成 PE32+（見 run.sh）。
 * 只使用 C 與 COM C 介面（COBJMACROS），避免 C++ runtime 依賴。
 */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
/* 本檔為唯一編譯單元：在此直接定義 IID（IID_IDXGIDevice 等不在 Wine 的 libuuid 中） */
#include <initguid.h>
#include <d3d11.h>
#include <dxgi.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- 常數 ---------------------------------------------------------------- */
#define WIDTH       640
#define HEIGHT      480
#define VERIFY_SIZE 256   /* 離屏驗證用 render target 邊長 */

/* 清除色（深藍灰），驗證時用來判斷「沒有被三角形覆蓋」的像素 */
static const float CLEAR_COLOR[4] = { 0.10f, 0.10f, 0.15f, 1.0f };

/* HLSL：頂點著色器以常數緩衝區中的角度旋轉三角形；像素著色器輸出插值後的頂點顏色 */
static const char SHADER_SRC[] =
    "cbuffer CB : register(b0) { float angle; float3 pad; };\n"
    "struct VSOut { float4 pos : SV_Position; float4 col : COLOR; };\n"
    "VSOut vs_main(float2 pos : POSITION, float3 col : COLOR) {\n"
    "    float s = sin(angle), c = cos(angle);\n"
    "    VSOut o;\n"
    "    o.pos = float4(pos.x * c - pos.y * s, pos.x * s + pos.y * c, 0.0, 1.0);\n"
    "    o.col = float4(col, 1.0);\n"
    "    return o;\n"
    "}\n"
    "float4 ps_main(VSOut i) : SV_Target { return i.col; }\n";

/* 頂點格式：2D 位置 + RGB 顏色；三角形涵蓋畫面中心 (0,0) */
typedef struct { float x, y; float r, g, b; } Vertex;
static const Vertex VERTICES[3] = {
    {  0.0f,  0.8f, 1.0f, 0.0f, 0.0f },   /* 上：紅 */
    {  0.7f, -0.6f, 0.0f, 1.0f, 0.0f },   /* 右下：綠 */
    { -0.7f, -0.6f, 0.0f, 0.0f, 1.0f },   /* 左下：藍 */
};

/* 常數緩衝區需 16 bytes 對齊 */
typedef struct { float angle; float pad[3]; } Constants;

/* ---- 全域 D3D 物件（測試程式規模小，集中管理便於統一釋放）--------------- */
typedef struct {
    ID3D11Device           *device;
    ID3D11DeviceContext    *ctx;
    IDXGISwapChain         *swapchain;
    ID3D11RenderTargetView *backbuffer_rtv;
    ID3D11VertexShader     *vs;
    ID3D11PixelShader      *ps;
    ID3D11InputLayout      *layout;
    ID3D11Buffer           *vbuf;
    ID3D11Buffer           *cbuf;
} Gfx;

static volatile LONG g_quit = 0;

/* 安全釋放 COM 物件的巨集 */
#define SAFE_RELEASE(p) do { if (p) { IUnknown_Release((IUnknown *)(p)); (p) = NULL; } } while (0)

/* 統一的錯誤輸出：HRESULT 以十六進位顯示，方便對照 Wine log */
static int fail(const char *what, HRESULT hr, int code)
{
    printf("error=%s hr=0x%08lx\n", what, (unsigned long)hr);
    fflush(stdout);
    return code;
}

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_CLOSE || msg == WM_DESTROY) {
        InterlockedExchange(&g_quit, 1);
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static HWND create_window(HINSTANCE inst)
{
    WNDCLASSA wc;
    RECT rc = { 0, 0, WIDTH, HEIGHT };

    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc   = wnd_proc;
    wc.hInstance     = inst;
    wc.lpszClassName = "WsmD3D11Triangle";
    wc.hCursor       = LoadCursorA(NULL, (LPCSTR)IDC_ARROW);
    if (!RegisterClassA(&wc)) return NULL;

    /* 讓「客戶區」剛好是 WIDTH x HEIGHT */
    AdjustWindowRect(&rc, WS_OVERLAPPEDWINDOW, FALSE);
    return CreateWindowA(wc.lpszClassName, "WSM D3D11 Triangle", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                         CW_USEDEFAULT, CW_USEDEFAULT, rc.right - rc.left, rc.bottom - rc.top,
                         NULL, NULL, inst, NULL);
}

/* 實際取得的 feature level；< 10_0 時需改用 *_4_0_level_9_x shader profile */
static D3D_FEATURE_LEVEL g_feature_level = 0;

/* 編譯 HLSL（d3dcompiler_47，在 Wine 中由 vkd3d-shader 實作） */
static HRESULT compile(const char *entry, const char *target, ID3DBlob **out)
{
    ID3DBlob *errors = NULL;
    HRESULT hr = D3DCompile(SHADER_SRC, sizeof(SHADER_SRC) - 1, "triangle.hlsl", NULL, NULL,
                            entry, target, D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, out, &errors);
    if (FAILED(hr) && errors) {
        printf("shader_error=%s\n", (const char *)ID3D10Blob_GetBufferPointer(errors));
    }
    SAFE_RELEASE(errors);
    return hr;
}

/* 印出實際使用的 GPU 名稱（DXGI adapter），用來確認不是軟體渲染 */
static void print_adapter(ID3D11Device *device)
{
    IDXGIDevice  *dxgi_dev = NULL;
    IDXGIAdapter *adapter  = NULL;
    DXGI_ADAPTER_DESC desc;

    if (SUCCEEDED(ID3D11Device_QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi_dev)) &&
        SUCCEEDED(IDXGIDevice_GetAdapter(dxgi_dev, &adapter)) &&
        SUCCEEDED(IDXGIAdapter_GetDesc(adapter, &desc))) {
        printf("adapter=%ls\n", desc.Description);
        printf("vram_mb=%lu\n", (unsigned long)(desc.DedicatedVideoMemory / (1024 * 1024)));
    }
    SAFE_RELEASE(adapter);
    SAFE_RELEASE(dxgi_dev);
}

/* 建立著色器、輸入配置、頂點與常數緩衝區（正確性驗證與效能量測共用） */
static HRESULT create_pipeline(Gfx *g)
{
    ID3DBlob *vs_blob = NULL, *ps_blob = NULL;
    D3D11_BUFFER_DESC bd;
    D3D11_SUBRESOURCE_DATA init;
    HRESULT hr;
    static const D3D11_INPUT_ELEMENT_DESC elems[] = {
        { "POSITION", 0, DXGI_FORMAT_R32G32_FLOAT,    0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "COLOR",    0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 8, D3D11_INPUT_PER_VERTEX_DATA, 0 },
    };

    /* FL 10_0 以上用 SM4；FL 9_x 必須使用 level_9 profile，否則建立 shader 會失敗 */
    {
        const int sm4 = g_feature_level >= D3D_FEATURE_LEVEL_10_0;
        const char *vs_target = sm4 ? "vs_4_0" : (g_feature_level >= D3D_FEATURE_LEVEL_9_3 ? "vs_4_0_level_9_3" : "vs_4_0_level_9_1");
        const char *ps_target = sm4 ? "ps_4_0" : (g_feature_level >= D3D_FEATURE_LEVEL_9_3 ? "ps_4_0_level_9_3" : "ps_4_0_level_9_1");
        printf("shader_profile=%s,%s\n", vs_target, ps_target);
        if (FAILED(hr = compile("vs_main", vs_target, &vs_blob))) goto done;
        if (FAILED(hr = compile("ps_main", ps_target, &ps_blob))) goto done;
    }

    hr = ID3D11Device_CreateVertexShader(g->device, ID3D10Blob_GetBufferPointer(vs_blob),
                                         ID3D10Blob_GetBufferSize(vs_blob), NULL, &g->vs);
    if (FAILED(hr)) goto done;
    hr = ID3D11Device_CreatePixelShader(g->device, ID3D10Blob_GetBufferPointer(ps_blob),
                                        ID3D10Blob_GetBufferSize(ps_blob), NULL, &g->ps);
    if (FAILED(hr)) goto done;
    hr = ID3D11Device_CreateInputLayout(g->device, elems, 2, ID3D10Blob_GetBufferPointer(vs_blob),
                                        ID3D10Blob_GetBufferSize(vs_blob), &g->layout);
    if (FAILED(hr)) goto done;

    /* 頂點緩衝區（不可變） */
    memset(&bd, 0, sizeof(bd));
    bd.ByteWidth = sizeof(VERTICES);
    bd.Usage     = D3D11_USAGE_IMMUTABLE;
    bd.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    init.pSysMem = VERTICES; init.SysMemPitch = 0; init.SysMemSlicePitch = 0;
    if (FAILED(hr = ID3D11Device_CreateBuffer(g->device, &bd, &init, &g->vbuf))) goto done;

    /* 常數緩衝區（每幀以 UpdateSubresource 更新角度） */
    memset(&bd, 0, sizeof(bd));
    bd.ByteWidth = sizeof(Constants);
    bd.Usage     = D3D11_USAGE_DEFAULT;
    bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    hr = ID3D11Device_CreateBuffer(g->device, &bd, NULL, &g->cbuf);

done:
    SAFE_RELEASE(vs_blob);
    SAFE_RELEASE(ps_blob);
    return hr;
}

/* 在指定 render target 繪製一次三角形 */
static void draw(Gfx *g, ID3D11RenderTargetView *rtv, UINT w, UINT h, float angle)
{
    D3D11_VIEWPORT vp = { 0.0f, 0.0f, (float)w, (float)h, 0.0f, 1.0f };
    Constants c = { angle, { 0.0f, 0.0f, 0.0f } };
    UINT stride = sizeof(Vertex), offset = 0;

    ID3D11DeviceContext_UpdateSubresource(g->ctx, (ID3D11Resource *)g->cbuf, 0, NULL, &c, 0, 0);
    ID3D11DeviceContext_OMSetRenderTargets(g->ctx, 1, &rtv, NULL);
    ID3D11DeviceContext_RSSetViewports(g->ctx, 1, &vp);
    ID3D11DeviceContext_ClearRenderTargetView(g->ctx, rtv, CLEAR_COLOR);
    ID3D11DeviceContext_IASetInputLayout(g->ctx, g->layout);
    ID3D11DeviceContext_IASetPrimitiveTopology(g->ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_IASetVertexBuffers(g->ctx, 0, 1, &g->vbuf, &stride, &offset);
    ID3D11DeviceContext_VSSetShader(g->ctx, g->vs, NULL, 0);
    ID3D11DeviceContext_VSSetConstantBuffers(g->ctx, 0, 1, &g->cbuf);
    ID3D11DeviceContext_PSSetShader(g->ctx, g->ps, NULL, 0);
    ID3D11DeviceContext_Draw(g->ctx, 3, 0);
}

/* 判斷像素是否接近清除色（容許 ±2 的量化誤差） */
static int is_clear_color(const BYTE *px)
{
    int i;
    for (i = 0; i < 4; i++) {
        int expect = (int)(CLEAR_COLOR[i] * 255.0f + 0.5f);
        if (abs((int)px[i] - expect) > 2) return 0;
    }
    return 1;
}

/*
 * 正確性驗證：繪製到離屏 RGBA8 紋理 → 複製到 staging 紋理 → Map 讀回。
 * 中心點必須「不是」清除色（被三角形覆蓋），左上角必須「是」清除色。
 */
static int verify_rendering(Gfx *g)
{
    D3D11_TEXTURE2D_DESC td;
    ID3D11Texture2D *rt = NULL, *staging = NULL;
    ID3D11RenderTargetView *rtv = NULL;
    D3D11_MAPPED_SUBRESOURCE map;
    const BYTE *center, *corner;
    int ok = 0;
    HRESULT hr;

    memset(&td, 0, sizeof(td));
    td.Width = td.Height = VERIFY_SIZE;
    td.MipLevels = td.ArraySize = 1;
    td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_RENDER_TARGET;
    if (FAILED(hr = ID3D11Device_CreateTexture2D(g->device, &td, NULL, &rt))) goto done;
    if (FAILED(hr = ID3D11Device_CreateRenderTargetView(g->device, (ID3D11Resource *)rt, NULL, &rtv))) goto done;

    td.Usage = D3D11_USAGE_STAGING;
    td.BindFlags = 0;
    td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(hr = ID3D11Device_CreateTexture2D(g->device, &td, NULL, &staging))) goto done;

    draw(g, rtv, VERIFY_SIZE, VERIFY_SIZE, 0.0f);
    ID3D11DeviceContext_CopyResource(g->ctx, (ID3D11Resource *)staging, (ID3D11Resource *)rt);

    if (FAILED(hr = ID3D11DeviceContext_Map(g->ctx, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map)))
        goto done;
    center = (const BYTE *)map.pData + (VERIFY_SIZE / 2) * map.RowPitch + (VERIFY_SIZE / 2) * 4;
    corner = (const BYTE *)map.pData;   /* (0,0) 不在三角形內 */
    printf("pixel_center=%u,%u,%u,%u\n", center[0], center[1], center[2], center[3]);
    printf("pixel_corner=%u,%u,%u,%u\n", corner[0], corner[1], corner[2], corner[3]);
    ok = !is_clear_color(center) && center[3] == 255 && is_clear_color(corner);
    ID3D11DeviceContext_Unmap(g->ctx, (ID3D11Resource *)staging, 0);

done:
    if (FAILED(hr)) printf("verify_error_hr=0x%08lx\n", (unsigned long)hr);
    SAFE_RELEASE(staging);
    SAFE_RELEASE(rtv);
    SAFE_RELEASE(rt);
    printf("verify=%s\n", ok ? "PASS" : "FAIL");
    fflush(stdout);
    return ok;
}

/* 效能量測：不等 VSync 連續 Present，統計幀數 */
static int benchmark(Gfx *g, HWND hwnd, double seconds)
{
    LARGE_INTEGER freq, start, now;
    unsigned long frames = 0;
    double elapsed = 0.0;
    MSG msg;
    HRESULT hr;

    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&start);
    while (!g_quit && elapsed < seconds) {
        /* 處理視窗訊息，避免視窗被系統判定為無回應 */
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        QueryPerformanceCounter(&now);
        elapsed = (double)(now.QuadPart - start.QuadPart) / (double)freq.QuadPart;

        draw(g, g->backbuffer_rtv, WIDTH, HEIGHT, (float)elapsed);
        hr = IDXGISwapChain_Present(g->swapchain, 0, 0);   /* SyncInterval=0：不等 VSync */
        if (FAILED(hr)) return fail("Present", hr, 3);
        frames++;
    }
    printf("frames=%lu\nseconds=%.2f\nfps=%.1f\n", frames, elapsed, elapsed > 0 ? frames / elapsed : 0.0);
    fflush(stdout);
    (void)hwnd;
    return 0;
}

int main(int argc, char **argv)
{
    Gfx g;
    DXGI_SWAP_CHAIN_DESC sd;
    D3D_FEATURE_LEVEL fl = 0;
    /* 由高到低要求；含 9_x 退路，用來診斷 runtime 實際能提供的最高等級 */
    static const D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0,
        D3D_FEATURE_LEVEL_9_3,  D3D_FEATURE_LEVEL_9_2,  D3D_FEATURE_LEVEL_9_1,
    };
    ID3D11Texture2D *backbuffer = NULL;
    HWND hwnd;
    HRESULT hr;
    double seconds = 5.0;
    int rc = 0;

    memset(&g, 0, sizeof(g));
    if (argc > 1) {
        seconds = atof(argv[1]);
        if (seconds < 0.0 || seconds > 600.0) seconds = 5.0;   /* 參數範圍檢查 */
    }

    if (!(hwnd = create_window(GetModuleHandleA(NULL)))) return fail("CreateWindow", HRESULT_FROM_WIN32(GetLastError()), 1);

    /* 建立硬體 D3D11 裝置與 swap chain */
    memset(&sd, 0, sizeof(sd));
    sd.BufferCount       = 2;
    sd.BufferDesc.Width  = WIDTH;
    sd.BufferDesc.Height = HEIGHT;
    sd.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    sd.BufferUsage       = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sd.OutputWindow      = hwnd;
    sd.SampleDesc.Count  = 1;
    sd.Windowed          = TRUE;
    sd.SwapEffect        = DXGI_SWAP_EFFECT_DISCARD;

    hr = D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, levels, ARRAYSIZE(levels),
                                       D3D11_SDK_VERSION, &sd, &g.swapchain, &g.device, &fl, &g.ctx);
    if (FAILED(hr)) { rc = fail("D3D11CreateDeviceAndSwapChain", hr, 1); goto cleanup; }
    g_feature_level = fl;
    printf("feature_level=0x%x\n", (unsigned)fl);
    /* 多數 D3D11 遊戲至少需要 FL 10_0，主流需要 11_0 */
    printf("game_ready=%s\n", fl >= D3D_FEATURE_LEVEL_11_0 ? "yes" : (fl >= D3D_FEATURE_LEVEL_10_0 ? "partial" : "no"));
    print_adapter(g.device);

    if (FAILED(hr = create_pipeline(&g))) { rc = fail("create_pipeline", hr, 1); goto cleanup; }

    hr = IDXGISwapChain_GetBuffer(g.swapchain, 0, &IID_ID3D11Texture2D, (void **)&backbuffer);
    if (FAILED(hr)) { rc = fail("GetBuffer", hr, 1); goto cleanup; }
    hr = ID3D11Device_CreateRenderTargetView(g.device, (ID3D11Resource *)backbuffer, NULL, &g.backbuffer_rtv);
    SAFE_RELEASE(backbuffer);
    if (FAILED(hr)) { rc = fail("CreateRenderTargetView", hr, 1); goto cleanup; }

    /* 1. 正確性（失敗仍繼續量測效能，方便一次取得完整資訊） */
    if (!verify_rendering(&g)) rc = 2;
    /* 2. 效能 */
    if (seconds > 0.0) {
        int brc = benchmark(&g, hwnd, seconds);
        if (brc && !rc) rc = brc;
    }

cleanup:
    if (g.ctx) ID3D11DeviceContext_ClearState(g.ctx);
    SAFE_RELEASE(g.cbuf);
    SAFE_RELEASE(g.vbuf);
    SAFE_RELEASE(g.layout);
    SAFE_RELEASE(g.ps);
    SAFE_RELEASE(g.vs);
    SAFE_RELEASE(g.backbuffer_rtv);
    SAFE_RELEASE(g.swapchain);
    SAFE_RELEASE(g.ctx);
    SAFE_RELEASE(g.device);
    DestroyWindow(hwnd);
    return rc;
}
